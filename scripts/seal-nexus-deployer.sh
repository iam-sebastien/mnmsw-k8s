#!/usr/bin/env bash
# Seal the credential the Jenkins build uses to publish to Nexus:
#
#   ci/nexus-deployer -> platform/jenkins/extras/nexus-deployer.sealed.yaml
#       key netrc: one line, `machine <nexus host> login <user> password <password>`, the format curl reads
#       with --netrc-file (scripts/publish-to-nexus.sh). The agent pod mounts it at /run/nexus-deployer,
#       OPTIONALLY: until this Secret exists the Jenkinsfile skips the publish stage.
#
# First, in Nexus (as admin), by hand: create the raw hosted repository `manifests` ("Allow redeploy" =
# Disable), a role with only nx-repository-view-raw-manifests-{browse,read,add,edit}, and a user `jenkins`
# with that role and a long random password. Then run this script and type that user and password; nothing
# is echoed or printed, and the password is never written to disk unencrypted.
#
# Non-interactive (for testing): NEXUS_DEPLOYER_USER and NEXUS_DEPLOYER_PASSWORD in the environment.
# Safe to re-run: an existing file is kept; `--rotate` replaces it (new password in Nexus first, then here,
# commit, merge, sync the jenkins Application: agent pods read the Secret when they start, no restart).
# NEXUS_HOST overrides the host name in the netrc (default: the in-cluster Service, which must match the
# host in NEXUS_URL of publish-to-nexus.sh).
#
# Needs: kubeseal, python3, and a way to get the sealing certificate (see lib/seal.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/seal.sh
require_tools kubeseal python3

OUT=platform/jenkins/extras/nexus-deployer.sealed.yaml
HOST=${NEXUS_HOST:-nexus.artifacts.svc.cluster.local}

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

user=${NEXUS_DEPLOYER_USER:-}
pass=${NEXUS_DEPLOYER_PASSWORD:-}
if [ -z "$user" ]; then read -r -p "Nexus user (the account with add/edit on the raw repo): " user </dev/tty; fi
if [ -z "$pass" ]; then read -r -s -p "Nexus password (not shown): " pass </dev/tty; echo; fi
[ -n "$user" ] && [ -n "$pass" ] || { echo "user and password are both required" >&2; exit 1; }
# A netrc is whitespace-separated words, so a space or newline would change what curl reads.
case "$user$pass" in *[[:space:]]*) echo "user and password must not contain whitespace" >&2; exit 1 ;; esac
[ "$user" != admin ] || echo "warning: this is the Nexus admin. Use a least-privilege account for publishing." >&2

ensure_cert
export NEXUS_NETRC="machine $HOST login $user password $pass"
unset pass
seal nexus-deployer ci "$OUT" "app.kubernetes.io/part-of=kubernetes-platform" netrc=NEXUS_NETRC
unset NEXUS_NETRC

add_resource platform/jenkins/extras nexus-deployer.sealed.yaml
echo "done. Commit the sealed file, merge, then sync ONLY that object of the jenkins Application."
echo "The credential is readable only from the cluster Secret ci/nexus-deployer."
