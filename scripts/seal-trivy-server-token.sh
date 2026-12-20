#!/usr/bin/env bash
# The token that Trivy's scan and cache APIs require (platform/trivy-server): one random value, sealed once for the
# server and once for the Jenkins agent pods that scan, so it is never printed, never an argument and never written
# to disk unencrypted.
#
#   trivy-system/trivy-server-token (key `token`) -> platform/trivy-server/trivy-server-token.sealed.yaml
#   ci/trivy-server-token           (key `token`) -> platform/jenkins/extras/trivy-server-token.sealed.yaml
#
#   scripts/seal-trivy-server-token.sh           make both, unless both already exist
#   scripts/seal-trivy-server-token.sh --rotate  new token for both; scans are refused from the moment the server
#                                                restarts with the new one until Jenkins's copy is synced too
#
# Needs kubeseal, python3 and openssl.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/seal.sh

SERVER_OUT=platform/trivy-server/trivy-server-token.sealed.yaml
CI_OUT=platform/jenkins/extras/trivy-server-token.sealed.yaml
ROTATE=false
for arg in "$@"; do
  case "$arg" in
    --rotate) ROTATE=true ;;
    *) echo "unknown argument: $arg (use --rotate)" >&2; exit 2 ;;
  esac
done

if [ "$ROTATE" = false ] && [ -e "$SERVER_OUT" ] && [ -e "$CI_OUT" ]; then
  echo "keeping $SERVER_OUT and $CI_OUT (--rotate makes a new token for both)"; exit 0
fi
if [ "$ROTATE" = false ] && { [ -e "$SERVER_OUT" ] || [ -e "$CI_OUT" ]; }; then
  echo "only one of $SERVER_OUT and $CI_OUT exists: its token cannot be recovered, use --rotate" >&2; exit 1
fi

require_tools kubeseal python3 openssl
ensure_cert
TRIVY_SERVER_TOKEN=$(random_token)
export TRIVY_SERVER_TOKEN
LABELS="app.kubernetes.io/name=trivy-server,app.kubernetes.io/part-of=kubernetes-platform"
seal trivy-server-token trivy-system "$SERVER_OUT" "$LABELS" token=TRIVY_SERVER_TOKEN
seal trivy-server-token ci "$CI_OUT" "$LABELS" token=TRIVY_SERVER_TOKEN
unset TRIVY_SERVER_TOKEN

# Not add_resource: in this kustomization `resources:` is not the last section, so an appended line lands elsewhere.
grep -qx "  - trivy-server-token.sealed.yaml" platform/jenkins/extras/kustomization.yaml \
  || echo "list trivy-server-token.sealed.yaml under resources: in platform/jenkins/extras/kustomization.yaml" >&2
echo "done. Commit both files; Argo CD's trivy-server and jenkins applications deliver them."
