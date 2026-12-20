#!/usr/bin/env bash
# Make and seal the separate QA attestation key used by Jenkinsfile.signoff.
#
#   ci/qa-cosign-key -> platform/jenkins/extras/qa-cosign-key.sealed.yaml
#   platform/jenkins/qa-cosign.pub -> the public key trusted by Jenkinsfile.release
#
# This key is deliberately separate from ci/cosign-key: the build signer must not be
# able to forge the human QA sign-off attestation. The private key and password are
# generated in a mode-700 temporary directory and only the sealed ciphertext is kept.
# Safe to re-run; use --rotate only with a plan for existing QA attestations.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/seal.sh
require_tools kubeseal python3 openssl cosign

OUT=platform/jenkins/extras/qa-cosign-key.sealed.yaml
PUB=platform/jenkins/qa-cosign.pub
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
( cd "$work" && cosign generate-key-pair >/dev/null )
[ -s "$work/cosign.key" ] && [ -s "$work/cosign.pub" ] || { echo "cosign did not make a key pair" >&2; exit 1; }

COSIGN_KEY=$(cat "$work/cosign.key"; echo x); COSIGN_KEY=${COSIGN_KEY%x}
COSIGN_PUB=$(cat "$work/cosign.pub"; echo x); COSIGN_PUB=${COSIGN_PUB%x}
export COSIGN_KEY COSIGN_PUB

seal qa-cosign-key ci "$OUT" "app.kubernetes.io/part-of=kubernetes-platform" \
  cosign.key=COSIGN_KEY cosign.password=COSIGN_PASSWORD cosign.pub=COSIGN_PUB
printf '%s' "$COSIGN_PUB" > "$PUB"
unset COSIGN_KEY COSIGN_PASSWORD COSIGN_PUB

add_resource platform/jenkins/extras qa-cosign-key.sealed.yaml
echo "done. Commit BOTH files: $OUT and $PUB. The QA private key is only readable from ci/qa-cosign-key."
