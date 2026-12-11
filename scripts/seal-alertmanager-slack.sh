#!/usr/bin/env bash
# Seal the Slack incoming-webhook URL that Alertmanager posts alerts to:
#
#   monitoring/alertmanager-slack -> platform/kube-prometheus-stack/extras/alertmanager-slack.sealed.yaml
#       key webhook-url: the whole URL, https://hooks.slack.com/services/T.../B.../...
#       Alertmanager mounts the Secret as a FILE (`api_url_file`, see platform/kube-prometheus-stack/values.yaml),
#       so the URL is never in git, in the rendered config or in an environment variable.
#
# The URL is a credential: anyone who has it can post to that channel. The repository is public, so it
# must never be committed in the clear (the script refuses to write anything but a SealedSecret).
#
# First, in Slack, by hand: create an app (api.slack.com/apps -> Create New App -> From scratch), turn on
# Incoming Webhooks, "Add New Webhook to Workspace", pick the channel for alerts, copy the URL. Then run this
# script and paste it: nothing is echoed or printed, and the URL is never written to disk unencrypted.
#
# Non-interactive (for testing): SLACK_WEBHOOK_URL in the environment.
# Safe to re-run: an existing file is kept; `--rotate` replaces it (revoke the old webhook in Slack, make a new
# one, run this, commit, merge, sync the SealedSecret of the kube-prometheus-stack Application: Alertmanager
# reads the file again within about a minute, no restart).
#
# Needs: kubeseal, python3, and a way to get the sealing certificate (see lib/seal.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/seal.sh
require_tools kubeseal python3

OUT=platform/kube-prometheus-stack/extras/alertmanager-slack.sealed.yaml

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

url=${SLACK_WEBHOOK_URL:-}
if [ -z "$url" ]; then read -r -s -p "Slack incoming webhook URL (not shown): " url </dev/tty; echo; fi
case "$url" in
  https://hooks.slack.com/services/*) ;;
  *) echo "that does not look like a Slack incoming webhook (https://hooks.slack.com/services/...)" >&2; exit 1 ;;
esac
case "$url" in *[[:space:]]*) echo "the URL must not contain whitespace" >&2; exit 1 ;; esac

ensure_cert
export SLACK_WEBHOOK_URL="$url"
unset url
seal alertmanager-slack monitoring "$OUT" "app.kubernetes.io/part-of=kubernetes-platform" webhook-url=SLACK_WEBHOOK_URL
unset SLACK_WEBHOOK_URL

add_resource platform/kube-prometheus-stack/extras alertmanager-slack.sealed.yaml
echo "done. Commit the sealed file, merge, then sync ONLY that object of the kube-prometheus-stack Application."
echo "The webhook is readable only from the cluster Secret monitoring/alertmanager-slack."
