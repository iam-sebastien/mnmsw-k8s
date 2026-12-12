#!/usr/bin/env bash
# Seal the login a NODE uses to pull the sample app's image from the Nexus registry, for one environment:
#
#   app-<env>/registry-pull -> apps/mnmsw-sample-app/overlays/<env>/registry-pull.sealed.yaml
#       type kubernetes.io/dockerconfigjson, key .dockerconfigjson: one login for registry.lab.internal. The Deployment
#       lists it under `imagePullSecrets`, so the kubelet sends it when it pulls. It must be this Secret TYPE: the
#       kubelet ignores any other type there. Without it the pull fails with a 401 in the pod's events.
#
# This is NOT the push login (scripts/seal-registry-push.sh, in `ci`): a node only needs to READ. First, in Nexus
# (https://nexus.lab.internal, as an administrator), by hand:
#   1. Security, Roles: a role with `nx-repository-view-docker-<repository>-read` and `...-browse` (read only, no add).
#   2. Security, Users: a user for pulling (say `registry-pull`) with that role and a long random password.
# Then run this script and give it that user and password. Nothing is echoed, and the password is never written to disk
# unencrypted. Generate the password straight into the clipboard (`openssl rand -base64 32 | pbcopy`), do not print it.
#
# Usage: scripts/seal-registry-pull.sh [--env dev|staging|prod] [--rotate]      (default environment: staging)
# Non-interactive (for testing): REGISTRY_PULL_USER and REGISTRY_PULL_PASSWORD in the environment.
# Safe to re-run: an existing file is kept; `--rotate` replaces it (new password in Nexus first). The Application applies
# it after the merge (automated sync); a running pod keeps its image, a new pull uses the new Secret.
#
# Needs: kubeseal, python3, and a way to get the sealing certificate (see lib/seal.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/seal.sh
require_tools kubeseal python3

REGISTRY_HOST=${REGISTRY_HOST:-registry.lab.internal}
ENV=staging
ROTATE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --rotate) ROTATE=1; shift ;;
    --env)
      [ $# -ge 2 ] || { echo "--env needs dev, staging or prod" >&2; exit 2; }
      ENV=$2; shift 2 ;;
    *) echo "unknown argument: $1 (use --env dev|staging|prod, --rotate)" >&2; exit 2 ;;
  esac
done
case "$ENV" in dev|staging|prod) ;; *) echo "--env must be dev, staging or prod (got: $ENV)" >&2; exit 2 ;; esac
DIR=apps/mnmsw-sample-app/overlays/$ENV
[ -d "$DIR" ] || { echo "no overlay $DIR yet" >&2; exit 1; }
OUT=$DIR/registry-pull.sealed.yaml
if [ -e "$OUT" ] && [ "$ROTATE" -eq 0 ]; then
  echo "keeping $OUT (--rotate replaces it)"; exit 0
fi

user=${REGISTRY_PULL_USER:-}
if [ -z "$user" ]; then read -r -p "Nexus pull user (for $REGISTRY_HOST): " user </dev/tty; fi
[ -n "$user" ] || { echo "a user is required" >&2; exit 1; }
password=${REGISTRY_PULL_PASSWORD:-}
if [ -z "$password" ]; then read -r -s -p "Password for $user (not shown): " password </dev/tty; echo; fi
[ -n "$password" ] || { echo "a password is required" >&2; exit 1; }
case "$user" in *:*) echo "the user name must not contain ':'" >&2; exit 1 ;; esac

ensure_cert
export REGISTRY_PULL_USER="$user" REGISTRY_PULL_PASSWORD="$password" REGISTRY_HOST
unset user password
# The Docker config format, built from the environment so the password is never an argument (it would show in `ps`).
REGISTRY_PULL_CONFIG=$(python3 - <<'PY'
import base64, json, os
auth = base64.b64encode(f"{os.environ['REGISTRY_PULL_USER']}:{os.environ['REGISTRY_PULL_PASSWORD']}".encode()).decode()
print(json.dumps({"auths": {os.environ["REGISTRY_HOST"]: {"auth": auth}}}))
PY
)
export REGISTRY_PULL_CONFIG
unset REGISTRY_PULL_USER REGISTRY_PULL_PASSWORD
SEAL_SECRET_TYPE=kubernetes.io/dockerconfigjson \
  seal registry-pull "app-$ENV" "$OUT" "app.kubernetes.io/part-of=mnmsw-sample-app" .dockerconfigjson=REGISTRY_PULL_CONFIG
unset REGISTRY_PULL_CONFIG

add_resource "$DIR" registry-pull.sealed.yaml
echo "done. Commit the sealed file and open a pull request; Argo CD applies it to app-$ENV once the environment is enabled."
