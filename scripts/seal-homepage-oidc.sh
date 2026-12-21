#!/usr/bin/env bash
# Seal Homepage's confidential client secret for both the proxy and a fresh realm import.
# Offline: requires the committed public sealing certificate; never contacts Keycloak or Kubernetes.
# Existing files are kept. --rotate replaces BOTH files and the cookie key (invalidating sessions).
# --client-secret-stdin accepts the existing Keycloak client's secret instead of generating one.
# See docs/runbooks/homepage-keycloak.md before activating or rotating a running client.
set +x
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
source scripts/lib/seal.sh

OUT_PROXY=apps/homepage/overlays/prod/auth/homepage-oidc.sealed.yaml
OUT_REALM=platform/identity-realm/homepage-client-secret.sealed.yaml
ROTATE=0
FROM_STDIN=0
for arg in "$@"; do
  case "$arg" in
    --rotate) ROTATE=1 ;;
    --client-secret-stdin) FROM_STDIN=1 ;;
    *) echo "unknown argument: $arg (use --rotate and/or --client-secret-stdin)" >&2; exit 2 ;;
  esac
done

n=0
for file in "$OUT_PROXY" "$OUT_REALM"; do
  if [ -e "$file" ]; then n=$((n + 1)); fi
done
if [ "$ROTATE" -eq 0 ] && [ "$n" -ne 0 ]; then
  if [ "$n" -ne 2 ]; then
    echo "only one Homepage sealed file exists; restore its pair or use --rotate to replace both" >&2
    exit 1
  fi
  if [ "$FROM_STDIN" -eq 1 ]; then
    echo "existing Homepage secrets will not be replaced without --rotate" >&2
    exit 1
  fi
  add_resource "$(dirname "$OUT_PROXY")" "$(basename "$OUT_PROXY")"
  add_resource "$(dirname "$OUT_REALM")" "$(basename "$OUT_REALM")"
  echo "keeping both Homepage sealed files (--rotate explicitly replaces them)"
  exit 0
fi

require_tools kubeseal openssl python3
[ -s "$CERT" ] || { echo "missing public sealing certificate: $CERT" >&2; exit 1; }
ensure_cert

# Finish BOTH encryptions before replacing either destination; a failed seal keeps the old pair.
stage=$(mktemp -d "$(dirname "$OUT_PROXY")/.homepage-oidc.XXXXXX")
trap 'rm -rf "$stage"; unset HOMEPAGE_CLIENT_SECRET HOMEPAGE_COOKIE_SECRET' EXIT
if [ "$FROM_STDIN" -eq 1 ]; then
  HOMEPAGE_CLIENT_SECRET=$(python3 -c '
import sys
value = sys.stdin.read(1026)
if value.endswith("\n"):
    value = value[:-1]
if not 16 <= len(value) <= 1024 or not value.isprintable() or any(c.isspace() for c in value):
    sys.exit("expected one non-empty client secret (16-1024 characters) on stdin")
sys.stdout.write(value)
')
else
  HOMEPAGE_CLIENT_SECRET=$(random_token)
fi
# oauth2-proxy needs 16/24/32 decoded bytes. lib/seal.sh's 36-byte random_token is NOT a cookie key.
HOMEPAGE_COOKIE_SECRET=$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '\n')
export HOMEPAGE_CLIENT_SECRET HOMEPAGE_COOKIE_SECRET
seal homepage-oidc platform "$stage/proxy.yaml" "app.kubernetes.io/name=homepage-auth" \
  client-secret=HOMEPAGE_CLIENT_SECRET cookie-secret=HOMEPAGE_COOKIE_SECRET
seal keycloak-homepage-client-secret identity "$stage/realm.yaml" "" \
  HOMEPAGE_CLIENT_SECRET=HOMEPAGE_CLIENT_SECRET
unset HOMEPAGE_CLIENT_SECRET HOMEPAGE_COOKIE_SECRET
mv "$stage/proxy.yaml" "$OUT_PROXY"
mv "$stage/realm.yaml" "$OUT_REALM"
add_resource "$(dirname "$OUT_PROXY")" "$(basename "$OUT_PROXY")"
add_resource "$(dirname "$OUT_REALM")" "$(basename "$OUT_REALM")"
echo "sealed both Homepage files; review them together before committing or syncing"
