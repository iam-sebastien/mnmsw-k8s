#!/usr/bin/env bash
# Generate SonarQube's one secret and seal it:
#
#   sonarqube/sonarqube-monitoring -> platform/sonarqube/extras/sonarqube-monitoring.sealed.yaml
#       key passcode: the monitoring passcode. The chart refuses to render without one; it guards the
#       /api/monitoring/metrics endpoint and has no other use here.
#
# The database password is NOT sealed here: the CloudNativePG operator generates it (Secret `sonarqube-db-app`)
# and values.yaml reads it from there. The `admin` login of SonarQube itself is created by SonarQube at its first
# start (user admin, password admin, changed at first login), so there is nothing to seal for it either.
#
# The value is created once, in memory, and never printed or written unencrypted. Safe to re-run: an existing
# file is kept; `--rotate` issues a new passcode (commit, merge, sync, then restart the pod: it reads the Secret
# at startup).
#
# Needs: kubeseal, openssl, python3, and a way to get the sealing certificate (see lib/seal.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/seal.sh
require_tools kubeseal openssl python3

OUT=platform/sonarqube/extras/sonarqube-monitoring.sealed.yaml

ROTATE=0
for arg in "$@"; do
  case "$arg" in
    --rotate) ROTATE=1 ;;
    *) echo "unknown argument: $arg (use --rotate)" >&2; exit 2 ;;
  esac
done
if [ -e "$OUT" ] && [ "$ROTATE" -eq 0 ]; then
  echo "keeping $OUT (--rotate issues a NEW passcode)"
else
  ensure_cert
  export SONARQUBE_PASSCODE
  SONARQUBE_PASSCODE=$(random_token)
  seal sonarqube-monitoring sonarqube "$OUT" "app.kubernetes.io/part-of=kubernetes-platform" passcode=SONARQUBE_PASSCODE
  unset SONARQUBE_PASSCODE
fi

add_resource platform/sonarqube/extras sonarqube-monitoring.sealed.yaml
echo "done. Commit the sealed file; the passcode is only readable from the cluster Secret."
