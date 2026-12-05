#!/usr/bin/env bash
# Export the private CA's PUBLIC certificate and (1) add it to Argo CD's oidc.config as `rootCA`,
# so argocd-server can verify Keycloak's TLS certificate, and (2) save it as lab-ca.crt (git-ignored)
# for trusting on your devices.
#
# Reads only the `tls.crt` field of the `lab-ca-root` Secret: never the private key. Safe to re-run
# (it rewrites the rootCA block). Needs kubectl access to the cluster and openssl.
set -euo pipefail
cd "$(dirname "$0")/.."

OIDC=platform/argocd-config/oidc.config
command -v openssl >/dev/null || { echo "missing tool: openssl" >&2; exit 2; }

pem=$(kubectl -n cert-manager get secret lab-ca-root -o jsonpath='{.data.tls\.crt}' | base64 -d)
[ -n "$pem" ] || { echo "lab-ca-root has no tls.crt (is cert-manager-config synced?)" >&2; exit 1; }

# Refuse to publish anything that isn't a CA certificate.
printf '%s\n' "$pem" | openssl x509 -noout -ext basicConstraints 2>/dev/null | grep -q 'CA:TRUE' \
  || { echo "tls.crt is not a CA certificate; refusing to use it" >&2; exit 1; }
printf '%s\n' "$pem" | grep -q 'PRIVATE KEY' && { echo "unexpected private key material" >&2; exit 1; }

printf '%s\n' "$pem" > lab-ca.crt
{
  # keep everything up to (not including) an existing rootCA block
  sed '/^rootCA:/,$d' "$OIDC"
  echo 'rootCA: |'
  printf '%s\n' "$pem" | sed 's/^/  /'
} > "$OIDC.new" && mv "$OIDC.new" "$OIDC"

echo "wrote rootCA into $OIDC and the certificate to lab-ca.crt (git-ignored)"
openssl x509 -in lab-ca.crt -noout -subject -enddate -fingerprint -sha256
echo "Compare the fingerprint with the one macOS shows after you trust lab-ca.crt."
