#!/usr/bin/env bash
# Seal the login the sample app's Jenkins pipeline uses to push images to, and read them from, the Nexus registry:
#
#   ci/registry-push -> platform/jenkins/extras/registry-push.sealed.yaml
#       key config.json: a Docker client config with one login for registry.lab.internal. The build pod (Kaniko)
#       mounts it at /kaniko/.docker, the scan and signing pods (Trivy, Cosign) at /run/registry-push with
#       DOCKER_CONFIG pointing there. It is OPTIONAL: until this Secret exists the Build stage builds the image
#       without pushing it, and the Scan and Sign stages do not run.
#
# First, in Nexus (https://nexus.lab.internal, as an administrator), by hand:
#   1. Repositories, Create repository, `docker (hosted)`: an HTTP connector on port 5000 (the Service and the Ingress
#      registry.lab.internal already send to it), "Allow anonymous docker pull" OFF, deployment policy "Allow redeploy"
#      is not needed (the pipeline tags every build differently).
#   2. Security, Realms: activate "Docker Bearer Token Realm" (Nexus asks for it for docker logins).
#   3. Security, Roles: a role with the privilege `nx-repository-view-docker-<that repository's name>-*` (every action
#      on that one repository, so it can push, read and list, and nothing else).
#   4. Security, Users: a user for the pipeline (say `ci-registry`) with that role and a long random password.
# Then run this script and give it that user and password. Nothing is echoed, and the password is never written to
# disk unencrypted. This credential is limited to the Docker registry; Jenkins job configuration and
# pipeline code are maintained in mnmsw-api-spec.
#
# Non-interactive (for testing): REGISTRY_USER and REGISTRY_PASSWORD in the environment.
# Safe to re-run: an existing file is kept; `--rotate` replaces it (new password in Nexus first, then here, commit,
# merge, sync ONLY that object of the jenkins Application: pods read the Secret when they start, no restart).
#
# Needs: kubeseal, python3, and a way to get the sealing certificate (see lib/seal.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/seal.sh
require_tools kubeseal python3

OUT=platform/jenkins/extras/registry-push.sealed.yaml
REGISTRY_HOST=${REGISTRY_HOST:-registry.lab.internal}

ROTATE=0
for arg in "$@"; do
  case "$arg" in
    --rotate) ROTATE=1 ;;
    *) echo "unknown argument: $arg (use --rotate)" >&2; exit 2 ;;
  esac
done
if [ -e "$OUT" ] && [ "$ROTATE" -eq 0 ]; then
  echo "keeping $OUT (--rotate replaces it)"; exit 0
fi

user=${REGISTRY_USER:-}
if [ -z "$user" ]; then read -r -p "Nexus registry user (for $REGISTRY_HOST): " user </dev/tty; fi
[ -n "$user" ] || { echo "a user is required" >&2; exit 1; }
password=${REGISTRY_PASSWORD:-}
if [ -z "$password" ]; then read -r -s -p "Password for $user (not shown): " password </dev/tty; echo; fi
[ -n "$password" ] || { echo "a password is required" >&2; exit 1; }
# A colon in the user name would split `user:password` in the wrong place.
case "$user" in *:*) echo "the user name must not contain ':'" >&2; exit 1 ;; esac

ensure_cert
export REGISTRY_USER="$user" REGISTRY_PASSWORD="$password" REGISTRY_HOST
unset user password
# The Docker config format: {"auths": {"<host>": {"auth": base64("user:password")}}}. Built from the environment so
# the password is never an argument (it would show in `ps`).
REGISTRY_DOCKER_CONFIG=$(python3 - <<'PY'
import base64, json, os
auth = base64.b64encode(f"{os.environ['REGISTRY_USER']}:{os.environ['REGISTRY_PASSWORD']}".encode()).decode()
print(json.dumps({"auths": {os.environ["REGISTRY_HOST"]: {"auth": auth}}}))
PY
)
export REGISTRY_DOCKER_CONFIG
unset REGISTRY_USER REGISTRY_PASSWORD
seal registry-push ci "$OUT" "app.kubernetes.io/part-of=kubernetes-platform" config.json=REGISTRY_DOCKER_CONFIG
unset REGISTRY_DOCKER_CONFIG

add_resource platform/jenkins/extras registry-push.sealed.yaml
echo "done. Commit the sealed file, merge, then sync ONLY that object of the jenkins Application."
echo "The login is readable only from the cluster Secret ci/registry-push."
