#!/usr/bin/env bash
# Seal the ping URL of the OUTSIDE HEARTBEAT: a dead-man's-switch check that lives outside the cluster and alerts a
# person when its pings STOP. Alertmanager sends it the `Watchdog` alert (always firing while Prometheus and
# Alertmanager work) about every 3 minutes, so silence means one of them, the node they run on, the network, or the
# whole cluster is down: the one failure no in-cluster alert can report.
#
# The URL goes in as one more key, `heartbeat-url`, of the SealedSecret Alertmanager already mounts
# (monitoring/alertmanager-slack, platform/kube-prometheus-stack/extras/alertmanager-slack.sealed.yaml), merged in with
# `kubeseal --merge-into`: the Slack keys are not asked for again and are not touched, and because the Secret is
# already mounted the Alertmanager pod does not restart (it sees the new file within about a minute).
#
# The URL is a credential of sorts: anyone who has it can fake a heartbeat (it grants no access to anything else).
# The repository is public, so it is never committed in the clear: this script only ever writes ciphertext, prints
# nothing about the URL, and never writes it to disk unencrypted.
#
# First, by hand, at a dead-man's-switch service (one free check is enough):
#   * https://healthchecks.io (free plan): New check, name `homelab-alertmanager`, Period 5 minutes, Grace 5 minutes.
#     Under Integrations connect where you want to be told (email, or its Slack integration into a channel).
#     Copy the check's ping URL (https://hc-ping.com/<uuid>).
#   * Others work the same if they accept an HTTP POST on an https URL without a query string (Dead Man's Snitch,
#     Cronitor, Better Stack heartbeats). The period must be longer than the ~3 minute ping interval (the config asks for 2, Alertmanager lands on 3).
# Then run this script and paste the URL (nothing is echoed). Non-interactive (for testing): HEARTBEAT_URL set in the
# environment. Safe to re-run: a key that exists is kept; `--rotate` replaces it (make a new check or reset the URL
# at the service first).
#
# Afterwards: commit, merge, then sync ONLY these two objects of the kube-prometheus-stack Application, in this order
#   1. SealedSecret monitoring/alertmanager-slack      (adds the key; the Secret gains `heartbeat-url`)
#   2. Secret monitoring/alertmanager-kube-prometheus-stack-alertmanager   (the route and the receiver; the
#      config-reloader loads it, no restart)
# If the config goes first nothing breaks: every ping fails with a log line until the key exists.
#
# Needs: kubeseal, python3 (the certificate is committed, no cluster access is needed).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/seal.sh
require_tools kubeseal python3

SEALED=platform/kube-prometheus-stack/extras/alertmanager-slack.sealed.yaml

ROTATE=0
for arg in "$@"; do
  case "$arg" in
    --rotate) ROTATE=1 ;;
    *) echo "unknown argument: $arg (use --rotate)" >&2; exit 2 ;;
  esac
done

[ -s "$SEALED" ] || { echo "$SEALED is missing: run scripts/seal-slack-webhooks.sh first (the heartbeat URL is one more key of that Secret)" >&2; exit 1; }
if grep -q '^    heartbeat-url:' "$SEALED" && [ "$ROTATE" -eq 0 ]; then
  echo "keeping the heartbeat-url already in $SEALED (--rotate replaces it)"
  exit 0
fi

# https, a host, a path, and nothing that could matter to a config file: no query string, quote, space or backslash.
URL_RE='^https://[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?/[A-Za-z0-9_./-]+$'
val=${HEARTBEAT_URL:-}
if [ -z "$val" ]; then
  read -r -s -p "Heartbeat ping URL (not shown): " val </dev/tty
  echo
fi
[[ "$val" =~ $URL_RE ]] || { echo "that does not look like a heartbeat ping URL (https://host/path, no query string; healthchecks.io: https://hc-ping.com/<uuid>)" >&2; exit 1; }
case "$val" in
  https://hooks.slack.com/*) echo "that is a Slack webhook, not a heartbeat URL" >&2; exit 1 ;;
esac
export HEARTBEAT_URL=$val

ensure_cert
cp "$SEALED" "$SEALED.tmp"
python3 - <<'PY' | kubeseal --cert "$CERT" --scope strict --format yaml --merge-into "$SEALED.tmp"
import base64, json, os
# Same name and namespace as the existing SealedSecret: strict scope binds the ciphertext to exactly these.
print(json.dumps({"apiVersion": "v1", "kind": "Secret",
                  "metadata": {"name": "alertmanager-slack", "namespace": "monitoring"},
                  "type": "Opaque",
                  "data": {"heartbeat-url": base64.b64encode(os.environ["HEARTBEAT_URL"].encode()).decode()}}))
PY
unset HEARTBEAT_URL val

# The merge must have added the key and kept both Slack keys; otherwise leave the original file alone.
for k in webhook-critical webhook-warning heartbeat-url; do
  grep -q "^    $k: " "$SEALED.tmp" || { rm -f "$SEALED.tmp"; echo "merging failed: $k is missing from the result; $SEALED is unchanged" >&2; exit 1; }
done
mv "$SEALED.tmp" "$SEALED"
echo "sealed  monitoring/alertmanager-slack key heartbeat-url -> $SEALED"
echo "done. Commit, merge, then sync only the SealedSecret and then the Alertmanager config Secret (see the header)."
