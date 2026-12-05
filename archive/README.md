# archive/

Retired or never-deployed material, kept so nothing was lost in the restructure. **Nothing here is
deployed, validated or maintained.** `scripts/validate.sh` skips it. Once you've taken what you
want, delete it; everything is also in git history.

| Path | What it was | Why it's here, and what replaced it |
|---|---|---|
| `legacy-argocd-wiring/applicationset/` | ApplicationSets/AppProject fanning out `envs/*` and `resources/*` | Targeted a non-existent `argocd` namespace and the wrong repo URL; mixed template syntaxes; would have deployed a demo nginx into `ingress-nginx`. Replaced by `bootstrap/` + `clusters/homelab/` |
| `legacy-argocd-wiring/manifest-repo/` | One app-of-apps per environment | Pointed at directories that don't exist (`envs/dev`). Replaced by `clusters/homelab/services/` |
| `legacy-argocd-wiring/app-ingress/` | nginx Ingress + `ServiceMonitor`s for Argo CD | Kustomization referenced files that don't exist; live Argo CD is exposed through Tailscale. ServiceMonitors are a starting point for the monitoring step in `docs/roadmap.md` |
| `legacy-resources/jenkins-service/` | Jenkins stub | Root container, no volume, Ingress backend `service-name`, port mismatch |
| `legacy-resources/keycloak-service/` | Keycloak stub | `start-dev`, `admin/admin` Secret in git, wrong namespace. A Keycloak *operator* is already installed |
| `legacy-resources/nginx-service/` | Demo nginx | Root container, `:latest`, Ingress backend `service-name`. Not the ingress controller |
| `legacy-resources/grafana-service/`, `prometheus-service/` | Ingress-only stubs | No Grafana/Prometheus exists to route to. See roadmap (kube-prometheus-stack) |
| `legacy-resources/tailscale-subnet-router/` | 3-5 replica subnet router Deployment | Replicas shared one auth key, hostname and state Secret; `:latest`. **Not what is deployed:** a hand-applied variant runs in `kube-system` (1 replica, route `10.10.10.100/32`), see `docs/security.md`. Its Secret (plaintext key) was removed |
| `legacy-services/` | `pre-prod` and `bugfix` environments | No namespaces or RBAC exist for them; the cluster uses dev/staging/prod |
| `kustomize-study/` | Kustomize components practice | Learning material. Contains demo credentials; never reuse |
| `homepage-recovery/` | Raw `kubectl get -o yaml` dump and the original `homepage-secret.yaml` | **Local only: git-ignored and never pushed** (the dump exposes cluster internals and this repo is public). Superseded by `apps/homepage/`. Safe to delete once you're happy with that |
