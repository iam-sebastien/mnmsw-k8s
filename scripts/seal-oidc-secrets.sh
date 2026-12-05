#!/usr/bin/env bash
# Generate the OIDC client secrets for Argo CD and Grafana and seal them for the cluster.
#
# One random secret per client has to exist in THREE places that must agree: the Keycloak realm
# import (placeholder), and the application that logs in with it. This script creates each value
# once, in memory, seals it three ways, and never prints it or writes it unencrypted anywhere:
#
#   identity/keycloak-client-secrets   -> platform/identity-realm/keycloak-client-secrets.sealed.yaml
#   gitops-system/argocd-oidc-keycloak -> platform/argocd-config/argocd-oidc-keycloak.sealed.yaml
#   monitoring/grafana-oidc            -> platform/monitoring-config/grafana-oidc.sealed.yaml
#
# Run it ONCE, before the realm is first imported. After that Keycloak is the source of truth for a
# client's secret (a re-run would not change it there), so to rotate: regenerate it in the admin
# console (Clients -> <client> -> Credentials), then update the consumer's sealed secret.
#
# Needs: kubeseal, openssl, python3, and either kubectl access to the live Sealed Secrets controller
# or an existing platform/sealed-secrets/pub-cert.pem. The public certificate is NOT a secret; commit
# it, and anyone can seal offline from then on.
set -euo pipefail
cd "$(dirname "$0")/.."

CERT=platform/sealed-secrets/pub-cert.pem
CONTROLLER=(--controller-name sealed-secrets-controller --controller-namespace security-system)
FORCE=0; [ "${1:-}" = "--force" ] && FORCE=1

for tool in kubeseal openssl python3; do command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }; done

OUT_REALM=platform/identity-realm/keycloak-client-secrets.sealed.yaml
OUT_ARGO=platform/argocd-config/argocd-oidc-keycloak.sealed.yaml
OUT_GRAFANA=platform/monitoring-config/grafana-oidc.sealed.yaml
if [ "$FORCE" -eq 0 ] && { [ -e "$OUT_REALM" ] || [ -e "$OUT_ARGO" ] || [ -e "$OUT_GRAFANA" ]; }; then
  echo "sealed secrets already exist; re-running would create NEW values that no longer match the" >&2
  echo "imported realm. Rotate in the Keycloak console instead, or pass --force if the realm has not" >&2
  echo "been imported yet." >&2
  exit 1
fi

if [ ! -s "$CERT" ]; then
  echo "fetching the controller's public certificate -> $CERT"
  kubeseal --fetch-cert "${CONTROLLER[@]}" > "$CERT"
fi
grep -q 'BEGIN CERTIFICATE' "$CERT" || { echo "$CERT is not a certificate" >&2; exit 1; }

# 36 random bytes -> 48 URL-safe characters. Held in exported variables (not on any command line).
export ARGOCD_SECRET GRAFANA_SECRET
ARGOCD_SECRET=$(openssl rand -base64 36 | tr '+/' '-_' | tr -d '=\n')
GRAFANA_SECRET=$(openssl rand -base64 36 | tr '+/' '-_' | tr -d '=\n')

# seal NAME NAMESPACE OUTFILE LABELS KEY=ENVVAR ...   (LABELS: "k=v,k2=v2" or "" for none)
# The value of each ENVVAR becomes the secret value under KEY. The file is written atomically, so a
# failed run never leaves a truncated SealedSecret behind.
seal() {
  local name=$1 ns=$2 out=$3 labels=$4; shift 4
  mkdir -p "$(dirname "$out")"
  python3 - "$name" "$ns" "$labels" "$@" <<'PY' | kubeseal --cert "$CERT" --scope strict --format yaml > "$out.tmp"
import base64, json, os, sys
name, ns, labels = sys.argv[1], sys.argv[2], sys.argv[3]
labels = dict(l.split("=", 1) for l in labels.split(",") if l)
data = {}
for kv in sys.argv[4:]:
    key, env = kv.split("=", 1)
    data[key] = base64.b64encode(os.environ[env].encode()).decode()
print(json.dumps({"apiVersion": "v1", "kind": "Secret",
                  "metadata": {"name": name, "namespace": ns, "labels": labels},
                  "type": "Opaque", "data": data}))
PY
  [ -s "$out.tmp" ] || { rm -f "$out.tmp"; echo "sealing $ns/$name failed" >&2; exit 1; }
  mv "$out.tmp" "$out"
  echo "sealed  $ns/$name -> $out"
}

seal keycloak-client-secrets identity "$OUT_REALM" "" ARGOCD_CLIENT_SECRET=ARGOCD_SECRET GRAFANA_CLIENT_SECRET=GRAFANA_SECRET
# Argo CD only resolves `$secret:key` references from Secrets carrying this label.
seal argocd-oidc-keycloak gitops-system "$OUT_ARGO" "app.kubernetes.io/part-of=argocd" clientSecret=ARGOCD_SECRET
seal grafana-oidc monitoring "$OUT_GRAFANA" "" client-secret=GRAFANA_SECRET
unset ARGOCD_SECRET GRAFANA_SECRET

# Register the new files with the kustomizations that should deploy them (idempotent).
add_resource() {  # add_resource DIR FILE
  # match the whole list entry: the file's comments also mention these names
  grep -qx "  - $2" "$1/kustomization.yaml" || printf '  - %s\n' "$2" >> "$1/kustomization.yaml"
}
add_resource platform/identity-realm keycloak-client-secrets.sealed.yaml
add_resource platform/argocd-config argocd-oidc-keycloak.sealed.yaml
# platform/monitoring-config does not exist yet: the observability phase creates it and lists the file.

echo
echo "done. Review with: git status && git diff, run ./scripts/validate.sh, then commit the sealed files."
echo "The plaintext existed only in this process; nothing to clean up."
