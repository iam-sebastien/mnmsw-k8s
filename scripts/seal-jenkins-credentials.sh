#!/usr/bin/env bash
# STATUS: seals the SonarQube token that the pipeline's scan stage logs in with. The Slack token is optional: there is
# none yet (slackSend has failOnError: false), so press Enter at the Slack prompt to seal the SonarQube token alone.
# platform/jenkins/values.yaml declares the credential (in the `github-webhook` config script's `credentials:` list) and
# mounts this Secret; that change is merged AFTER this Secret is synced (see the order below).
#
# Seal the tokens that Jenkins keeps as credentials, so they live in git (encrypted) and not only in the Jenkins UI:
#
#   ci/jenkins-credentials -> platform/jenkins/extras/jenkins-credentials.sealed.yaml
#       key sonarqube-token  a SonarQube Project Analysis Token for the project `mnmsw-api-spec` (required)
#       key slack-ci-token   the Slack bot token (xoxb-...) the pipeline posts build results to #ci-builds with (optional;
#                            to add it later, re-run with --rotate and enter BOTH tokens: a sealed value cannot be read
#                            back, and declare the `slack-ci-token` credential in values.yaml next to the SonarQube one)
#
# Why in git and not in the UI: Jenkins configuration as code declares credentials (the GitHub webhook secret, PR #155),
# so it owns the whole credential store and rebuilds it from the YAML on every start. A credential made in the UI and
# not listed there is dropped. That removed the SonarQube credential at the restart of 2026-12-21, and the scan stage
# then failed with 401 (builds 29 and 30). (Jenkins reads this Secret as ${jenkins-credentials-sonarqube-token} and
# ${jenkins-credentials-slack-ci-token}.)
#
# First, by hand:
#   Slack     https://api.slack.com/apps -> Create New App -> From scratch (any name, your workspace).
#             OAuth & Permissions -> Bot Token Scopes: `chat:write`. Install to Workspace. Copy the "Bot User OAuth
#             Token" (starts with xoxb-). In Slack, invite the app to #ci-builds (/invite @<app name>) or give it
#             `chat:write.public`. This is NOT an incoming webhook: the Slack plugin's slackSend needs a bot token.
#   SonarQube https://sonarqube.lab.internal -> My Account -> Security -> Generate token: type "Project Analysis
#             Token", project mnmsw-api-spec, a name like `jenkins`, an expiry you will remember. SonarQube shows it
#             once. A user token (squ_...) is refused below: it can do far more than publish analyses.
# Then run this script and paste the token(s). Nothing is echoed or printed, and none is written to disk unencrypted.
#
# Order that is safe (Jenkins will not start with a mounted Secret that does not exist):
#   1. run this script; commit the sealed file and the line it adds to platform/jenkins/extras/kustomization.yaml
#   2. pull request, merge. The jenkins Application syncs by itself (automated, prune off) and the sealed-secrets
#      controller creates ci/jenkins-credentials. Check:  kubectl -n ci get secret jenkins-credentials
#      (If automated sync is ever turned off, sync ONLY that SealedSecret: the Application can be OutOfSync on
#      other objects, so never sync the whole Application blind.)
#   3. only now merge the pull request that wires the Secret into platform/jenkins/values.yaml. It applies the same
#      way, and Jenkins restarts once.
#
# Non-interactive (for testing): SONARQUBE_TOKEN in the environment, and SLACK_CI_TOKEN (set it to nothing to skip Slack).
# Safe to re-run: an existing file is kept; `--rotate` replaces it (new tokens first in Slack and SonarQube, then here,
# commit, merge (Argo CD applies it), restart Jenkins: it reads the credentials at start).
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

sonar=${SONARQUBE_TOKEN:-}
if [ -z "$sonar" ]; then read -r -s -p "SonarQube Project Analysis Token for mnmsw-api-spec (not shown): " sonar </dev/tty; echo; fi
[ -n "$sonar" ] || { echo "the SonarQube token is required" >&2; exit 1; }
# Slack is optional. A SLACK_CI_TOKEN that is set but empty means "skip" without a prompt (for non-interactive runs).
slack=${SLACK_CI_TOKEN:-}
if [ -z "${SLACK_CI_TOKEN+x}" ]; then read -r -s -p "Slack bot token, xoxb-... (not shown; Enter to skip): " slack </dev/tty; echo; fi
# Whitespace or a newline inside a token would change what Jenkins sends.
case "$slack$sonar" in *[[:space:]]*) echo "a token must not contain whitespace" >&2; exit 1 ;; esac
if [ -n "$slack" ]; then
  case "$slack" in
    xoxb-*) ;;
    xoxp-*|xapp-*|xoxe-*|https://*) echo "that is not a bot token: slackSend needs the Bot User OAuth Token (xoxb-...), not a user token, an app-level token or a webhook URL" >&2; exit 1 ;;
    *) echo "the Slack token must start with xoxb-" >&2; exit 1 ;;
  esac
fi
case "$sonar" in
  sqp_*|sqa_*) ;;
  squ_*) echo "that is a SonarQube USER token: use a Project Analysis Token (sqp_...), which can only publish analyses" >&2; exit 1 ;;
  *) echo "a SonarQube analysis token starts with sqp_ (project) or sqa_ (global); got something else" >&2; exit 1 ;;
esac

ensure_cert
export SLACK_CI_TOKEN="$slack" SONARQUBE_TOKEN="$sonar"
keys=(sonarqube-token=SONARQUBE_TOKEN)
[ -z "$slack" ] || keys+=(slack-ci-token=SLACK_CI_TOKEN)
unset slack sonar
seal "$NAME" ci "$OUT" "app.kubernetes.io/part-of=kubernetes-platform" "${keys[@]}"
unset SLACK_CI_TOKEN SONARQUBE_TOKEN

add_resource platform/jenkins/extras "$NAME.sealed.yaml"
echo "keys sealed: $(printf '%s ' "${keys[@]%%=*}")"
echo "done. Commit the sealed file and the kustomization line and merge. Check that ci/$NAME exists before you merge the change that mounts it."
echo "The tokens are readable only from the cluster Secret ci/$NAME."
