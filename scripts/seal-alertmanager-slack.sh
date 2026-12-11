#!/usr/bin/env bash
# Seal the Slack incoming-webhook URLs that Alertmanager posts alerts to:
#
#   monitoring/alertmanager-slack -> platform/kube-prometheus-stack/extras/alertmanager-slack.sealed.yaml
#       key webhook-critical: the webhook of the channel for CRITICAL alerts (@here, repeats every 4 hours)
#       key webhook-warning:  the webhook of the channel for everything else (repeats every 12 hours)
#       Alertmanager mounts the Secret as FILES (`api_url_file`, see platform/kube-prometheus-stack/values.yaml),
#       so the URLs are never in git, in the rendered config or in an environment variable of the pod.
#
# Each URL is a credential: anyone who has it can post to that channel. The repository is public, so it must
# never be committed in the clear (the script only ever writes a SealedSecret).
#
# First, in Slack, by hand: create an app (api.slack.com/apps -> Create New App -> From scratch), turn on
# Incoming Webhooks, and for each of two channels (for example #alerts-critical and #alerts) choose "Add New
# Webhook to Workspace", pick the channel, copy the URL. One channel is fine too: give the same URL twice (or
# press Enter at the second prompt). Then run this script and paste the URLs: nothing is echoed or printed,
# and the URLs are never written to disk unencrypted.
#
# Non-interactive (for testing): SLACK_WEBHOOK_CRITICAL_URL and, optionally, SLACK_WEBHOOK_WARNING_URL
# (default: the same as the critical one) in the environment.
# Safe to re-run: an existing file is kept; `--rotate` replaces it (revoke the old webhooks in Slack, make new
# ones, run this, commit, merge, sync the SealedSecret of the kube-prometheus-stack Application: Alertmanager
# reads the files again within about a minute, no restart).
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

crit=${SLACK_WEBHOOK_CRITICAL_URL:-}
warn=${SLACK_WEBHOOK_WARNING_URL:-}
# Prompt only when the critical URL was not given in the environment; then the warning one is optional.
if [ -z "$crit" ]; then
  read -r -s -p "Slack webhook URL for CRITICAL alerts (not shown): " crit </dev/tty; echo
  if [ -z "$warn" ]; then read -r -s -p "Slack webhook URL for WARNING alerts (not shown; Enter = the same as critical): " warn </dev/tty; echo; fi
fi
[ -n "$warn" ] || warn=$crit
for u in "$crit" "$warn"; do
  case "$u" in
    https://hooks.slack.com/services/*) ;;
    *) echo "that does not look like a Slack incoming webhook (https://hooks.slack.com/services/...)" >&2; exit 1 ;;
  esac
  case "$u" in *[[:space:]]*) echo "a URL must not contain whitespace" >&2; exit 1 ;; esac
done

ensure_cert
export SLACK_WEBHOOK_CRITICAL_URL="$crit" SLACK_WEBHOOK_WARNING_URL="$warn"
unset crit warn u
seal alertmanager-slack monitoring "$OUT" "app.kubernetes.io/part-of=kubernetes-platform" \
  webhook-critical=SLACK_WEBHOOK_CRITICAL_URL webhook-warning=SLACK_WEBHOOK_WARNING_URL
unset SLACK_WEBHOOK_CRITICAL_URL SLACK_WEBHOOK_WARNING_URL

add_resource platform/kube-prometheus-stack/extras alertmanager-slack.sealed.yaml
echo "done. Commit the sealed file, merge, then sync ONLY that object of the kube-prometheus-stack Application."
echo "The webhooks are readable only from the cluster Secret monitoring/alertmanager-slack."
