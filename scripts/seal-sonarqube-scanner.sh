#!/usr/bin/env bash
# Seal the token the Jenkins SonarQube scan uses to publish its analysis:
#
#   ci/sonarqube-scanner -> platform/jenkins/extras/sonarqube-scanner.sealed.yaml
#       key token: a SonarQube analysis token. The scan pod of Jenkinsfile.security mounts it at
#       /run/sonarqube-scanner, OPTIONALLY: until this Secret exists the SonarQube stage says it skips.
#
#   With `--project KEY` the Secret is named after the project instead, one per project:
#   ci/sonarqube-scanner-KEY -> platform/jenkins/extras/sonarqube-scanner-KEY.sealed.yaml. A Project Analysis Token is
#   bound to ONE project, so every project that Jenkins analyses needs its own token and its own Secret. The sample
#   app's SonarQube stage reads `sonarqube-scanner-mnmsw-sample-app`:
#       scripts/seal-sonarqube-scanner.sh --project mnmsw-sample-app
#
# First, in SonarQube (https://sonarqube.lab.internal, as an administrator), by hand:
#   1. Projects, Create project, Manually: project key `mnmsw-k8s` (it must match sonar-project.properties; for the
#      sample app the key is `mnmsw-sample-app`),
#      display name anything, main branch `main`. New code: "Previous version" is fine to start with.
#   2. On that project: Project Settings, or My Account, Security, "Generate token": type "Project Analysis Token",
#      the project above, a name like `jenkins`, an expiry you will remember. Copy it once; SonarQube shows it once.
# Then run this script and paste the token. Nothing is echoed or printed, and the token is never written to disk
# unencrypted. (A project analysis token can only publish analyses for that one project; it cannot read or change
# anything else, which is why it is used and not a user token.)
#
# Non-interactive (for testing): SONARQUBE_SCANNER_TOKEN in the environment.
# Safe to re-run: an existing file is kept; `--rotate` replaces it (new token in SonarQube first, then here, commit,
# merge, sync the jenkins Application: scan pods read the Secret when they start, no restart).
#
# Needs: kubeseal, python3, and a way to get the sealing certificate (see lib/seal.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/seal.sh
require_tools kubeseal python3

ROTATE=0
PROJECT=
while [ $# -gt 0 ]; do
  case "$1" in
    --rotate) ROTATE=1; shift ;;
    --project)
      [ $# -ge 2 ] || { echo "--project needs a project key" >&2; exit 2; }
      PROJECT=$2; shift 2 ;;
    *) echo "unknown argument: $1 (use --rotate, --project KEY)" >&2; exit 2 ;;
  esac
done
# The key becomes part of a Secret name, which Kubernetes limits to lowercase letters, digits and dashes.
case "$PROJECT" in
  "") NAME=sonarqube-scanner ;;
  *[!a-z0-9-]*|-*|*-) echo "the project key must be lowercase letters, digits and dashes, not starting or ending with a dash (got: $PROJECT)" >&2; exit 2 ;;
  *) NAME=sonarqube-scanner-$PROJECT ;;
esac
OUT=platform/jenkins/extras/$NAME.sealed.yaml
if [ -e "$OUT" ] && [ "$ROTATE" -eq 0 ]; then
  echo "keeping $OUT (--rotate replaces it)"; exit 0
fi

token=${SONARQUBE_SCANNER_TOKEN:-}
if [ -z "$token" ]; then read -r -s -p "SonarQube analysis token (not shown): " token </dev/tty; echo; fi
[ -n "$token" ] || { echo "a token is required" >&2; exit 1; }
# The token is read with `cat` and exported, so whitespace or a newline inside it would change what the scanner sends.
case "$token" in *[[:space:]]*) echo "the token must not contain whitespace" >&2; exit 1 ;; esac

ensure_cert
export SONARQUBE_SCANNER_TOKEN="$token"
unset token
seal "$NAME" ci "$OUT" "app.kubernetes.io/part-of=kubernetes-platform" token=SONARQUBE_SCANNER_TOKEN
unset SONARQUBE_SCANNER_TOKEN

add_resource platform/jenkins/extras "$NAME.sealed.yaml"
echo "done. Commit the sealed file, merge, then sync ONLY that object of the jenkins Application."
echo "The token is readable only from the cluster Secret ci/$NAME."
