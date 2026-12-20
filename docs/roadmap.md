# What to deploy next

Ordered for someone getting back into DevOps: each phase makes the next one safer, and each
item teaches one thing that transfers to production work. Findings are from read-only
inspection of the live cluster on 2026-12-05.

## Progress (2026-12-05)

The full plan is five phases, each on its own branch and PR (you merge, Argo CD syncs):
1. **Foundations** (Sealed Secrets, cert-manager + private CA, Traefik, MetalLB pool, lab DNS,
   metrics-server): **live**. See [phase-1-foundations.md](phase-1-foundations.md). Open item: the
   trust-manager pod is crash-looping and has not been investigated yet.
2. **Identity**: CloudNativePG (single-instance Postgres since 2026-12-09), Keycloak with the realm as code, SSO for Argo CD
   and Grafana: **live for Argo CD** (SSO and the local `admin` fallback both verified). Grafana's
   side is in git with the observability change (item 3) and goes live when Grafana is synced. See [phase-2-identity.md](phase-2-identity.md).
3. **Observability**: **kube-prometheus-stack (Prometheus, Alertmanager, Grafana) and Loki were
   removed on 2026-12-09**, along with Jaeger. SeaweedFS, Tempo and Alloy were removed too, so none of the parked stack is left in git (see
   [Parked: Phase 3 observability](#parked-phase-3-observability)).
   See [phase-3-observability.md](phase-3-observability.md).
   **A lean replacement is LIVE since 2026-12-11** (in git the same day, then manual sync, stage by stage under the
   `/readyz` stop line, 11:16 to 11:29 UTC): the Prometheus Operator, ONE Prometheus (3 days, one minute scrape, a 6 Gi volume),
   ONE Alertmanager that posts to Slack (critical alerts to their own channel and ping the owning team, everything else to a quieter one), kube-state-metrics and node-exporter; no Grafana, logs or traces
   **at that point**.
   **Next, IN GIT BUT NOT SYNCED (the "SRE Observability, 24x7 On-Call & Postmortems" change):** Grafana (Keycloak sign-in,
   three dashboards as code, API-availability objective with burn-rate alerts), ONE Loki (a 10 Gi volume, 7 days) and Alloy
   (log files, not the API server; staged by a node label), then ONE Tempo for traces (local 5 Gi volume, 72 hours;
   nothing sends spans yet). All four are manual-sync; rolling out is staged under the
   stop line, see [phase-3-observability.md](phase-3-observability.md). On 2026-12-11 Loki and the two sealed Grafana
   secrets were synced; the rest was not. This note says "in git, not
   synced" until the syncs have happened; update it then.
   `clusters/homelab/platform/kube-prometheus-stack.yaml`, `platform/kube-prometheus-stack/`. etcd, the scheduler
   and the controller-manager are not scraped (kubeadm binds them to localhost; scraping them means restarting
   the components that stall), so control-plane trouble is seen through the API server's etcd latency, restarts
   of the control-plane containers and node-exporter's disk pressure. About a dozen alerts of our own plus a
   short list of the built-in ones. What the chart's rules and our PromQL were **not** checked with: `promtool`
   (not installed here); Prometheus loaded all 111 alerts and 3 recording rules without an error.
   **First sync, 2026-12-11:** operator, then kube-state-metrics, then node-exporter, then the Slack SealedSecret
   and Alertmanager, then Prometheus (its 6 Gi volume bound and attached without a stall), then the monitors in two
   batches, then the rules; each stage was a sync filtered to its own objects, with `/readyz` sampled every 2 s and
   a calm period between stages. `/readyz` never failed twice in a row; it failed once (`InternalError`, 11:26:20)
   with no cause found, and the next 24 samples were clean. **A sizing mistake of mine stopped it once:** the
   `monitoring` quota allowed 4 CPU of limits, but no container states a CPU limit, so the LimitRange's 500m
   default is charged to each, and the stack needs 6.5 (7.5 in a Prometheus roll-out); the 7th node-exporter pod
   was refused until the quota went to 10 (merged, applied by `platform-namespaces` on its own; the DaemonSet
   controller then needed about 10 minutes to retry, because it backs off after repeated failures). The sizing
   comment in `platform/namespaces/monitoring-guardrails.yaml` now has the arithmetic.
   **State afterwards:** 59 of 59 targets up (the API servers, 14 kubelet endpoints, 7 node-exporters, the
   operator, Prometheus, Alertmanager, kube-state-metrics and the components that ship their own monitors:
   cert-manager, CloudNativePG, Keycloak, Sealed Secrets, Traefik, Argo CD, Longhorn, MetalLB, lab-dns).
   Prometheus used 33m CPU and 371 MiB a few minutes after it started: a first reading, not a measure over days.
   The disk pressure the stop line asks for is now readable (`node_pressure_io_waiting_seconds_total` from
   node-exporter): the control planes sit at 12 to 14% (two-minute average, peak 14.1%, flat through the sync) and
   the workers at 1 to 2%. At a 60 s scrape the shortest usable window is two minutes, so the
   "above 30% for 40 s" line cannot be resolved from it, only a sustained breach. Etcd request time (p99) is
   about 1 s on all three API servers, so `ControlPlaneEtcdRequestsSlow` is the first alert that is true or close
   to it: a real finding about the shared disk, not noise. **Gap that was open, now closed (2026-12-11):** `Watchdog`
   used to go to `null`, so if Alertmanager or Prometheus died nothing said so. It now goes to a `heartbeat`
   receiver that pings a dead-man's-switch check outside the cluster (healthchecks.io, period 5 minutes, grace 5
   minutes), which alerts a person when the pings stop. Pings land about every 3 minutes, not the 2 the config
   asks for: Alertmanager tests `repeat_interval: 2m` on 1-minute ticks and stamps the last send just after it
   happened, so the 2-minute mark is missed by a hair and the ping waits one more tick. That is fine for a
   5-minute period, but it is why the period must not go below about 4 minutes. Made live with two filtered syncs
   (the SealedSecret key `heartbeat-url`, then the config), no pod restarted; first ping 12:17:02 UTC, second
   about 12:19:55, no failures on any reason. The URL is sealed (`scripts/seal-heartbeat.sh`) and was pasted into
   a chat once, so rotate it (reset at the service, `--rotate`) if that matters. **Not yet proven:** that the
   check really alerts when the pings stop (the drill: scale Alertmanager to 0 for about 10 minutes and see the
   message arrive; it needs a go-ahead of its own) and that the alert reaches you somewhere other than the Slack
   the in-cluster alerts use.
   **One cosmetic leftover, fixed in this change:** Argo CD showed the node-exporter ServiceMonitor as OutOfSync
   because the CRD fills in `action: replace` on a relabeling and Argo compares the list as a whole; the values now
   state it.
   **The two UIs have no address yet:** Prometheus and Alertmanager are reachable only by port-forward. Tailscale
   Ingresses for them (`platform/kube-prometheus-stack/extras/tailscale-ui.yaml`) and a "Monitoring" group of
   homepage tiles are in git and NOT synced; they stay off `lab.internal` because neither UI has a login and
   Alertmanager's lets anyone silence alerts. The tile links carry the tailnet name, as the Longhorn link already does.
   **Slack, three retained channels, one webhook each:** alerts-critical and alerts
   (Alertmanager; every alert carries a `team` label, which picks who is pinged: `@here` until a Slack user group
   or person is put in `slack.mention.devops`) and deploys (Argo CD: deployed and Healthy within the hour,
   sync failed, health Degraded; `platform/argocd-config/notifications/`). `scripts/seal-slack-webhooks.sh` seals the
   three URLs into three SealedSecrets, and one channel for everything works too. The former Jenkins `ci` webhook
   and Secret are removed from desired state in this working-tree migration, which has not been synced; check
   Jenkins consumers before manually deleting any live Secret.
   **Tested offline, before syncing:** every Argo CD template and trigger against the live applications with
   `argocd admin notifications` into a local stub (the JSON stays valid when a message has quotes, newlines or
   `<!channel>`); the Jenkins script against a stub (five cases, the build result is never affected, the URL never
   appears in its output); the sealing script with fake URLs, including through a terminal.
   **Synced on 2026-12-11, one object at a time, `/readyz` ok at each step:** the then-current `ci/slack-ci`
   (10:23 UTC, 5 s, the
   Jenkins controller untouched, 0 restarts), then `argocd-notifications-secret` and `argocd-notifications-cm`
   (10:30 and 10:31 UTC). The Sealed Secrets controller (0.41.2) took over Argo CD's existing, empty
   `argocd-notifications-secret` after a `managed` and `patch` annotation on it: the new key was added and the
   labels and annotations stayed (this had not been tried before). When the configuration loaded, the notifications
   controller sent 5 "deployed" messages (`identity-realm`, `platform-namespaces`, `root`, and `jenkins` and
   `argocd-config`, whose own syncs had just finished; before those two syncs the one-hour guard predicted 3), with
   no error or retry in its log. That the messages arrived in the channel is not confirmed from the cluster side.
   **Finding: the notifications controller writes the complete webhook URL into its own pod log on every send** (a
   debug line of its HTTP client; `--loglevel` does not hide it; 5 lines the first time). Nothing ships logs today,
   so the URL is readable by whoever can read pod logs in `gitops-system`. If logs are ever collected or shared,
   rotate that webhook first (`scripts/seal-slack-webhooks.sh --rotate` re-seals all three files). Historically,
   the Jenkins notifier read its URL from a file rather than printing it; that notifier has been removed from this repo.
   **A choice that departs from the earlier advice** ([phase-5-hardening.md](phase-5-hardening.md), item 4: "do
   not subscribe to `on-sync-succeeded`"): `on-deployed` announces every sync that ends Healthy, because deploy
   notifications were asked for. Every automated application announces on each of its syncs, so a mass sync (an
   Argo CD upgrade, a repository-wide change) is a burst of messages; the one-hour guard only stops the burst when
   the configuration is first loaded. To quiet it, remove `on-deployed` from `notifications/subscriptions`.
   **Historical:** the former K8s-repository `Jenkinsfile` `post` block was never run before that pipeline was
   removed from this repo. **Alertmanager, tested at 11:34 UTC with one clearly labelled test alert of each severity** sent to
   its API: the warning one routed to `slack-warning` and the critical one to `slack-critical`; Alertmanager's own
   counters say 2 sent, 0 failed (Slack's webhook answers 200 only for what it can post), the critical one 11 s
   after it was sent and the warning one about 20 s, as the routes' `group_wait` says. How the messages look in the
   channels (the template, the `@here`) can only be confirmed by a person looking at Slack. A build that fails
   before its checkout finishes posts nothing. Alert messages carry their first steps;
   there is no runbook page.
   **Observed the same morning, cause found later:** between 10:25 and 10:46 UTC the API server answered
   intermittently slowly through `kubectl` (TLS handshake timeouts, `/readyz` replies of 2 to 22 s, no
   control-plane container restarted, no build pod, no Longhorn rebuild). It was the client's network path, not the
   cluster: the Tailscale route to `k8s-cp1` flips between a relay and a direct connection and stalls at the TCP
   connect, while `k8s-cp2` and `k8s-cp3` answered in under 0.2 s at the same instants. `kubectl --server=https://k8s-cp2.<tailnet>.ts.net:6443
   --tls-server-name=kubernetes` is a clean path (the certificate is still verified; its names are the node name and
   `kubernetes`). One more finding: `kubectl logs` through `cp2` is refused (the API server's kubelet client gets
   `Forbidden` on `nodes/proxy`), while `cp1` and `cp3` serve logs; not investigated.
4. **Resilience**: Longhorn / Postgres / etcd backups, Velero, one restore drill. Design in
   [phase-4-resilience.md](phase-4-resilience.md); the first pieces run. The backup store is back in git (2026-12-10) as a lean single-node SeaweedFS, manual sync, synced on 2026-12-10. A nightly Longhorn backup (04:30 UTC) of the Jenkins, Keycloak database and Nexus volumes goes into it. The first run, on 2026-12-10, completed for all three (660, 938 and 536 MiB used, in 46, 33 and 18 s, one at a time) but stalled the control plane for about 45 s: etcd's leader fell behind on the shared disk, `/readyz` failed once, and the controller-manager on one node and the scheduler on another exited and were restarted (most likely after failing to renew their leader leases). Everything recovered by itself. The job repeats every night; later runs are incremental and not yet measured. One restore drill (2026-12-11) brought the Nexus backup back into a scratch volume in 59 s and its files matched the live volume; Nexus was not started on it, and the other two volumes were not restored. Velero runs with both schedules paused; its first backup and restore (2026-12-20) copied `app-dev`'s objects, without Secrets or volumes, into a scratch namespace where no pod started: 18 of 18 items backed up, 11 of 11 restored, the copies matched the live objects, and it found two things to know before a real restore (a SealedSecret cannot be decrypted in another namespace; the namespace came back without its Pod Security labels, so namespaces come from git first). It is in-cluster, so it is a copy, not disaster recovery, until a copy leaves the cluster. Details: [phase-4-resilience.md](phase-4-resilience.md#7-longhorn-volume-data) and [the Velero drill](phase-4-resilience.md#velero-drill-objects-only-2026-12-20).
5. **Hardening and delivery**: Kyverno (or native policy), quotas, Argo CD notifications (live since 2026-12-11,
   see item 3), CI/CD, an enforcing
   CNI. Design in [phase-5-hardening.md](phase-5-hardening.md). The native admission policies are already
   in, in Warn/Audit mode: [policy.md](policy.md). Note that Kubernetes 1.34 reached end of life on
   2026-10-27, so the upgrade comes first (a patch hop to 1.34.13, then 1.35, then 1.36):
   [k8s-upgrade.md](k8s-upgrade.md).

For explaining all of this out loud, see the [interview guide](interview-guide.md).

The sections below are the original suggestions and the reasoning; the Phase numbers there are
the older grouping, not these.

## Parked: Phase 3 observability

> **Update 2026-12-09:** `kube-prometheus-stack` (Prometheus, Alertmanager, Grafana), `loki` and `jaeger`
> were removed from git and from the cluster, on purpose. What follows is the history of why the stack was
> parked; it no longer describes the live state. `alloy` (the log shipper, which had nowhere to send to), then `tempo` and `seaweedfs`, were removed later the same day, so no parked Application is left in git. Left in place on purpose: `prometheus-operator-crds`
> (other charts still render ServiceMonitors), the `grafana` Keycloak client and its sealed secrets.

**State:** merged and deployed on 2026-12-05, then scaled to zero and held. The five Applications
(`seaweedfs`, `loki`, `tempo`, `kube-prometheus-stack`, `alloy`) carry
`argocd.argoproj.io/skip-reconcile: "true"` in git, so Argo CD skips them and nothing scales them
back up by accident. Their StatefulSets (SeaweedFS master, volume and filer, Loki, Tempo,
Prometheus) and the Prometheus operator are at 0 replicas by hand. Their SealedSecrets are not
applied (they live inside the held Applications), so Grafana and the S3 gateway sit waiting for
secrets. While parked there is no metrics, log or trace storage and no Grafana SSO.

**Why:** the control-plane VMs and the workers share one HDD. etcd on that disk measured a mean WAL
fsync of about 44 ms (healthy is a few ms) and IO pressure around 40%. Deploying Phases 1 to 3 at
once made the control plane flap (apiservers restarting, scheduler and controller-manager in crash
loops). Scaling Phase 3 down and tuning etcd stabilised it. A later staged restore failed at its
very first step: scaling only the three SeaweedFS master pods from 0 to 3 took control-plane IO
pressure from 15% to 51% in about 70 seconds and failed an apiserver `/readyz` etcd check once. The
gate rolled it back and the cluster recovered in about a minute. The likely cause is the cold start
(image pulls and Longhorn attaching volumes) on the shared disk. The real fix is hardware: move
the control-plane VM disks to SSD or NVMe, separate from the worker and Longhorn disks.

**etcd tuning that is in place** (heartbeat 500 ms, election timeout 5000 ms instead of the
defaults 100 and 1000): added to `/etc/kubernetes/manifests/etcd.yaml` on all three control planes
and recorded in `kube-system/kubeadm-config` under `etcd.local.extraArgs`, so `kubeadm upgrade`
keeps it. Re-check both after any upgrade. It trades slower failure detection for stability on slow
disks; it does not make the disk faster.

**Un-park only when one of these is true:**
1. The control-plane disks are on SSD or NVMe. Check with the read-only fsync test: mean WAL fsync
   under about 10 ms and control-plane IO pressure `avg10` steadily under about 15% at idle.
2. Or the footprint is cut for this hardware (single-replica SeaweedFS, Loki and Tempo, fewer
   Longhorn replicas) and a gated trial survives.

**How to bring it up (never all at once):**
1. Take the stop line before touching anything: abort and scale the step back to 0 if control-plane
   `avg10` stays above 30% for about 40 seconds, or `/readyz` fails twice.
2. Apply each stage's SealedSecret by hand (the ciphertext in git), then scale only that stage, and
   wait until the control plane has been calm again for a few samples before the next:
   SeaweedFS master, volume, filer, then the S3 secret (the gateway pods are already waiting);
   Loki and Tempo; the Prometheus operator (it recreates Prometheus); Alloy last.
3. Once everything is Ready, remove `skip-reconcile` from the five Applications in git (a PR) so
   Argo CD takes over, and watch the first sync. A no-op sync is the expected result.

**Lesson:** a deploy order that is correct on paper still needs a measured gate. The safety limit
here is the disk, not the YAML, and the way to find it is to watch the control plane, not to trust
the plan.

## Where the cluster stands

**Running:** Argo CD v3.2.2 (`gitops-system`), Longhorn v1.10.1, ingress-nginx v1.14.0 (retired
upstream in March 2026; **Traefik replaces it**, see Phase 1 item 4), MetalLB
v0.14.5, Tailscale operator + kube-apiserver ProxyGroup, Keycloak *operator*, homepage.
(`studyapps`, with Trilium, OnlyOffice, Redis and RabbitMQ, and `databases` (Postgres) were removed on 2026-12-09.)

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
| 3 | ~~Protect `main`, require the `validate` check~~ **Done 2026-12-12**: a pull request is required (administrators included, no approvals needed, no force pushes or deletions) and the `manifests` and `secrets` checks must pass; `charts` is not required because it needs network access to the chart repositories | a PR with a broken kustomization can't merge |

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
- Longhorn's **backup target** and a nightly backup job are **declared** (2026-12-10, `platform/longhorn/extras`),
  pointing at the in-cluster SeaweedFS, for the Jenkins, Keycloak and Nexus volumes (and SonarQube's database, from the 2026-12-11 run). The first run
  and one restore (Nexus, files only) have happened ([phase-4-resilience.md](phase-4-resilience.md#7-longhorn-volume-data)).
  Still to do: restore the other volumes, and a copy that leaves the cluster.
- The **Jenkins and Nexus volumes** are on the default Longhorn class, whose reclaim policy is `Delete`
  (Keycloak's database is on `longhorn-db`, `Retain`). On 2026-12-10 both persistent volumes were patched
  to `Retain` **live**, so deleting a claim by mistake no longer deletes the data. That is not in git: a
  recreated volume is `Delete` again (a claim's storage class cannot be changed in place), so re-apply it
  after any rebuild: `kubectl patch pv <pv> -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'`.
- Take **etcd snapshots** on the control planes on a schedule and copy them off the node.
- **Velero** (namespace `backup-system`; in git and running, no node agent, volume data through Longhorn backups, both schedules still paused) for object-level restore. Decision and limits: [phase-4-resilience.md](phase-4-resilience.md).
- **Do one restore** into a scratch namespace. A backup you haven't restored is a hope. Done for objects on 2026-12-20: Velero restored `app-dev` into `restore-drill` with no pod started ([the drill](phase-4-resilience.md#velero-drill-objects-only-2026-12-20)). Not yet done for volume data through Velero.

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
3. **Loki + Grafana Alloy** into `logging`. Prefer this to ELK: Elasticsearch and Kibana are heavy
   for four workers, and Promtail (Loki's old agent) is end-of-life, so use Alloy. The ECK operator,
   Elasticsearch and Kibana were in git for a while (one node, manual-sync, never synced, nothing
   shipped logs into them) and were removed on 2026-12-10 with their Homepage tiles, so ELK would be a
   fresh install under the stop line.
4. **Tracing**: Tempo is back in git (2026-12-11, `platform/tempo`, one pod on a local volume, not on an object store; Jaeger is
   not coming back), manual-sync like the rest. Still to do: a first span source, Traefik being the candidate (it
   restarts the ingress, so its own PR), see [phase-3-observability.md](phase-3-observability.md), "Traces".

Then enable the Argo CD `ServiceMonitor`s (examples are in
`archive/legacy-argocd-wiring/` before it was removed on 2026-12-12, so in git history; they need fixing, e.g. the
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
(backed by a CloudNativePG cluster, never `start-dev`; the old `databases/postgres` was removed on 2026-12-09),
then put **SSO in front of Argo CD and Grafana**. This replaces the old
Keycloak stub that sat under `archive/` (dev mode, `admin/admin` in git, wrong
namespace). *Teaches:* OIDC, realms/clients, operator-managed apps.

### 6. Finish the CI/CD loop (the thing this repo was built for)
`services/` already holds the delivery half: Helm charts, per-env Applications, promotion
script. To switch it on you need:
- **Your own images in your own registry** (GHCR, via GitHub Actions in `mnmsw-api-spec`). The
  Applications currently reference `sebastine/project-tsukinome-*` on Docker Hub.
- **Automated tag bumps.** The Argo CD Image Updater annotations in `services/envs/*` are the
  older annotation style; check the current Image Updater docs, as newer releases moved to
  CRD-based config. Renovate or a GitHub Action that opens tag-bump PRs also fits the existing
  `scripts/promote-image.sh` promotion flow well.
- **Fix the charts first** (not touched in this pass; Helm isn't installed here so I couldn't
  render them): the default `ingress` host `users.local` collides across environments,
  `pullPolicy: Always`, empty `securityContext`, and a 500m CPU request on a 128Mi workload.
- Then add the namespace-scoped self-hosted runners (**Actions Runner Controller**) if you want
  builds inside the cluster.
- **Jenkins** (the old stub ran as root, had no volume, and pointed its Ingress at a Service
  that didn't exist): chosen for learning, since GitHub Actions covers the same ground with far
  less to operate. It is in git (`platform/jenkins`, official Helm chart, a Longhorn PVC, non-root,
  `jenkins.lab.internal`) as a manual-sync Application and has been running since 2026-12-06 (local
  admin login). Keycloak SSO is in git (a `jenkins` client with PKCE, groups `jenkins-admins` and
  `jenkins-readonly` mapped by matrix-auth, a `breakglass` local login for when Keycloak is down). It was
  applied on 2026-12-09, but the first login failed: the OIC plugin requests every scope in Keycloak's
  discovery document and Keycloak answers `invalid_scope` for the ones the client lacks, so the config now
  pins `scopesOverride: "openid profile email"`. A user also has to exist in Keycloak and be in
  `jenkins-admins`; until then the `breakglass` login is the way in. The order of steps is in
  `clusters/homelab/platform/jenkins.yaml`. **CI ownership migration (merged and applied 2026-12-12, not finished):** this
  repo keeps the Jenkins controller, namespace guardrails, and a small seed-job bootstrap (`mnmsw-api-spec-seed`).
  The application jobs, seed pipeline, and CI tools image live in `mnmsw-api-spec`; the old K8s CI/security jobs
  and manifest-publishing scripts were removed from this repo (#123, #124). **Checked read-only after the restart on
  2026-12-12:** the Jenkins Application had been synced (the controller pod started 21:22 UTC); the seed job
  exists, but build #1 failed because the Job DSL sandbox requires a specific build user and the controller did not
  have Authorize Project installed. No replacement jobs have been seeded yet. The persisted old jobs
  `mnmsw-k8s-ci` (failing on every
  commit poll with "Unable to find Jenkinsfile"), `mnmsw-k8s-security` and `mnmsw-sample-app-deliver` are still
  in Jenkins, because Job DSL ignores jobs that leave the config; the live Secrets `ci/nexus-deployer` and
  `ci/slack-ci` still exist, and their sealed files are gone from git, so the Application is OutOfSync on
  exactly those two (a sync that prunes would delete them). Still to do, by a person: create the Keycloak service
  user `mnmsw-seed`, add it to `jenkins-seed`, log in once so Jenkins creates its user record, then run the seed
  job and check the replacement jobs; delete the three old jobs in the Jenkins UI and decide what happens to the two
  Secrets. The following job and artifact-publishing details record the pre-migration state through 2026-12-11.
  A `smoke-test` job is declared as code (Job DSL plugin, JCasC
  `jobs:`), so it survives losing the home volume (which has a nightly backup, first run on 2026-12-10); it starts one agent pod, runs
  three steps and deletes the pod, and ran green on 2026-12-10 (first run: agent pod up in about a minute, mostly the image pull, connected
  and deleted afterwards), so SSO and the whole agent path are proven. The `ci` namespace has a
  ResourceQuota and a LimitRange (`platform/namespaces/ci-guardrails.yaml`). A second job, `mnmsw-k8s-ci`, is
  in git (`Jenkinsfile`): an agent pod with a pinned tools image (`images/ci-tools`, built and tested by
  `.github/workflows/ci-tools-image.yaml`) runs the repository's own checks (manifest policies, Helm chart
  render and schema check, secret scan) on every new commit to `main` and nightly. The tools image is
  published (public on ghcr) and Jenkins was synced on 2026-12-10 (job created from git at 02:27 UTC). Its
  first build ran on 2026-12-11: started by hand at 01:50 UTC on `62f5ecb`, green in 167 s (every repository
  check passed, gitleaks found nothing, 11 Helm charts rendered and schema-checked, the manifests packaged).
  A later build was started by the 5-minute poll about two minutes after a merge to `main`, so that trigger
  works (it had not fired in the roughly 23 hours before the first build, and I do not know why). The nightly
  trigger has not been seen yet. GitHub Actions still gates pull requests; Jenkins only sees `main`. Each
  build also packages the repository's rendered manifests into one tarball per commit
  (`scripts/package-manifests.sh`) and publishes it to Nexus (below). Still to do: monitoring.
  Nexus Community Edition is the chosen artifact repository (decided 2026-12-10, no JFrog Artifactory).
  It is running since 2026-12-10 (`platform/nexus`, vendor image and a StatefulSet, because Sonatype's
  single-instance chart is deprecated; a manual-sync Application, one node). Its first start, the heaviest
  thing synced so far, made the API server's `/readyz` fail twice for about 30 seconds (`etcd-readiness`, as
  the container started, after the image pull) on the shared HDD and then recover by itself, so any
  re-sync, restart or re-pull of Nexus carries the same risk. It has its own namespace, `artifacts`, with
  a quota and limits (`platform/namespaces/artifacts-guardrails.yaml`): in `ci` the quota would have refused
  its volume and left no room for builds. Its volume is in the nightly backup (first run on 2026-12-10) and is the one restored in the 2026-12-11 drill. The first
  login (admin password, licence acceptance, anonymous access off) is a person's step.
  **Publishing from Jenkins works (first upload 2026-12-11).** The `Publish to Nexus` stage runs
  `scripts/publish-to-nexus.sh` (upload, download again, compare the bytes; the repository is write-once) when
  the Secret `ci/nexus-deployer` exists; without it the stage says it skipped and the build stays green (the
  first build did exactly that). The Secret is mounted into the build pod's `tools` container as a netrc file,
  optional, so it is not a Jenkins credential and the controller needs no change. How it was turned on: (1) in
  Nexus, as admin, a person created a raw hosted repository `manifests` with "Allow redeploy" disabled, a role
  `manifests-publisher` holding only `nx-repository-view-raw-manifests-{browse,read,add,edit}`, and a user
  `jenkins` with that role; (2) `scripts/seal-nexus-deployer.sh` (it asks for that user and password, shows and
  stores nothing in clear) sealed the credential, committed in a PR; (3) after the merge, only that object of
  the manual `jenkins` Application was synced (agent pods read the Secret when they start; no restart).
  **It failed first, and the lesson is worth keeping.** The first sealed password did not match the Nexus
  account: two builds failed at the stage with HTTP 401 (`Nexus refused the credential for reading`), and
  Nexus's own audit log said `INCORRECT_CREDENTIALS` for user `jenkins`. That told a wrong password (what it
  was) apart from a missing privilege (which would show as a 403). The fix was a new password on the account
  and a re-seal with `--rotate` (a second PR and one more sync of that one object). Generate such a password
  straight into the clipboard (`openssl rand -base64 32 | pbcopy`) instead of printing it: anything displayed
  on a terminal or pasted into a chat has to be treated as exposed. The next build, started by the poll after
  the merge, uploaded `mnmsw-k8s-manifests-ce73a54d10b9.tar.gz` (80,631 bytes): Nexus's request log shows
  `jenkins` getting 404 for the object, then PUT 201, then GET 200, and the console says the bytes in Nexus
  equal the bytes built. That proves browse, read and add; edit was not exercised. Not seen yet: a second build
  of the same commit saying "already there, identical" (it depends on the tarball being byte-for-byte
  reproducible, which I have not checked). Anonymous access to Nexus is off (an anonymous request gets 401).
  The traffic is plain http inside the cluster (no DNS name or CA trust needed), so the password crosses the
  pod network unencrypted: acceptable in a lab, and the first thing to change when the pod network is not
  trusted. Every build also logs a retried `403 Forbidden` on the Kubernetes plugin's exec WebSocket into the
  agent pod (2 to 5 retries, each recovering after 2 s); the Jenkins service account is allowed to exec, and I
  do not know the cause.
  **SonarQube Community Build** (code quality, asked for on 2026-12-10) is running since 2026-12-11:
  `platform/sonarqube`, `clusters/homelab/platform/sonarqube.yaml` (manual sync, synced by a person at
  00:24 UTC), its own namespace `sonarqube` with a quota and limits. Chart `sonarqube/sonarqube` 2026.5.1008 with
  the build pinned to 26.12.0.136340, no licence to accept. Its database is a PostgreSQL 17 of its own
  (CloudNativePG, `longhorn-db` so `Retain`): since Community Build 26.2 the chart brings no PostgreSQL, and the
  H2 it falls back to is for tests. With persistence off, that database holds ALL its state; the search index is
  rebuilt from it at start.
  **It needed a person first.** Its Elasticsearch refuses to start unless the node has `vm.max_map_count` of
  at least 524288, and every worker had 65530 (read from `/proc` on 2026-12-10). The chart's own fix is a
  privileged root init container; it is switched off, because Pod Security `baseline` rejects it and it
  changes a setting of the whole node from inside a pod, and SonarSource calls running without the
  prerequisite unsupported. Instead, on 2026-12-11, on ONE worker (`k8s-wrk3`: wrk1 carries the Tailscale subnet
  router and Keycloak, wrk2 Nexus, wrk4 lab-dns and both databases), a person wrote `vm.max_map_count=524288` to
  `/etc/sysctl.d/99-sonarqube.conf` and ran `sudo sysctl --system`, and the node was labelled
  `lab.internal/sonarqube-ready=true`. **Both exist only on that node and in the live cluster, not in git**: a
  rebuilt or replaced wrk3 needs them again, and without the label the pod stays Pending, which is harmless.
  First start (2026-12-11, the label at 00:34 UTC): the pod was Ready 475 s later (image pull about 3.5 minutes,
  the JVMs about 4), the status endpoint says `UP` and the ingress answers 200. **It cost the control plane**: four
  isolated `/readyz` failures (never two in a row, so the stop line held), the controller-manager on cp3 and the
  scheduler on cp2 exited and were restarted, and etcd logged about 1,900, 2,200 and 950 slow-operation lines on
  cp1, cp2 and cp3 with 21, 21 and 11 slow disk syncs. Any re-pull or restart carries the same risk. The pod asks
  for 4 Gi and may use 6 Gi (SonarSource asks for 4 GB to start and 8 GB for production); at Ready it used about
  1.8 GiB, one reading at the end of the start and not under analysis load, so whether 6 Gi is enough is still
  open. Its database volume joins the nightly backup with the 04:30 UTC run of 2026-12-11 (its first full read,
  not yet observed). The Homepage tile is in.
  **First login and Keycloak SSO (2026-12-11).** The local `admin` last signed in at 04:01 UTC and its
  forced-password-change flag is now clear, which fits the change having been made (I did not sign in myself);
  forced authentication is saved as on. SSO is SAML, because this edition has no OpenID Connect login. It works
  since 05:10 UTC: a real Keycloak login created the user with name and email and put it in `sonar-users` and
  `sonarqube-admins`, and that group holds Administer System. The local `admin` stays as the break-glass way in.
  **Getting there took several rounds, and each is worth keeping.** (1) SonarQube did not know its public
  address, so it told Keycloak to call back to `http://localhost:9000` and Keycloak answered "Invalid redirect
  uri": set the Server base URL before testing. (2) A Keycloak "User Property" mapper has two fields, "Property"
  (what to read from the user) and "SAML Attribute Name" (the label SonarQube looks it up by). The live mappers
  had SonarQube's names in the first and nothing in the second, so Keycloak sent unnamed attributes and
  SonarQube refused the login with "all attributes must have a name", which does not say which attribute. I
  found the three mappers by reading Keycloak's mapper tables read-only, after a person said I could. (3) The
  `login` mapper also read a property that does not exist. (4) SonarQube's settings page lost one field on a save
  (five saves ran at once and one hit a duplicate-key error), so every field must be read back after saving.
  Saving SAML settings never restarted the pod. The Keycloak client was built by hand: the block in
  `realm-homelab.yaml` now matches its four mappers but has never been imported, because the import skips an
  existing realm. The SonarQube side lives in its database (covered by the nightly backup), not in git.
  **Not seen:** the Test Configuration result page (it is shown only on the page), a user who is not in
  `sonarqube-admins`, and sign-out (SonarQube documents no single sign-out for SAML). **Nexus has no SSO**: SAML
  login is a feature of the paid editions according to Sonatype's documentation (I did not test it), so it keeps
  local accounts, with anonymous access off. Not done yet: a look at what the Community Build covers (branch and
  pull-request analysis, which of this repository's languages).

  **DevSecOps pipeline, updated 2026-12-12.** Intended stages: Gitleaks, SonarQube (SAST), Trivy (dependencies and
  licences), automated tests, Docker build, Trivy (image), Cosign + SBOM, deploy to staging, OWASP ZAP (DAST),
  approval, promotion through Argo CD. Application pipelines and their job definitions are maintained in
  `mnmsw-api-spec` (merged and applied 2026-12-12; what is still unverified is in the migration note under the
  Jenkins section above).
  The following implementation details are historical notes from before the repository split:
  1. **Retired K8s-repository scanner job:** `mnmsw-k8s-security` (`Jenkinsfile.security`, removed from this repo),
     manual only, one pod
     per scanner (Trivy 0.77.0; SonarScanner 12.5, an image of about 400 MB) so the two big pulls are done one at a
     time under the stop line. REPORT-ONLY: Trivy exits 0 and SonarQube does not wait for its quality gate (the default
     gate asks for 80% coverage on new code, which this repository cannot give). The SonarQube stage skips until a
     token is sealed (`scripts/seal-sonarqube-scanner.sh`, after the project is created by hand in SonarQube).
     Nothing here has run: the Jenkinsfile cannot be linted offline, Trivy's flags were checked against its own
     docs for the pinned release, and the first run is the test. Then: a nightly trigger, `TRIVY_EXIT_CODE=1` with a
     `.trivyignore`, a quality gate the repository can meet, Slack on failure.
  2. Build, image scan, SBOM and Cosign. **The CI repository is `mnmsw-api-spec`** (public,
     `github.com/iam-sebastien/mnmsw-api-spec`, strictly for CI: the pipelines, the Jenkins job definitions, the CI
     tool images, and a small sample service for them to build): an older repository of the same name under another
     account is not visible to this account, and the deployed `sebastine/*` images have no source here, so there was
     nothing to build. The sample service is a small
     standard-library Python service with 11 unit tests when it was created and a Dockerfile pinned by digest. **Registry: Nexus** (decided
     2026-12-11, over ghcr). SYNCED 2026-12-11 18:53 UTC, only the `registry` port of the Nexus Service and the Ingress
     `registry.lab.internal`, `/readyz` ok throughout, Nexus not restarted; from this Mac `GET /v2/` answers 401 from
     Nexus with the lab certificate. **The application pipeline is in the CI repository, `mnmsw-api-spec`, and only
     partly verified live:** its Jenkinsfiles and Job DSL are in that repository; the seed bootstrap in this repo
     was merged and applied on 2026-12-12 (the migration note in the Jenkins section above has the state), the seed
     job has not run yet, and the scan, sign and deliver stages have not run. One
     pod per stage, and the parameter `UP_TO` (test, build, scan, sign) stops a run early so each tool image is pulled
     alone: python (43 MB), Kaniko `v1.29.3-debug` (25 MB), Trivy (already pinned for the repository scan), Cosign
     `v3.1.6-dev`. All pinned by tag and digest. **Source checks in front of it (in the API repo, NOT RUN):**
     Gitleaks, Trivy on dependencies, Dockerfile and licences, and SonarQube are mandatory checks that fail the run.
     SonarQube runs after the tests, not before as listed
     above, because it reads the coverage report the tests write. Its Jenkins global installation is `SonarQube`,
     with the project-scoped Global credential `sonarqube-mnmsw-sample-app`; `sonar.qualitygate.wait=true` makes the
     scanner fail the build when the SonarQube quality gate fails. The live Jenkins UI integration is configured,
     but the revised pipeline has not yet run to verify an analysis and gate result. Two more optional Secrets
     switch the later stages on, like the Nexus and Slack ones: `ci/registry-push` (a Docker `config.json`; `scripts/seal-registry-push.sh`; without it the image is built and
     not pushed) and `ci/cosign-key` (`scripts/seal-cosign-key.sh`, needs `cosign` on the laptop; the public key is
     committed as `platform/jenkins/cosign.pub`). By hand in Nexus first: a Docker hosted repository with an HTTP connector
     on port 5000, the Docker Bearer Token realm, a CI user whose role has the privilege
     `nx-repository-view-docker-<repository>-*`, and later a read-only user for pulls.
     **Decisions and risks written down:**
     * **The builder is Kaniko, and it runs as root inside its container** (it unpacks the base image into its own
       filesystem). It is not privileged and has only the default capabilities, so the `ci` namespace's Pod Security
       level (baseline) admits it, and the run-as-non-root policy, which only warns, warns. The original Kaniko
       (`GoogleContainerTools`) is archived and gets no security patches; the images are from the community fork
       `osscontainertools/kaniko`, which publishes them (Chainguard's fork does not). A rootless builder would need user
       namespaces or an unconfined seccomp profile, which baseline refuses: not attempted. It builds only this
       repository's own `main`.
     * **Signing is key-based, with no public transparency log.** There is no OIDC identity here for keyless signing, and
       the registry is private, so a log entry would only leak image names. Cosign 3.1.6 needs three deprecated flags for
       that (`--use-signing-config=false --tlog-upload=false --new-bundle-format=false`; read in its source, removed in
       Cosign 4) and verification needs `--insecure-ignore-tlog`. The old signature format is used because it is a plain
       tag any registry stores; the new one needs the OCI referrers API, which Nexus Community Edition may lack (not
       checked).
     * **Scan comes after the push, and the signature is the "passed" mark.** Trivy reads the pushed image by digest, so an
       unscanned image exists in the registry; nothing signs it unless the scan stage passed. The scan is report-only
       now (`TRIVY_EXIT_CODE=0`); setting it to 1 makes a finding stop the run before the signature.
     * **Not checked, because nothing has run:** the Jenkinsfile cannot be linted offline (the four pod specs passed a
       server-side dry-run, the Kaniko one with the expected root and run-as-non-root warnings); whether Nexus accepts
       Cosign's tags; whether Traefik's default timeouts pass the layer uploads (small here); Trivy's flags were
       read from its current documentation, not the 0.77 one; Kaniko, Cosign and Trivy flags were read from their
       source or docs, not run.
     **Deploying needs the nodes:** a kubelet resolves names and trusts CAs through its own host, not the cluster's, so
     each of the 7 nodes needs the registry name, the CA file and a containerd `hosts.toml` (and each app namespace a pull
     secret for the read-only user) before step 3. Written, not run: `scripts/node-registry-trust.sh` (per node: check by
     default, `--apply` writes the hosts entry, the CA and `hosts.toml`, and never restarts containerd) and
     `scripts/seal-registry-pull.sh` (the read-only login, sealed once per environment: `app-dev`, `app-staging`, `app-prod`). Cost of choosing Nexus: it becomes a runtime
     dependency (one pod on the shared HDD, a cold start of minutes; cached images still run while it is down), and its
     20 Gi volume needs a cleanup policy. The order of the first runs: `UP_TO=test`, then `build` (without the login, to
     prove the Dockerfile), then the login is sealed and `build` again, then `scan`, then the key is sealed and `sign`;
     one at a time, with the control plane calm for ten minutes in between.
  3. Dev and staging deploys, and OWASP ZAP against staging. The environments are in git (`apps/mnmsw-api-spec`, a
     Kustomize base plus an overlay per environment, and `services/envs/{dev,staging,prod}/mnmsw-api-spec`) and are
     enabled one at a time (below); each overlay's image digest is a placeholder until a first signed image exists. A
     build travels dev, then staging, then prod. Promotion is a one-line change in git (`scripts/promote-image.sh`:
     rewrites the digest, refuses staging unless dev already runs it and prod unless staging does, opens a pull request
     from a `promote/*` branch; the one exception is `prod --qa-passed`, for a digest whose signed QA attestation the
     pipeline has verified, so QA and production can be separate promotions even if staging has moved on to a newer
     build), and `scripts/wait-for-promotion.sh` waits until the service answers with the new
     version. ZAP is the baseline (passive) scan, in the pipeline below. Written, tested against stubs, never run.
  4. An approval step, then promotion to `prod`: the job `mnmsw-api-spec-deliver` (`Jenkinsfile.deliver` in
     `mnmsw-api-spec`; `UP_TO=deliver` of the build job starts it). Verify the signature, dev pull request, wait, staging pull request, wait,
     ZAP, approval in Jenkins, production pull request, wait. The pipeline only ever changes git; a person merges each pull request and
     that merge is what Argo CD applies. The pipeline acts as a GitHub App (`<name>[bot]`), not as you: a personal token
     acts as its owner, the administrator, so no branch protection could tell the pipeline from the owner. The App is NOT an
     administrator, and `main` requires one approving review (switched on 2026-12-12, after the App opened its first pull
     request), so a person must approve what the pipeline proposes, and the pipeline cannot approve its own pull request. Its
     credentials are the Secret `ci/github-app` (`scripts/seal-github-app.sh`: App ID, installation ID, private key); a pod
     trades them for a one-hour installation token (`mnmsw-api-spec/scripts/github-app-token.sh`). By hand, before the first
     run: create and install the App on this one repository (contents and pull requests: read and write), seal it, label ONE node
     `lab.internal/zap-ready=true` (the ZAP image is ~1 GiB: it is pulled once, there, with the control plane calm; k8s-wrk4
     already holds the agent and CI tools images, and is not the SonarQube node), and sync the `jenkins` Application to
     create the job. Not yet: a Slack message when a pull request or the approval is waiting, an OpenAPI file with
     `zap-api-scan.py` (the baseline's spider only finds `/` on this service), Kyverno enforcing the signature, a ZAP
     scan through Traefik's TLS. What the App can still do if its key leaks: push a branch, open pull requests, and approve
     a pull request YOU opened (never its own); with "approve the latest push by someone other than the pusher" required, it
     cannot push to your open pull request and then approve that. Revoke by deleting the key on the App's page.
  Every new tool image is a cold pull on the shared HDD, so each is introduced alone, after the previous one has
  been calm for ten minutes.

Environments are enabled one at a time, each by its own pull request, in `clusters/homelab/services/kustomization.yaml`, in
the order a build travels: dev, then staging, then prod (a merged line is a deploy: the root Application syncs by itself).
Until the first signed image is promoted, the sample app's pod stays Pending: its digest is a placeholder and no node carries
`lab.internal/registry-ready`, so nothing is pulled. Dev exists so that the first deploy of a build is separate from the one
that is scanned and approved: each environment only takes what the one before it already runs.
Status, 2026-12-12: staging, dev and prod are all enabled, and none has run an image yet (each pod is Pending).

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

- **Adopt what's running but not in git:** `ingress-nginx`, the MetalLB
  install. Export with `kubectl get -o yaml`, strip `status`/`managedFields`/
  `last-applied-configuration`, and **never copy Secret values into the repo**. A good next
  exercise, and it makes the cluster rebuildable from git.
- **Replace unmaintained images:** pin `tailscale/k8s-proxy`
  (`bitnamilegacy/rabbitmq` and `bitnami/redis:latest` left with `studyapps`). Consider **CloudNativePG** for Postgres, which also gets you backups
  and failover for free.
- **Finish the node upgrade** (v1.34.2 to v1.34.13 across nodes).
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
