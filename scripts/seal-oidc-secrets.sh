#!/usr/bin/env bash
# Generate the OIDC client secrets for Argo CD and Grafana and seal them for the cluster.
#
# One random secret per client has to exist in THREE places that must agree: the Keycloak realm
# import (placeholder), and the application that logs in with it. This script creates each value
# once, in memory, seals it three ways, and never prints it or writes it unencrypted anywhere:
#
#   identity/keycloak-client-secrets   -> platform/identity-realm/keycloak-client-secrets.sealed.yaml
#   gitops-system/argocd-oidc-keycloak -> platform/argocd-config/argocd-oidc-keycloak.sealed.yaml
#   monitoring/grafana-oidc            -> platform/kube-prometheus-stack/extras/grafana-oidc.sealed.yaml
#   monitoring/grafana-admin           -> platform/kube-prometheus-stack/extras/grafana-admin.sealed.yaml
#                                         (Grafana's break-glass local login, not an OIDC secret)
#
# Safe to re-run, in any order of the phases:
#   - the three OIDC client secrets are created ONCE. If all three exist they are KEPT, because after
#     the realm import Keycloak is the source of truth for a client's secret (a re-run would not change
#     it there). To rotate one: regenerate it in the admin console (Clients -> <client> -> Credentials),
#     then update the consumer's sealed secret. `--force` regenerates all of them: only before import.
#   - grafana-admin is created if it is missing (Phase 2 predates it). To rotate it: delete the file,
#     re-run.
#   - every sealed file that exists is registered in its kustomization (idempotent).
#
# Needs: kubeseal, openssl, python3, and either kubectl access to the live Sealed Secrets controller
# or an existing platform/sealed-secrets/pub-cert.pem. The public certificate is NOT a secret; commit
# it, and anyone can seal offline from then on.
set -euo pipefail
cd "$(dirname "$0")/.."

source scripts/lib/seal.sh
FORCE=0; [ "${1:-}" = "--force" ] && FORCE=1

require_tools kubeseal openssl python3

OUT_REALM=platform/identity-realm/keycloak-client-secrets.sealed.yaml
OUT_ARGO=platform/argocd-config/argocd-oidc-keycloak.sealed.yaml
OUT_GRAFANA=platform/kube-prometheus-stack/extras/grafana-oidc.sealed.yaml
OUT_GRAFANA_ADMIN=platform/kube-prometheus-stack/extras/grafana-admin.sealed.yaml

# The OIDC trio must stay consistent with each other and with the imported realm: all or nothing.
n_oidc=0
for f in "$OUT_REALM" "$OUT_ARGO" "$OUT_GRAFANA"; do [ -e "$f" ] && n_oidc=$((n_oidc + 1)); done
DO_OIDC=1
if [ "$FORCE" -eq 0 ]; then
  if [ "$n_oidc" -eq 3 ]; then
    DO_OIDC=0
    echo "keeping the existing OIDC client secrets (they must match the imported realm; --force replaces them)"
  elif [ "$n_oidc" -gt 0 ]; then
    echo "only $n_oidc of the 3 OIDC sealed secrets exist; they must be created together. Pass --force to" >&2
    echo "regenerate all three (only if the realm has not been imported yet)." >&2
    exit 1
  fi
fi
DO_ADMIN=1; { [ "$FORCE" -eq 0 ] && [ -e "$OUT_GRAFANA_ADMIN" ]; } && DO_ADMIN=0

if [ "$DO_OIDC" -eq 1 ] || [ "$DO_ADMIN" -eq 1 ]; then
  ensure_cert
fi

if [ "$DO_OIDC" -eq 1 ]; then
  # 36 random bytes -> 48 URL-safe characters. Held in exported variables (not on any command line).
  export ARGOCD_SECRET GRAFANA_SECRET
  ARGOCD_SECRET=$(random_token)
  GRAFANA_SECRET=$(random_token)
  seal keycloak-client-secrets identity "$OUT_REALM" "" ARGOCD_CLIENT_SECRET=ARGOCD_SECRET GRAFANA_CLIENT_SECRET=GRAFANA_SECRET
  # Argo CD only resolves `$secret:key` references from Secrets carrying this label.
  seal argocd-oidc-keycloak gitops-system "$OUT_ARGO" "app.kubernetes.io/part-of=argocd" clientSecret=ARGOCD_SECRET
  seal grafana-oidc monitoring "$OUT_GRAFANA" "" client-secret=GRAFANA_SECRET
  unset ARGOCD_SECRET GRAFANA_SECRET
fi

if [ "$DO_ADMIN" -eq 1 ]; then
  # Grafana's break-glass local admin (the Keycloak login is the normal path). Read it from the cluster
  # when you need it: kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d
  export GRAFANA_ADMIN_USER GRAFANA_ADMIN_PASSWORD
  GRAFANA_ADMIN_USER=admin
  GRAFANA_ADMIN_PASSWORD=$(random_token)
  seal grafana-admin monitoring "$OUT_GRAFANA_ADMIN" "" admin-user=GRAFANA_ADMIN_USER admin-password=GRAFANA_ADMIN_PASSWORD
  unset GRAFANA_ADMIN_USER GRAFANA_ADMIN_PASSWORD
fi

# Register every sealed file that exists with the kustomization that should deploy it (idempotent;
# this also repairs a tree where the Phase 2 run left a file the Phase 3 kustomization doesn't list).
add_resource platform/identity-realm keycloak-client-secrets.sealed.yaml
add_resource platform/argocd-config argocd-oidc-keycloak.sealed.yaml
add_resource platform/kube-prometheus-stack/extras grafana-oidc.sealed.yaml
add_resource platform/kube-prometheus-stack/extras grafana-admin.sealed.yaml

echo
echo "done. Review with: git status && git diff, run ./scripts/validate.sh, then commit the sealed files."
echo "The plaintext existed only in this process; nothing to clean up."
