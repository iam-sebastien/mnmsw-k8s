#!/usr/bin/env bash
# Render every Helm chart that an Argo CD Application under clusters/homelab/platform references,
# using the pinned chart version and this repo's values file, then schema-validate the result
# against the Kubernetes API and the published CRD schemas (kubeconform).
#
# Why: `helm template` silently ignores values keys a chart doesn't know, and chart schemas change
# between versions (Traefik 43 moved `service.type`). This turns "the PR looks right" into
# "the exact manifests Argo CD will apply are valid", before anything reaches the cluster.
#
# Needs: helm, kubeconform, network access to the chart repositories. Usage: scripts/render-charts.sh
set -uo pipefail
cd "$(dirname "$0")/.."

K8S_VERSION="${K8S_VERSION:-1.34.0}"   # the cluster's minor version
# Some charts (Traefik) only render a ServiceMonitor when the cluster ADVERTISES monitoring.coreos.com/v1,
# and Argo CD passes the live API list when it renders. `helm template` has no cluster, so declare what
# the prometheus-operator-crds Application (sync-wave 1) guarantees before those charts are rendered.
CRD_SCHEMAS='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

for tool in helm kubeconform; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool"; exit 2; }
done

fail=0; count=0
for app in clusters/homelab/platform/*.yaml clusters/homelab/apps/*.yaml; do
  [ -f "$app" ] || continue
  grep -q '^      chart:' "$app" || continue          # only Applications with a Helm chart source

  # Applications are formatted consistently (see longhorn.yaml); this reads the first chart source.
  read -r name repo chart version values ns < <(awk '
    /^metadata:/            { inmeta = 1; next }
    inmeta && /^  name:/    { name = $2; inmeta = 0 }
    /^    - repoURL:/       { cur = $3 }
    /^      chart:/         { if (c == "") { c = $2; repo = cur; want = 1 } }
    /^      targetRevision:/{ if (want && v == "") { v = $2; want = 0 } }
    /\$values\//            { if (vals == "") { sub(/.*\$values\//, ""); vals = $0 } }
    /^  destination:/       { indest = 1 }
    indest && /^    namespace:/ { ns = $2 }
    END { print name, repo, c, v, vals, ns }' "$app")

  count=$((count + 1))
  printf '%-18s %-14s %-10s ' "$name" "$chart" "$version"
  if [ ! -f "$values" ]; then echo "FAIL  values file missing: $values"; fail=1; continue; fi

  # stdout is the manifest stream and must stay pure YAML: Helm prints warnings (e.g. chart
  # symlink notices) on stderr, and mixing them in makes kubeconform choke on a "document".
  errf=$(mktemp)
  out=$(helm template "$name" "$chart" --repo "$repo" --version "$version" -n "$ns" -f "$values" \
          --api-versions monitoring.coreos.com/v1 2>"$errf") \
    || { echo "FAIL  helm template"; head -5 "$errf" | sed 's/^/    /'; rm -f "$errf"; fail=1; continue; }
  rm -f "$errf"
  res=$(printf '%s\n' "$out" | kubeconform -strict -summary -ignore-missing-schemas \
          -kubernetes-version "$K8S_VERSION" -schema-location default -schema-location "$CRD_SCHEMAS" - 2>&1)
  if printf '%s' "$res" | grep -q 'Invalid: 0, Errors: 0'; then
    echo "ok    $(printf '%s' "$res" | tail -1 | sed -E 's/.*found parsing stdin - //')"
  else
    echo "FAIL  schema"; printf '%s\n' "$res" | head -8 | sed 's/^/    /'; fail=1
  fi
done

[ "$count" -gt 0 ] || { echo "no Helm-based Applications found: refusing to pass vacuously"; exit 1; }
[ "$fail" -eq 0 ] && echo "ALL CHARTS RENDER AND VALIDATE ($count)" || { echo "CHART VALIDATION FAILED"; exit 1; }
