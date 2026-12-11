#!/usr/bin/env bash
# Make the key pair that signs the sample app's images, and seal the private half:
#
#   ci/cosign-key -> platform/jenkins/extras/cosign-key.sealed.yaml
#       cosign.key       the private key, encrypted by Cosign with the password below
#       cosign.password  that password (random, 48 characters)
#       cosign.pub       the public key (not secret; the signing pod uses it to check what it just signed)
#   platform/jenkins/cosign.pub   the same public key, committed in the clear: it is what anyone, or a later admission
#                                 policy, uses to verify a signature. Commit it with the sealed file.
#
# The Secret is OPTIONAL: until it exists the Sign stage of the sample app's pipeline says it skips.
#
# This cluster has no OIDC identity provider that Sigstore trusts, so signing is key-based, not keyless. That makes
# this key the thing to protect: whoever has it (and the password) can sign an image as "built by this pipeline".
# It lives only in the cluster Secret and in the sealed file in git (which only the cluster's sealed-secrets
# controller can open). The private key is generated in a private temporary directory (mode 700) and is encrypted
# there; the password never touches the disk; the directory is removed when the script ends.
#
# Safe to re-run: an existing file is kept. `--rotate` makes a NEW key pair: images signed with the old key no longer
# verify against the new public key, so rotate only with a plan for the images already signed.
#
# Needs: kubeseal, python3, openssl, cosign (https://docs.sigstore.dev/cosign/system_config/installation/, on a Mac:
# `brew install cosign`; the pipeline uses v3.1.6), and a way to get the sealing certificate (see lib/seal.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/seal.sh
require_tools kubeseal python3 openssl cosign

OUT=platform/jenkins/extras/cosign-key.sealed.yaml
PUB=platform/jenkins/cosign.pub

ROTATE=0
for arg in "$@"; do
  case "$arg" in
    --rotate) ROTATE=1 ;;
    *) echo "unknown argument: $arg (use --rotate)" >&2; exit 2 ;;
  esac
done
if [ -e "$OUT" ] && [ "$ROTATE" -eq 0 ]; then
  echo "keeping $OUT (--rotate makes a new key pair)"; exit 0
fi

ensure_cert
work=$(mktemp -d)
chmod 700 "$work"
trap 'rm -rf "$work"' EXIT

COSIGN_PASSWORD=$(random_token)
export COSIGN_PASSWORD
# generate-key-pair writes cosign.key and cosign.pub into the current directory; with COSIGN_PASSWORD set it does
# not ask for one.
( cd "$work" && cosign generate-key-pair >/dev/null )
[ -s "$work/cosign.key" ] && [ -s "$work/cosign.pub" ] || { echo "cosign did not make a key pair" >&2; exit 1; }

# `$(...)` drops trailing newlines; the trailing `x` keeps the PEM files exactly as Cosign wrote them.
COSIGN_KEY=$(cat "$work/cosign.key"; echo x); COSIGN_KEY=${COSIGN_KEY%x}
COSIGN_PUB=$(cat "$work/cosign.pub"; echo x); COSIGN_PUB=${COSIGN_PUB%x}
export COSIGN_KEY COSIGN_PUB

seal cosign-key ci "$OUT" "app.kubernetes.io/part-of=kubernetes-platform" \
  cosign.key=COSIGN_KEY cosign.password=COSIGN_PASSWORD cosign.pub=COSIGN_PUB
printf '%s' "$COSIGN_PUB" > "$PUB"
unset COSIGN_KEY COSIGN_PASSWORD COSIGN_PUB

add_resource platform/jenkins/extras cosign-key.sealed.yaml
echo "done. Commit BOTH files: $OUT and $PUB. Merge, then sync ONLY that object of the jenkins Application."
echo "The private key and its password are readable only from the cluster Secret ci/cosign-key."
