# What to deploy next

Ordered for someone getting back into DevOps: each phase makes the next one safer, and each
item teaches one thing that transfers to production work. Findings are from read-only
inspection of the live cluster on 2026-12-05.

## Progress (2026-12-05)

The full plan is five phases, each on its own branch and PR (you merge, Argo CD syncs):
1. **Foundations** (Sealed Secrets, cert-manager + private CA, Traefik, MetalLB pool, lab DNS,
   metrics-server): written and validated, awaiting merge. See
   [phase-1-foundations.md](phase-1-foundations.md).
2. **Identity**: CloudNativePG (3-instance Postgres), Keycloak with the realm as code, SSO for Argo CD
   and Grafana: written and validated, awaiting Phase 1. See [phase-2-identity.md](phase-2-identity.md)
   (Grafana's side lands with phase 3).
3. **Observability**: kube-prometheus-stack (Grafana signs in through Keycloak), Loki + Alloy, Tempo,
   an in-cluster S3 store (SeaweedFS), and metrics switched on in the earlier phases: written and
   validated, awaiting Phase 2. See [phase-3-observability.md](phase-3-observability.md).
4. **Resilience**: Longhorn / Postgres / etcd backups, Velero, one restore drill.
5. **Hardening and delivery**: Kyverno, quotas, Argo CD notifications, CI/CD, an enforcing CNI.

The sections below are the original suggestions and the reasoning; the Phase numbers there are
the older grouping, not these.

## Where the cluster stands

**Running:** Argo CD v3.2.2 (`gitops-system`), Longhorn v1.10.1, ingress-nginx v1.14.0 (retired
upstream in March 2026; **Traefik replaces it**, see Phase 1 item 4), MetalLB
v0.14.5, Tailscale operator + kube-apiserver ProxyGroup, Keycloak *operator*, homepage,
`studyapps` (BookStack, Trilium, OnlyOffice, Redis, RabbitMQ), `databases` (Postgres, MariaDB).

**Not there yet (namespaces exist but are empty):** `monitoring`, `logging`, `tracing`,
`backup-system`, `cert-manager`.

**Worth knowing:**
- All real traffic uses the **Tailscale** IngressClass. `ingress-nginx` has no external IP
  because MetalLB has no address pool, so the `*.local.m-mobility.com` hostnames in the old stubs
  have never worked.
- Only Argo CD manages anything (just Longhorn). Everything else was applied by hand, including
  the subnet router. That one is now an operator `Connector` (`lan-subnet-router`, advertises
  `10.10.10.100/32`, no auth key); the old hand-made Deployment and its plain-text key were
  retired on 2026-12-05 ([security.md](security.md)).
- No metrics-server (`kubectl top` and HPAs don't work), no backups, no alerting.

Every Helm-based item below follows the pattern already in
[`clusters/homelab/platform/longhorn.yaml`](../clusters/homelab/platform/longhorn.yaml):
chart from the vendor + values file in this repo (`platform/<name>/values.yaml`). The steps are
always: add values file -> add Application under `clusters/homelab/platform/` -> list it in
that `kustomization.yaml` -> PR -> merge -> review diff -> sync.

---

## Phase 0: this week, a few hours

| | Task | Done when |
|---|---|---|
| 1 | ~~Rotate the live subnet-router auth key (plain text in a Deployment spec)~~ **Done 2026-12-05**: replaced by an operator `Connector`, no key to rotate ([security.md](security.md)) | old key revoked, old Deployment gone |
| 2 | Bootstrap GitOps ([bootstrap.md](bootstrap.md)) | `root` + 7 apps visible, RBAC/Tailscale diffs empty, homepage cut over |
| 3 | Protect `main`, require the `validate` check | a PR with a broken kustomization can't merge |

## Phase 1: foundations (everything later depends on these)

### 1. Secrets management, then everything else can be GitOps
Install **Sealed Secrets**; it's the lowest-friction option for one cluster. Seal the first
real secret (Tailscale operator OAuth, or homepage tokens), commit the `SealedSecret`, and back
up the controller key off-cluster. *Teaches:* the "no plaintext in git" discipline every real
team has.

### 2. Backups, before you trust the cluster with more data
Longhorn's default StorageClass uses `reclaimPolicy: Delete`, and your databases and notes live
on it. There is **no MinIO in the cluster** (checked 2026-12-05; an earlier draft of this page
said otherwise, which was wrong), so first choose an **off-cluster S3 target**: backups that live
in the failure domain they protect are not backups. Then:
- Set Longhorn's **backup target** to that S3 bucket and add a recurring backup job
  (`platform/longhorn/values.yaml` has the commented stub).
- Take **etcd snapshots** on the control planes on a schedule and copy them off the node.
- Optionally **Velero** (namespace `backup-system` is waiting) for object-level restore.
- **Do one restore** into a scratch namespace. A backup you haven't restored is a hope.

*Teaches:* RPO/RTO, and the fact that backups are only as real as their last restore test.

### 3. Observability: metrics, then logs, then traces
All three namespaces already exist and are empty.
1. **metrics-server** (small, unlocks `kubectl top`, HPAs and homepage's node widgets). On
   kubeadm clusters it often needs `--kubelet-insecure-tls`.
2. **kube-prometheus-stack** into `monitoring`: Prometheus, Alertmanager, Grafana, node and
   kube-state exporters. Chart repo `https://prometheus-community.github.io/helm-charts`. Use
   `ServerSideApply=true` in `syncOptions` (its CRDs are too large for client-side apply), put
   Prometheus/Grafana on Longhorn PVCs, expose Grafana with an `ingressClassName: tailscale`
   Ingress like homepage's. Send alerts somewhere you'll see them (ntfy, Discord, email).
3. **Loki + Grafana Alloy** into `logging`. Prefer this to the Elasticsearch/Kibana tiles in
   your homepage layout: ELK is heavy for four workers, and Promtail (Loki's old agent) is
   end-of-life, so use Alloy.
4. **Tempo** (or Jaeger) into `tracing` once an app emits traces.

Then enable the Argo CD `ServiceMonitor`s (examples are in
`archive/legacy-argocd-wiring/app-ingress/argocd-service/overlays/`; they need fixing, e.g. the
`release` label must match your Prometheus release, and some selectors don't match real Services).

*Teaches:* the metrics/logs/traces split, SLO-style alerting, PromQL.

### 4. Decide ONE ingress strategy
**Decided:** Traefik + MetalLB + cert-manager with a private CA and the `lab.internal` zone
([phase-1-foundations.md](phase-1-foundations.md)); Tailscale Ingresses remain for the things you
reach only yourself. ingress-nginx and its Tailscale proxy get retired once the first service
runs through Traefik. The original comparison, for the record:

You had two half-built paths.

- **Tailscale ingress (what actually works):** private, automatic HTTPS, zero ports opened.
  **Recommended as the default** for everything you reach yourself.
- **ingress-nginx + MetalLB + cert-manager + a LAN domain:** needed only if you want LAN access
  without Tailscale clients. If you go this way: sync `metallb-config`; adopt ingress-nginx into
  git (read its current values with `helm -n ingress-nginx get values ingress-nginx`); install
  cert-manager with a DNS-01 ClusterIssuer for your domain; add local DNS records.

Choose, then delete the other path's leftovers so there's one way to expose a service.

## Phase 2: platform capabilities

### 5. Identity: you already installed the hard part
`my-keycloak-operator` (v26.6.4) is running but there is no `Keycloak` resource. Create one
(backed by the existing `databases/postgres` or a CloudNativePG cluster, never `start-dev`),
then put **SSO in front of Argo CD and Grafana**. This replaces the old
`archive/legacy-resources/keycloak-service` stub (dev mode, `admin/admin` in git, wrong
namespace). *Teaches:* OIDC, realms/clients, operator-managed apps.

### 6. Finish the CI/CD loop (the thing this repo was built for)
`services/` already holds the delivery half: Helm charts, per-env Applications, promotion
script. To switch it on you need:
- **Your own images in your own registry** (GHCR, via GitHub Actions in `mnmsw-api-spec`). The
  Applications currently reference `sebastine/project-tsukinome-*` on Docker Hub.
- **Automated tag bumps.** The Argo CD Image Updater annotations in `services/envs/*` are the
  older annotation style; check the current Image Updater docs, as newer releases moved to
  CRD-based config. Renovate or a GitHub Action that opens tag-bump PRs also fits the existing
  `scripts/gitops.py` promotion flow well.
- **Fix the charts first** (not touched in this pass; Helm isn't installed here so I couldn't
  render them): the default `ingress` host `users.local` collides across environments,
  `pullPolicy: Always`, empty `securityContext`, and a 500m CPU request on a 128Mi workload.
- Then add the namespace-scoped self-hosted runners (**Actions Runner Controller**) if you want
  builds inside the cluster.
- **Jenkins** (the old stub ran as root, had no volume, and pointed its Ingress at a Service
  that didn't exist): only deploy it if you want to learn Jenkins. Use the official Helm chart
  with JCasC, a Longhorn PVC and a non-root user. GitHub Actions covers the same ground with far
  less to operate.

Enable `clusters/homelab/services` one environment at a time, dev first.

### 7. Policy as code and real network isolation
- **Kyverno** (or built-in ValidatingAdmissionPolicy), starting in *audit* mode: block `:latest`,
  require resource limits and non-root, require labels. Pod Security labels on `app-*` are
  already in this repo.
- **NetworkPolicy needs an enforcing CNI.** Vanilla Flannel ignores them. Options: Canal
  (Flannel + Calico policy) or move to Cilium. Rehearse on a throwaway cluster (kind, or a
  Proxmox VM) first; swapping the CNI on a 375-day-old cluster is not a casual change.
- Add `ResourceQuota` and `LimitRange` for `app-*` (the `workloads` project already forbids apps
  from creating them).

### 8. Make Argo CD itself first-class
Turn off the local `admin` user once SSO works, set `argocd-rbac-cm`, add Argo CD
**notifications** (sync failures to Discord/ntfy), and put its Ingress and config in git. Manage
Argo CD *with* Argo CD last: it's the delicate one.

## Phase 3: tidy and harden

- **Adopt what's running but not in git:** `studyapps`, `databases`, `ingress-nginx`, the MetalLB
  install. Export with `kubectl get -o yaml`, strip `status`/`managedFields`/
  `last-applied-configuration`, and **never copy Secret values into the repo**. A good next
  exercise, and it makes the cluster rebuildable from git.
- **Replace unmaintained images:** `bitnamilegacy/rabbitmq`, `bitnami/redis:latest`; pin
  `tailscale/k8s-proxy`. Consider **CloudNativePG** for Postgres, which also gets you backups
  and failover for free.
- **Finish the node upgrade** (v1.34.2 to v1.34.13 across nodes) and investigate the
  `documentserver` pod stuck in `ContainerStatusUnknown`.
- **Renovate** to open PRs for image digests and chart versions (the homepage digest pin and
  `longhorn` `targetRevision` are the first candidates).
- **Resilience for what matters:** two replicas + PodDisruptionBudget for ingress-nginx;
  topology spread across workers for anything stateful you care about.
- **Rebuild drill:** with backups + this repo, rebuild the platform on a scratch cluster from
  nothing. This is the single best proof the repo is "production-shaped".

## Suggested order, if you only do five things

1. Bootstrap GitOps (the subnet-router key is already retired).
2. Sealed Secrets.
3. Longhorn backups to an S3 store (and one restore). You chose an in-cluster store; that protects
   against deleted volumes and bad upgrades but **not** against losing the cluster, so it isn't
   disaster recovery until a copy leaves the cluster.
4. kube-prometheus-stack + metrics-server.
5. Keycloak SSO for Argo CD and Grafana.
