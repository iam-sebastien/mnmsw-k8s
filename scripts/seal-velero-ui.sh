#!/usr/bin/env bash
# Generate the Velero UI's login and seal it:
#
#   backup-system/velero-ui-auth -> platform/velero-ui/velero-ui-auth.sealed.yaml
#       username    the local administrator (fixed: admin)
#       password    a random password, 48 characters
#       pass_phrase the key that signs login sessions (JWT), 64 hex characters; rotating it logs everyone out
#
# The page has NO default credentials and does not start without these. They are created once, in memory, and never
# printed or written unencrypted, which also means YOU read the password when you need it, from the cluster, after the
# sync (it is your cluster, this is your login):
#
#   kubectl -n backup-system get secret velero-ui-auth -o jsonpath='{.data.password}' | base64 -d; echo
#
# Safe to re-run: an existing file is kept; `--rotate` issues new values (commit, merge, sync, then restart the pod:
# it reads the Secret at startup).
#
# Needs: kubeseal, openssl, python3, and a way to get the sealing certificate (see lib/seal.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/seal.sh
require_tools kubeseal openssl python3

OUT=platform/velero-ui/velero-ui-auth.sealed.yaml

ROTATE=0
for arg in "$@"; do
  case "$arg" in
    --rotate) ROTATE=1 ;;
    *) echo "unknown argument: $arg (use --rotate)" >&2; exit 2 ;;
  esac
done
if [ -e "$OUT" ] && [ "$ROTATE" -eq 0 ]; then
  echo "keeping $OUT (--rotate issues a NEW password and signing key)"
else
  ensure_cert
  export VUI_USERNAME=admin VUI_PASSWORD VUI_PASS_PHRASE
  VUI_PASSWORD=$(random_token)
  VUI_PASS_PHRASE=$(openssl rand -hex 32)
  seal velero-ui-auth backup-system "$OUT" "app.kubernetes.io/part-of=kubernetes-platform" \
    username=VUI_USERNAME password=VUI_PASSWORD pass_phrase=VUI_PASS_PHRASE
  unset VUI_USERNAME VUI_PASSWORD VUI_PASS_PHRASE
fi

add_resource platform/velero-ui velero-ui-auth.sealed.yaml

echo
echo "done. Review with: git status && git diff, run ./scripts/validate.sh, then commit the sealed file."
