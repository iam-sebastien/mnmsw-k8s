#!/usr/bin/env bash
# Generate Jenkins' secrets and seal them. Three SealedSecrets, in two groups:
#
#   ci/jenkins-admin   -> platform/jenkins/extras/jenkins-admin.sealed.yaml
#       keys jenkins-admin-user / jenkins-admin-password (the names the chart reads). The chart's local
#       admin: the bootstrap login, and the account Jenkins falls back to if SSO is switched off.
#
#   ci/jenkins-sso     -> platform/jenkins/extras/jenkins-sso.sealed.yaml
#       client-secret          the OIDC client secret Jenkins presents to Keycloak
#       escape-hatch-password  the break-glass login (user `breakglass`) that works when Keycloak is down
#   identity/keycloak-jenkins-client-secret -> platform/identity-realm/jenkins-client-secret.sealed.yaml
#       key JENKINS_CLIENT_SECRET: the SAME client secret, for the realm import's `placeholders`
#
# Every value is created once, in memory, and never printed or written unencrypted. Why the chart's own
# generated admin password is not used: it is random per `helm template`, and Argo CD renders on every
# sync, so the password (and the Secret) would change on each one.
#
# Read a login back once its Secret exists in the cluster:
#   kubectl -n ci get secret jenkins-admin -o jsonpath='{.data.jenkins-admin-password}' | base64 -d
#   kubectl -n ci get secret jenkins-sso -o jsonpath='{.data.escape-hatch-password}' | base64 -d
#
# Safe to re-run: existing files are kept. `--rotate` issues a new admin password (commit, merge, sync,
# then restart the controller: it reads the Secret at startup). `--rotate-sso` issues a new client secret
# and break-glass password; after the realm exists Keycloak is the source of truth for the client secret,
# so also paste the new one into Clients -> jenkins -> Credentials (or re-import the realm while it has no
# users), then restart the controller.
#
# Needs: kubeseal, openssl, python3, and a way to get the sealing certificate (see lib/seal.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/seal.sh
require_tools kubeseal openssl python3

OUT_ADMIN=platform/jenkins/extras/jenkins-admin.sealed.yaml
OUT_SSO=platform/jenkins/extras/jenkins-sso.sealed.yaml
OUT_REALM=platform/identity-realm/jenkins-client-secret.sealed.yaml

ROTATE=0; ROTATE_SSO=0
for arg in "$@"; do
  case "$arg" in
    --rotate) ROTATE=1 ;;
    --rotate-sso) ROTATE_SSO=1 ;;
    *) echo "unknown argument: $arg (use --rotate and/or --rotate-sso)" >&2; exit 2 ;;
  esac
done

# The two SSO files hold the same client secret, so they are created together or not at all.
n_sso=0
for f in "$OUT_SSO" "$OUT_REALM"; do [ -e "$f" ] && n_sso=$((n_sso + 1)); done
if [ "$ROTATE_SSO" -eq 0 ] && [ "$n_sso" -eq 1 ]; then
  echo "only one of $OUT_SSO and $OUT_REALM exists; they must carry the same client secret." >&2
  echo "Re-run with --rotate-sso to create both again." >&2
  exit 1
fi
DO_ADMIN=1; { [ -e "$OUT_ADMIN" ] && [ "$ROTATE" -eq 0 ]; } && DO_ADMIN=0
DO_SSO=1; { [ "$n_sso" -eq 2 ] && [ "$ROTATE_SSO" -eq 0 ]; } && DO_SSO=0

[ "$DO_ADMIN" -eq 0 ] && echo "keeping $OUT_ADMIN (--rotate issues a NEW admin password)"
[ "$DO_SSO" -eq 0 ] && echo "keeping the SSO secrets (--rotate-sso issues a NEW client secret and break-glass password)"

if [ "$DO_ADMIN" -eq 1 ] || [ "$DO_SSO" -eq 1 ]; then
  ensure_cert
fi

if [ "$DO_ADMIN" -eq 1 ]; then
  export JENKINS_ADMIN_USER=admin JENKINS_ADMIN_PASSWORD
  JENKINS_ADMIN_PASSWORD=$(random_token)
  seal jenkins-admin ci "$OUT_ADMIN" "app.kubernetes.io/part-of=kubernetes-platform" \
    jenkins-admin-user=JENKINS_ADMIN_USER jenkins-admin-password=JENKINS_ADMIN_PASSWORD
  unset JENKINS_ADMIN_USER JENKINS_ADMIN_PASSWORD
fi

if [ "$DO_SSO" -eq 1 ]; then
  export JENKINS_CLIENT_SECRET JENKINS_BREAKGLASS_PASSWORD
  JENKINS_CLIENT_SECRET=$(random_token)
  JENKINS_BREAKGLASS_PASSWORD=$(random_token)
  seal jenkins-sso ci "$OUT_SSO" "app.kubernetes.io/part-of=kubernetes-platform" \
    client-secret=JENKINS_CLIENT_SECRET escape-hatch-password=JENKINS_BREAKGLASS_PASSWORD
  seal keycloak-jenkins-client-secret identity "$OUT_REALM" "" JENKINS_CLIENT_SECRET=JENKINS_CLIENT_SECRET
  unset JENKINS_CLIENT_SECRET JENKINS_BREAKGLASS_PASSWORD
fi

add_resource platform/jenkins/extras jenkins-admin.sealed.yaml
add_resource platform/jenkins/extras jenkins-sso.sealed.yaml
add_resource platform/identity-realm jenkins-client-secret.sealed.yaml
echo "done. Commit the sealed files; the passwords are only readable from the cluster Secrets."
