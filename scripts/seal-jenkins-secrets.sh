#!/usr/bin/env bash
# Generate Jenkins' local admin login (the break-glass account) and seal it.
#
#   ci/jenkins-admin -> platform/jenkins/extras/jenkins-admin.sealed.yaml
#                       keys jenkins-admin-user / jenkins-admin-password (the names the chart reads)
#
# The password is created once, in memory, and never printed or written unencrypted. Why the chart's
# own generated password is not used: it is random per `helm template`, and Argo CD renders on every
# sync, so the admin password (and the Secret) would change on each one.
#
# Read it back once the Secret exists in the cluster:
#   kubectl -n ci get secret jenkins-admin -o jsonpath='{.data.jenkins-admin-password}' | base64 -d
#
# Safe to re-run: it refuses to overwrite. `--rotate` issues a new password (commit, merge, sync, then
# restart the controller: it reads the Secret at startup).
#
# Needs: kubeseal, openssl, python3, and a way to get the sealing certificate (see lib/seal.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/seal.sh
require_tools kubeseal openssl python3

OUT=platform/jenkins/extras/jenkins-admin.sealed.yaml

ROTATE=0; [ "${1:-}" = "--rotate" ] && ROTATE=1
if [ -e "$OUT" ] && [ "$ROTATE" -eq 0 ]; then
  echo "$OUT already exists. Re-run with --rotate to issue a NEW admin password." >&2
  exit 1
fi

ensure_cert

export JENKINS_ADMIN_USER=admin JENKINS_ADMIN_PASSWORD
JENKINS_ADMIN_PASSWORD=$(random_token)

seal jenkins-admin ci "$OUT" "app.kubernetes.io/part-of=kubernetes-platform" \
  jenkins-admin-user=JENKINS_ADMIN_USER jenkins-admin-password=JENKINS_ADMIN_PASSWORD

add_resource platform/jenkins/extras jenkins-admin.sealed.yaml
echo "done. Commit the sealed file; the password is only readable from the cluster Secret."
