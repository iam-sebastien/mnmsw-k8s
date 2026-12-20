#!/usr/bin/env bash
# The GitHub -> Jenkins push webhook: one shared secret, sealed for Jenkins and given to GitHub in the same
# run, so it is never printed, never an argument and never written to disk unencrypted.
#
#   ci/github-webhook (key `secret`)     -> platform/jenkins/extras/github-webhook.sealed.yaml
#                                           (JCasC turns it into the SYSTEM-scoped credential the GitHub plugin
#                                           checks every delivery's X-Hub-Signature-256 against)
#   a `push` webhook on mnmsw-api-spec    -> https://jenkins-webhook.<tailnet>.ts.net/github-webhook/
#                                           (Tailscale Funnel: platform/jenkins/extras/github-webhook-funnel.yaml)
#
#   scripts/seal-github-webhook.sh             make both, the webhook INACTIVE (GitHub sends nothing yet)
#   scripts/seal-github-webhook.sh --activate  turn the webhook on, once Jenkins has the secret and Funnel is up
#   scripts/seal-github-webhook.sh --rotate    new secret on both sides; Jenkins refuses deliveries until the
#                                              new sealed file is merged and synced
#
# Needs kubeseal, python3, openssl and gh, logged in as someone who may manage the repository's webhooks.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/seal.sh

REPO=iam-sebastien/mnmsw-api-spec
URL=https://jenkins-webhook.taila775f0.ts.net/github-webhook/
OUT=platform/jenkins/extras/github-webhook.sealed.yaml
MODE=create
for arg in "$@"; do
  case "$arg" in
    --activate) MODE=activate ;;
    --rotate) MODE=rotate ;;
    *) echo "unknown argument: $arg (use --activate or --rotate)" >&2; exit 2 ;;
  esac
done
require_tools gh python3

hook_id=$(gh api "repos/$REPO/hooks" --jq "[.[] | select(.config.url == \"$URL\")][0].id // empty")

if [ "$MODE" = activate ]; then
  [ -n "$hook_id" ] || { echo "no webhook for $URL on $REPO: run this script without arguments first" >&2; exit 1; }
  gh api --method PATCH "repos/$REPO/hooks/$hook_id" -F active=true --jq '"webhook \(.id) active=\(.active)"'
  exit 0
fi
if [ "$MODE" = create ] && [ -e "$OUT" ]; then
  echo "keeping $OUT (--rotate makes a new secret for both sides)"; exit 0
fi
if [ "$MODE" = create ] && [ -n "$hook_id" ]; then
  echo "webhook $hook_id already exists but $OUT does not: its secret is lost, use --rotate" >&2; exit 1
fi

require_tools kubeseal openssl
ensure_cert
WEBHOOK_SECRET=$(random_token)
export WEBHOOK_SECRET
seal github-webhook ci "$OUT" "app.kubernetes.io/part-of=kubernetes-platform" secret=WEBHOOK_SECRET

# The request body is built from the environment and sent on stdin. A new webhook starts inactive; a rotated one keeps
# whatever `active` it had, so only the secret changes.
body() {
  python3 -I - "$URL" "$1" <<'PY'
import json, os, sys
url, new = sys.argv[1], sys.argv[2] == "new"
config = {"url": url, "content_type": "json", "insecure_ssl": "0", "secret": os.environ["WEBHOOK_SECRET"]}
print(json.dumps({"name": "web", "active": False, "events": ["push"], "config": config} if new else {"config": config}))
PY
}
if [ -n "$hook_id" ]; then
  out=$(body update | gh api --method PATCH "repos/$REPO/hooks/$hook_id" --input - --jq '"webhook \(.id) updated, active=\(.active)"') \
    || { echo "GitHub refused the new secret; $OUT is already the new one, so run --rotate again" >&2; exit 1; }
else
  out=$(body new | gh api --method POST "repos/$REPO/hooks" --input - --jq '"webhook \(.id) created, active=\(.active)"') \
    || { rm -f "$OUT"; echo "GitHub refused the webhook; nothing was kept" >&2; exit 1; }
fi
unset WEBHOOK_SECRET
echo "$out"
grep -qx "  - github-webhook.sealed.yaml" platform/jenkins/extras/kustomization.yaml \
  || echo "list github-webhook.sealed.yaml under resources: in platform/jenkins/extras/kustomization.yaml" >&2
echo "done. Commit $OUT; after it is synced and the Funnel ingress answers, run: $0 --activate"
