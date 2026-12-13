#!/usr/bin/env bash
# STATUS: not wired into Jenkins at the moment. platform/jenkins/values.yaml declares no credentials: the SonarQube
# credential lives in the Jenkins home volume and there is no Slack token yet (slackSend has failOnError: false).
# Use this script once a Slack bot token exists, then declare both credentials again (see the comment above where
# the `credentials` block used to be in values.yaml).
#
# Seal the two tokens that Jenkins keeps as credentials, so they live in git (encrypted) and not only in the Jenkins UI:
#
#   ci/jenkins-credentials -> platform/jenkins/extras/jenkins-credentials.sealed.yaml
#       key slack-ci-token   the Slack bot token (xoxb-...) the pipeline posts build results to #ci-builds with
#       key sonarqube-token  a SonarQube Project Analysis Token for the project `mnmsw-api-spec`
#
# Why both in one Secret: once Jenkins configuration as code declares ANY credential, it owns the whole credential
# store and rebuilds it from the YAML on every start. A credential made in the UI and not listed there is dropped.
# The SonarQube credential was made in the UI, so declaring only the Slack one would silently delete it, and the scan
# stage would then fail with 401. Both are declared, both come from this Secret. (Jenkins reads them as
# ${jenkins-credentials-slack-ci-token} and ${jenkins-credentials-sonarqube-token}, as wired in PR #133.)
#
# First, by hand:
#   Slack     https://api.slack.com/apps -> Create New App -> From scratch (any name, your workspace).
#             OAuth & Permissions -> Bot Token Scopes: `chat:write`. Install to Workspace. Copy the "Bot User OAuth
#             Token" (starts with xoxb-). In Slack, invite the app to #ci-builds (/invite @<app name>) or give it
#             `chat:write.public`. This is NOT an incoming webhook: the Slack plugin's slackSend needs a bot token.
#   SonarQube https://sonarqube.lab.internal -> My Account -> Security -> Generate token: type "Project Analysis
#             Token", project mnmsw-api-spec, a name like `jenkins`, an expiry you will remember. SonarQube shows it
#             once. A user token (squ_...) is refused below: it can do far more than publish analyses.
# Then run this script and paste both tokens. Nothing is echoed or printed, and neither is written to disk unencrypted.
#
# Order that is safe (the jenkins Application is OutOfSync on other objects, so never sync the whole Application):
#   1. run this script; commit the sealed file and the line it adds to platform/jenkins/extras/kustomization.yaml
#   2. pull request, merge, then sync ONLY SealedSecret ci/jenkins-credentials of the jenkins Application
#   3. only now merge the pull request that wires the Secret into platform/jenkins/values.yaml (Jenkins will not start
#      without the Secret once it is mounted), then sync the jenkins Application: Jenkins restarts once
#
# Non-interactive (for testing): SLACK_CI_TOKEN and SONARQUBE_TOKEN in the environment.
# Safe to re-run: an existing file is kept; `--rotate` replaces it (new tokens first in Slack and SonarQube, then here,
# commit, merge, sync that object, restart Jenkins: it reads the credentials at start).
#
# Needs: kubeseal, python3 (the sealing certificate is committed, so no cluster access is needed).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/seal.sh
require_tools kubeseal python3

ROTATE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --rotate) ROTATE=1; shift ;;
    *) echo "unknown argument: $1 (use --rotate)" >&2; exit 2 ;;
  esac
done
NAME=jenkins-credentials
OUT=platform/jenkins/extras/$NAME.sealed.yaml
if [ -e "$OUT" ] && [ "$ROTATE" -eq 0 ]; then
  echo "keeping $OUT (--rotate replaces it)"; exit 0
fi

slack=${SLACK_CI_TOKEN:-}
if [ -z "$slack" ]; then read -r -s -p "Slack bot token, xoxb-... (not shown): " slack </dev/tty; echo; fi
sonar=${SONARQUBE_TOKEN:-}
if [ -z "$sonar" ]; then read -r -s -p "SonarQube Project Analysis Token for mnmsw-api-spec (not shown): " sonar </dev/tty; echo; fi
[ -n "$slack" ] && [ -n "$sonar" ] || { echo "both tokens are required" >&2; exit 1; }
# Whitespace or a newline inside a token would change what Jenkins sends.
case "$slack$sonar" in *[[:space:]]*) echo "a token must not contain whitespace" >&2; exit 1 ;; esac
case "$slack" in
  xoxb-*) ;;
  xoxp-*|xapp-*|xoxe-*|https://*) echo "that is not a bot token: slackSend needs the Bot User OAuth Token (xoxb-...), not a user token, an app-level token or a webhook URL" >&2; exit 1 ;;
  *) echo "the Slack token must start with xoxb-" >&2; exit 1 ;;
esac
case "$sonar" in
  sqp_*|sqa_*) ;;
  squ_*) echo "that is a SonarQube USER token: use a Project Analysis Token (sqp_...), which can only publish analyses" >&2; exit 1 ;;
  *) echo "a SonarQube analysis token starts with sqp_ (project) or sqa_ (global); got something else" >&2; exit 1 ;;
esac

ensure_cert
export SLACK_CI_TOKEN="$slack" SONARQUBE_TOKEN="$sonar"
unset slack sonar
seal "$NAME" ci "$OUT" "app.kubernetes.io/part-of=kubernetes-platform" slack-ci-token=SLACK_CI_TOKEN sonarqube-token=SONARQUBE_TOKEN
unset SLACK_CI_TOKEN SONARQUBE_TOKEN

add_resource platform/jenkins/extras "$NAME.sealed.yaml"
echo "done. Commit the sealed file and the kustomization line, merge, then sync ONLY that object of the jenkins Application."
echo "The tokens are readable only from the cluster Secret ci/$NAME."
