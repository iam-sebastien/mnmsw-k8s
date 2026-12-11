#!/usr/bin/env bash
# Seal the Slack incoming-webhook URLs for the four channels this platform posts to. One webhook = one channel.
#
#   channel          who posts                  Secret (sealed file)
#   alerts-critical  Alertmanager, critical     monitoring/alertmanager-slack   key webhook-critical   -> platform/kube-prometheus-stack/extras/alertmanager-slack.sealed.yaml
#   alerts           Alertmanager, the rest     (same Secret)                   key webhook-warning
#   ci               Jenkins build results      ci/slack-ci                     key curlrc             -> platform/jenkins/extras/slack-ci.sealed.yaml
#   deploys          Argo CD sync results       gitops-system/argocd-notifications-secret
#                                                                               key slack-deploys-url  -> platform/argocd-config/argocd-notifications-secret.sealed.yaml
#   (the channel names are only suggestions: a webhook is bound to the channel you pick in Slack)
#
# Each URL is a credential: anyone who has it can post to that channel. The repository is public, so it must
# never be committed in the clear (this script only ever writes SealedSecrets). How each consumer reads it:
#   Alertmanager  as FILES (`api_url_file`)               platform/kube-prometheus-stack/values.yaml
#   Jenkins       as one curl config line, `url = "..."`   mounted at /run/slack-ci, read with curl -K (scripts/notify-slack.sh)
#   Argo CD       as `$slack-deploys-url` in its webhook service (platform/argocd-config/notifications/)
#
# First, in Slack, by hand: create an app (api.slack.com/apps -> Create New App -> From scratch), turn on Incoming
# Webhooks, and for each channel "Add New Webhook to Workspace", pick the channel, copy the URL. One channel for
# everything also works: at every prompt after the first, press Enter to reuse the first URL. Then run this script
# and paste the URLs: nothing is echoed or printed, and no URL is ever written to disk unencrypted.
#
# Non-interactive (for testing): SLACK_WEBHOOK_CRITICAL_URL set in the environment; SLACK_WEBHOOK_WARNING_URL,
# SLACK_WEBHOOK_CI_URL and SLACK_WEBHOOK_DEPLOYS_URL are optional and default to the critical one.
# Safe to re-run: a sealed file that exists is kept and its channel is not asked for. `--rotate` replaces all of
# them: revoke the old webhooks in Slack, make new ones, run this, commit, merge, and sync only the SealedSecrets
# (Alertmanager reads its files again within about a minute; build pods read theirs when they start; Argo CD
# re-reads its Secret without a restart).
#
# ONE LIVE-ONLY STEP, for Argo CD only: argocd-notifications-secret already exists (the Argo CD install created it,
# empty) and the Sealed Secrets controller does not take over a Secret it did not create. Before syncing the
# argocd-config Application, mark it once (this keeps any key already in it and lets the SealedSecret add its own):
#   kubectl -n gitops-system annotate secret argocd-notifications-secret \
#     sealedsecrets.bitnami.com/managed=true sealedsecrets.bitnami.com/patch=true
#
# Needs: kubeseal, python3, and a way to get the sealing certificate (see lib/seal.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/seal.sh
require_tools kubeseal python3

OUT_ALERTS=platform/kube-prometheus-stack/extras/alertmanager-slack.sealed.yaml
OUT_CI=platform/jenkins/extras/slack-ci.sealed.yaml
OUT_DEPLOYS=platform/argocd-config/argocd-notifications-secret.sealed.yaml

ROTATE=0
for arg in "$@"; do
  case "$arg" in
    --rotate) ROTATE=1 ;;
    *) echo "unknown argument: $arg (use --rotate)" >&2; exit 2 ;;
  esac
done

need() { [ "$ROTATE" -eq 1 ] || [ ! -e "$1" ]; }       # does this sealed file have to be (re)made?
NEED_ALERTS=0; NEED_CI=0; NEED_DEPLOYS=0
need "$OUT_ALERTS" && NEED_ALERTS=1
need "$OUT_CI" && NEED_CI=1
need "$OUT_DEPLOYS" && NEED_DEPLOYS=1
for f in "$OUT_ALERTS" "$OUT_CI" "$OUT_DEPLOYS"; do [ -e "$f" ] && [ "$ROTATE" -eq 0 ] && echo "keeping $f (--rotate replaces it)"; done
[ $((NEED_ALERTS + NEED_CI + NEED_DEPLOYS)) -gt 0 ] || exit 0

URL_RE='^https://hooks\.slack\.com/services/[A-Za-z0-9]+/[A-Za-z0-9]+/[A-Za-z0-9]+$'
NONINTERACTIVE=0; [ -n "${SLACK_WEBHOOK_CRITICAL_URL:-}" ] && NONINTERACTIVE=1
FIRST=""

# ask VARNAME "channel description": VARNAME may already be set in the environment. Never echoes the value.
ask() {
  local var=$1 what=$2 val=${!1:-}
  if [ -z "$val" ] && [ "$NONINTERACTIVE" -eq 0 ]; then
    if [ -z "$FIRST" ]; then read -r -s -p "Slack webhook URL for $what (not shown): " val </dev/tty
    else read -r -s -p "Slack webhook URL for $what (not shown; Enter = the first one): " val </dev/tty; fi
    echo
  fi
  [ -n "$val" ] || val=$FIRST
  [[ "$val" =~ $URL_RE ]] || { echo "that does not look like a Slack incoming webhook (https://hooks.slack.com/services/T.../B.../...)" >&2; exit 1; }
  [ -n "$FIRST" ] || FIRST=$val
  export "$var=$val"
}

[ "$NEED_ALERTS" -eq 1 ] && { ask SLACK_WEBHOOK_CRITICAL_URL "CRITICAL alerts"; ask SLACK_WEBHOOK_WARNING_URL "WARNING alerts"; }
[ "$NEED_CI" -eq 1 ] && ask SLACK_WEBHOOK_CI_URL "CI build results"
[ "$NEED_DEPLOYS" -eq 1 ] && ask SLACK_WEBHOOK_DEPLOYS_URL "CD deploy results (Argo CD)"
FIRST=""

ensure_cert
if [ "$NEED_ALERTS" -eq 1 ]; then
  seal alertmanager-slack monitoring "$OUT_ALERTS" "app.kubernetes.io/part-of=kubernetes-platform" \
    webhook-critical=SLACK_WEBHOOK_CRITICAL_URL webhook-warning=SLACK_WEBHOOK_WARNING_URL
  add_resource platform/kube-prometheus-stack/extras alertmanager-slack.sealed.yaml
fi
if [ "$NEED_CI" -eq 1 ]; then
  export SLACK_CI_CURLRC="url = \"$SLACK_WEBHOOK_CI_URL\""      # the URL matched URL_RE: no quote or backslash in it
  seal slack-ci ci "$OUT_CI" "app.kubernetes.io/part-of=kubernetes-platform" curlrc=SLACK_CI_CURLRC
  add_resource platform/jenkins/extras slack-ci.sealed.yaml
fi
if [ "$NEED_DEPLOYS" -eq 1 ]; then
  seal argocd-notifications-secret gitops-system "$OUT_DEPLOYS" "app.kubernetes.io/part-of=argocd" slack-deploys-url=SLACK_WEBHOOK_DEPLOYS_URL
  add_resource platform/argocd-config argocd-notifications-secret.sealed.yaml
fi
unset SLACK_WEBHOOK_CRITICAL_URL SLACK_WEBHOOK_WARNING_URL SLACK_WEBHOOK_CI_URL SLACK_WEBHOOK_DEPLOYS_URL SLACK_CI_CURLRC

echo "done. Commit the sealed files, merge, then sync only the SealedSecret objects of each Application."
[ "$NEED_DEPLOYS" -eq 1 ] && echo "Argo CD: first run the one kubectl annotate command in the header of scripts/seal-slack-webhooks.sh."
exit 0
