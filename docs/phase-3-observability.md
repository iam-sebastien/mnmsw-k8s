# SRE Observability, 24x7 On-Call & Postmortems

Named after box 5 of the platform architecture diagram. It is the part of the platform that answers four questions:
**is it healthy** (metrics, service level objectives), **what happened** (logs, and traces once something sends them), **who finds out** (alerts, on-call)
and **what do we change so it does not happen again** (postmortems, toil). It runs on the same seven small VMs and
the one shared HDD as everything else, so most of this page is about what was left out and why.

| Box 5 says | Here it is |
|---|---|
| SLA/SLO monitoring and latency tracking (Prometheus, Grafana) | Prometheus and Grafana, dashboard **SRE: service levels and error budgets**: API server availability against a 99.5 % objective with error budget and burn rate, etcd latency, ingress availability and latency per service. |
| 24x7 incident response and alerting | Alertmanager to Slack (critical alerts to their own channel and ping the owning team), plus an **outside heartbeat** so the silence of the whole monitoring stack is itself an alert (described in [roadmap.md](roadmap.md), item 3). Two **burn-rate alerts** on the API objective. |
| Postmortems and root-cause remediation | Logs next to metrics (Loki in Grafana, same time range), and the practice below. |
| Toil elimination through automation | Everything is code: dashboards, alerts, sealing scripts, the staged-sync helper. Nothing in Grafana is edited by hand (dashboards are read-only there). |

## What is installed

| Application | Namespace | What it is | Cost |
|---|---|---|---|
| `kube-prometheus-stack` (manual sync) | `monitoring` | The Prometheus Operator, **one** Prometheus (3 days, 60 s scrape, 6 Gi), **one** Alertmanager, kube-state-metrics, node-exporter, and now **one Grafana** (1 Gi volume, Keycloak sign-in) | Grafana: limits 300m CPU + 2 x 100m (sidecars), 512Mi + 2 x 128Mi memory |
| `loki` (manual sync) | `logging` | **One** Loki pod, single binary, filesystem storage on a 10 Gi `longhorn-single` volume, **7 days** retention | requests 100m / 256Mi, limits 500m / 768Mi |
| `alloy` (manual sync) | `logging` | A log shipper (Grafana Alloy) per node, **staged by a node label**: workers first, control planes last | per node requests 50m / 96Mi, limits 200m / 256Mi |
| `tempo` (manual sync) | `tracing` | **One** Tempo pod, single binary, blocks on a 5 Gi `longhorn-single` volume, **72 hours** retention, OTLP in on `tempo.tracing.svc` :4317 (gRPC) and :4318 (HTTP). **Nothing sends spans yet.** | requests 50m / 192Mi, limits 300m / 512Mi |

Not installed, on purpose: an object store (see below), an Elasticsearch/Kibana stack, Tempo's metrics generator
(service graph and span metrics; see "Traces").

## How the data flows

```
 metrics   every component  <--scrape (60 s)--  Prometheus  --rules-->  Alertmanager --> Slack  and  --> outside heartbeat
 logs      pod stdout --> container log FILES on the node (/var/log/pods)
                             <--tail-- Alloy (one per labelled node) --push--> Loki (one pod, a volume)
 traces    app --OTLP :4317/:4318--> Tempo (one pod, a volume)            (no app sends yet, see "Traces")
           (declared: app --OTLP--> otel-collector --> Tempo / Loki OTLP / Prometheus scrape)
 you       browser --> grafana.lab.internal (Traefik, private CA) --> Grafana --reads--> Prometheus / Alertmanager / Loki / Tempo
                       login: Grafana --> keycloak.lab.internal (group -> role)
```

## Decisions you can defend

- **Lean on purpose.** The last attempt (Prometheus x2, Loki x3 on an in-cluster S3 store, Tempo, Jaeger, Alloy on
  every node) was removed on 2026-12-09 because starting it pushed control-plane IO past the safe limit on the shared
  disk (history below). The numbers this time: container logs on all nodes total about **370 MiB** today, so steady
  state is small; the danger is the **cold start** (an image pull and a volume attach each), not the running load. So
  there is one of each thing, no object store, and every cold start is a separate, gated step.
- **Loki on a plain volume, not S3.** At this volume a single pod with a filesystem store and 7 days of retention is
  enough, and it removes SeaweedFS (3 masters, volume servers, filer), the thing whose start tripped the stop line.
  The cost is honest: one replica means logs are unavailable while the pod restarts and are lost if the volume is,
  and `longhorn-single` keeps one copy. Logs are for diagnosis, not an audit trail; the day they must be kept, Loki
  moves to object storage (the chart supports it) and gets a backup.
- **Tempo on a plain volume too, and not wired to anything yet.** The first attempt put Tempo on the in-cluster S3
  store, and starting that store was the event that pushed control-plane IO from 15 % to 51 %. Tempo's own local
  storage on one `longhorn-single` volume needs no store, and 72 hours of traces is what a debugging session looks
  back over. Same cost as Loki, said the same way: one replica, so traces are unavailable while the pod restarts and
  gone if the volume is. It is deployed before anything sends spans because the backend, the volume, the Grafana data
  source and the cold start are the parts that can fail, and they should be proven on their own.
- **Alloy reads log files, not the API server.** The earlier design had Alloy tail logs through the API server, which
  puts every log byte through the control plane on the shared disk. Reading `/var/log/pods` on the node it runs on
  does not touch the control plane at all. It also happens to be the only thing that works here: the API server on
  `k8s-cp2` is refused when it asks a kubelet for logs (`kube-apiserver-kubelet-client` is Forbidden; cp1 and cp3
  work), so `kubectl logs` through cp2 fails, which is not investigated yet. Cost: a hostPath mount, so Alloy runs
  as root with a read-only root filesystem, no capabilities and a read-only mount; `logging` is exempt from the
  hostPath admission policy by namespace, like `monitoring`.
- **Alloy is staged by a node label.** The DaemonSet's `nodeSelector` is `lab.internal/log-shipper=true`, which
  matches **no node** until a person labels one. Syncing the Application creates nothing but the object; each
  `kubectl label node` is one small pod. Workers first, one at a time, with the stop line between them, control
  planes last. A follow-up PR drops the selector once all seven are labelled.
- **Least privilege for the two readers.** Alloy's own ClusterRole can only read pods (the chart's default could read
  every Secret and ConfigMap in the cluster; `platform/alloy/extras/rbac.yaml` replaces it). Grafana's sidecars may
  read ConfigMaps in `monitoring` only (`extras/grafana-rbac.yaml`); the chart's version also grants Secrets, and that
  namespace holds the Slack webhooks and the heartbeat URL.
- **No default dashboards.** The chart ships about thirty. They assume the full stack's recording rules and the
  apiserver latency buckets and cAdvisor series this lean one drops, so they would open mostly empty, and a
  dashboard that is quietly empty is worse than none. Ours (`extras/dashboards/`, three JSON files) use only metrics
  that exist here, and every query was run against the live Prometheus before it was committed.
- **Sign-in is Keycloak, with a sealed break-glass.** Roles come from groups (`grafana-admins`, `-editors`,
  `-viewers`); a user in none is refused rather than quietly made a viewer. The local admin login (sealed, in
  `extras/grafana-admin.sealed.yaml`) is for the day Keycloak is down, which is when you most need dashboards.
- **Grafana on `lab.internal`, Prometheus and Alertmanager on Tailscale.** Grafana has a login; the other two have none
  and Alertmanager's lets anyone silence alerts.

## The objective, and what it can and cannot say

**API server availability: 99.5 % of requests (WATCH and CONNECT excluded) answered with something other than a 5xx.**
The error budget is therefore 0.5 %. A burn rate of 1 spends it exactly as fast as the window allows; 14.4 would
spend 2 % of a 30-day budget in an hour. Two alerts, each needing a long and a short window so a finished spike does
not page and a slow leak is not missed:

| Alert | Condition | Severity | Meaning |
|---|---|---|---|
| `APIServerErrorBudgetFastBurn` | 14.4x over 1 h **and** 5 m, for 2 m | critical | a real outage: wake someone |
| `APIServerErrorBudgetSlowBurn` | 6x over 6 h **and** 30 m, for 15 m | warning | a steady trickle: look in working hours |

What this cannot say yet, said plainly: Prometheus keeps **3 days**, so the dashboard's window is 3 days, not the 30
days an SLO is normally measured over. The alerts do not mind (they look back 6 hours); a monthly report would. There
is no latency objective on the API server (its latency histogram is dropped to keep Prometheus small; only the
average is available), and the ingress availability and latency panels have no objective yet, only a picture. Add an
objective when a service has users who would notice.

## On-call, postmortems, toil (the practice, for a one-person homelab)

- **On-call = what reaches a human.** Critical alerts go to the critical Slack channel and ping the owning team,
  everything else to a quieter one, and a Watchdog heartbeat to an outside service pages when *Alertmanager itself* or the
  path to Slack is dead. A pager that cannot be silent by accident is the point. The drill on 2026-12-11 silenced the
  Watchdog for 15 minutes: the pings stopped (the notification counter stood still) and resumed a minute after the
  silence expired. What the outside check itself showed (when it went late and down, where the alert arrived) is **not
  recorded here**; only the person who owns that account can see it.
- **A postmortem is a short document written after any page that mattered:** what happened (timeline from the
  logs and dashboards), the impact (how much error budget it spent), the root cause, what went well, and a **fix that
  is code** (an alert, a limit, a script), not a resolution to be careful. Blameless: the system allowed it. The
  entries in [interview-decisions.md](interview-decisions.md), section 4 ("What went wrong, and what I learned": signal,
  what I measured, cause, fix, lesson), are the format; S1 (the control plane flapping on slow disks) and S4 (parking
  Phase 3) are the two worked examples.
- **Toil elimination is the rule that nothing is done twice by hand.** The staged-sync helper with the stop line, the
  sealing scripts and the dashboards-as-code exist because each was once a manual step that went wrong or took an
  hour.

## Traces

Tempo is a trace *store*; traces exist only when something is **instrumented** (an SDK, or a proxy that emits spans).
Nothing in the cluster is yet, so Grafana's Tempo data source will answer and show no traces. The first source worth
wiring, and why it is a separate decision and not part of deploying Tempo:

- **Traefik** (the ingress) sees every request to Argo CD, Grafana, Jenkins and Keycloak, so a span per request shows
  where a slow page spent its time. It speaks OTLP natively (`tracing.otlp` in its static configuration, with a sample
  rate), but changing static configuration **restarts the ingress controller**, the front door of everything, so it is
  its own PR and its own go-ahead.
- Keycloak (`tracing-enabled`) is the other candidate; it restarts a service people sign in through.
- **Jenkins** (added 2026-12-19, `platform/jenkins/values.yaml`): the OpenTelemetry plugin sends one trace per build, a
  span per stage and step, through the collector below to Tempo, and a build page links to its trace in Grafana. The
  same file turns on the Prometheus plugin's metrics (the chart's ServiceMonitor), four alerts (Jenkins down, builds
  stuck waiting for an agent, a failed job, a seed job that did not succeed) and the dashboard **CI/CD: Jenkins**
  (`platform/jenkins/extras/dashboards/jenkins.json`). Its logs needed nothing: Alloy already ships the controller's and
  every agent pod's output to Loki.

**The OpenTelemetry Collector (`platform/opentelemetry`; first sync 2026-12-12 crash-looped, see the end of this paragraph).** One gateway pod in `tracing`
that an application sends OTLP to (`otel-collector.tracing.svc`, :4317 gRPC or :4318 HTTP), and that forwards traces to
Tempo, logs to Loki's OTLP endpoint and metrics to Prometheus (re-exposed on :8889 for a ServiceMonitor, because pushing
needs a Prometheus restart). An SDK then knows one address; moving a backend, sampling or dropping an attribute is a change
there, and the Kubernetes attributes (namespace, pod, Deployment) are added on the way. It does **not** replace Alloy, which
stays the node agent that tails pod logs. **Not deployed, deliberately:** the OpenTelemetry *Operator*, whose pod-mutating
webhook would sit in front of every pod creation to inject auto-instrumentation (nothing runs in `app-*` to instrument, and the
ingress-nginx webhook is why this cluster is wary of that shape), and the span-metrics connector (more series on a Prometheus
with 3 days on a shared disk; add it with the first real traffic). Nothing real sends to it yet; one test trace, log and metric
went through it on 2026-12-12 (below).
**First sync, 2026-12-12:** the pod crash-looped because collector 0.166 REMOVED `resource_to_telemetry_conversion` from the Prometheus
exporter (`resource_constant_labels` replaces it) and exits at config validation, before it writes a log line that `kubectl logs`
can read; the message was only in Loki. The corrected config was checked with the collector's own `otelcol-contrib validate` in a
throw-away pod (the old config exits 1 with that error, the new one exits 0). After the re-sync, **one trace, one log record and one
metric** sent to `otel-collector.tracing:4318` (OTLP/HTTP, through the API server's service proxy, since the receivers listen on the pod
IP, which `kubectl port-forward` cannot reach) were each found at the other end: the span in Tempo by trace id, the log line in Loki
under `service_name`, the metric in Prometheus (value 7) via the ServiceMonitor, about 30 s later. The pod uses about 8m CPU and
51 Mi. Not tested: a real application's SDK, the `k8s_attributes` enrichment (the test sender is not a pod), sampling.
The homepage's **OpenTelemetry** tile (in the Governance & Observability Plane, with Loki and Tempo) opens Grafana's Explore on the collector's own counters: accepted per
signal, and refused. It sits at zero until something sends; nothing but the test above has.

Left out on purpose: **Tempo's metrics generator** (service graph and span metrics). It writes to Prometheus over
remote write, which needs `enableRemoteWriteReceiver`, i.e. restarting Prometheus and its 3-day volume on the shared
disk, to draw a service map of nothing. Add it together with the first span source. The Grafana data source already
links a span to the logs of the same pod in Loki (`pod` and `namespace` labels, a few minutes either side).

## Rolling it out (nothing here is live until a person syncs it)

**Status on 2026-12-11:** `loki` is synced and Ready (its first start tripped the `/readyz` stop line for about three
seconds, then everything was calm for minutes), and the two sealed Grafana secrets are synced and decrypted. Nothing
else is: no Grafana pod or volume, no Tempo, no Alloy pod. Update this line when the next stage has happened.

Merging the PRs changes **nothing in the cluster** except the `logging` and `tracing` namespaces' quotas and limit ranges
(`platform-namespaces` applies on refresh) and the homepage tiles. All four Applications are manual-sync, in stages,
under the stop line: **abort a stage if `/readyz` fails twice in a row, or control-plane IO pressure (avg10) stays
above 30 % for about 40 seconds; wait until it has been calm again before the next stage.**

1. `loki`: one StatefulSet, one 10 Gi volume to create and attach. Wait for Ready, then check the Service answers.
2. The two sealed Grafana secrets (`grafana-oidc`, `grafana-admin`) alone, with a `resources` filter, and check
   they decrypt (the controller's logs; `kubeseal --validate` before merge already proved the ciphertext).
3. Grafana's pieces that start nothing (ConfigMaps, dashboards, Role and RoleBinding, Service, ServiceMonitor, Ingress, the alert
   rules): no pod, no volume.
4. `tempo`: one StatefulSet, one 5 Gi volume. Wait for Ready, check `/ready` and that a test span sent to :4318 can be read back.
5. Grafana's volume (1 Gi) and Deployment: the cold start (three images, one volume). After Tempo, so two cold starts never overlap.
   The Deployment `Recreate`s later on, a minute of downtime.
6. The `alloy` Application: **zero pods** (the node selector matches nothing).
7. `kubectl label node <worker> lab.internal/log-shipper=true`, one worker at a time. After each: the pod Ready, lines
   arriving in Loki, the stop-line numbers calm for a few minutes. Control planes last, one at a time.
8. Check it from Grafana: the three dashboards load, the Loki and Tempo data sources answer, an error line you create shows in
   **SRE: logs**, the homepage's Tempo tile opens Explore on the Tempo data source.

## What was checked, and what was not

Checked before merge: every chart renders; the rendered Loki, Alloy and Grafana objects pass a **server-side dry
run** against the live API server (admission, quota and policies included); every Prometheus expression in the
dashboards and alerts was run against the live Prometheus and returned data (or, for alerts, correctly nothing);
the moved sealed secrets still decrypt (`kubeseal --validate`); `./scripts/validate.sh`.

Tempo, added in a second PR, got the same checks (chart render, server-side dry run of the StatefulSet, Service and
quota, `./scripts/validate.sh`, its alert expression against the live Prometheus), and the rendered Grafana objects
differ from the first PR's by exactly one thing, the Tempo data source.

**Not** checked, because nothing is running yet: that Tempo 3.1 starts as a single binary on local storage with this
chart (the chart's defaults say so; the first sync is the proof), an OTLP span going in and coming back out, the metric
name `tempo_discarded_spans_total` behind `TempoDiscardingSpans` (an alert on a name that does not exist stays silent
forever; check it against Tempo's `/metrics`), the Explore link on the homepage's Tempo tile, any LogQL query (the Loki panels and the log pipeline's
alerts), whether Alloy's file discovery matches the real pod directories, the Keycloak login end to end (the
`grafana` client and its groups exist; the user must be in `grafana-admins`), `promtool` / `amtool` (not installed here), and how the shared disk reacts to the
cold starts. The first sync is the test; that is why it is staged.

---

## History: the stack that was removed on 2026-12-09

Three kinds of signal answer three different questions: **metrics** say *that* something is wrong
and how bad, **logs** say *what* happened, **traces** say *where* in a chain of services the time
went. This phase installs all three, a place to look at them (Grafana, signed in through Keycloak),
and the object store that holds the logs and traces.

> **Status: REMOVED on 2026-12-09 (Prometheus, Alertmanager, Grafana, Loki, Jaeger, Alloy, Tempo, SeaweedFS: all of it); the rest of this
> page is kept as the record of what was built and why it was parked.** It was deployed on 2026-12-05, then scaled to zero and held, because the
> control-plane VMs share one HDD with the workers and starting this stack pushed control-plane IO
> past the safe limit. The manifests are no longer in the tree (git history has them). Why, the exact state, and the conditions and staged
> procedure for bringing it back are in
> [Parked: Phase 3 observability](roadmap.md#parked-phase-3-observability); do not un-park it
> without them. It builds on [Phase 1](phase-1-foundations.md) (private CA, DNS, Traefik, Sealed
> Secrets) and [Phase 2](phase-2-identity.md) (Keycloak, the `grafana` client), both live. What was
> checked offline: every manifest builds, all 13 Helm charts render and pass schema validation, and
> the sealing scripts were run against a throwaway key (unsealed again to prove the secrets agree
> with each other). What only a running cluster can tell you is under [Verify](#verify).

### What gets installed

| Application (wave) | Namespace | What it is |
|---|---|---|
| `prometheus-operator-crds` (1) | `monitoring` | **Only** the CRDs (`ServiceMonitor`, `PodMonitor`, `PrometheusRule`, ...) |
| `trust-manager` (2) | `cert-manager` | Copies the private CA's public certificate into labelled namespaces |
| `seaweedfs` (4) | `storage-system` | In-cluster S3 store: 3 masters, 3 volume servers, filer, 2 S3 gateways |
| `kube-prometheus-stack` (4) | `monitoring` | Prometheus x2, Alertmanager x2, Grafana, kube-state-metrics, node-exporter, the standard alerts and dashboards |
| `loki` (5) | `logging` | Log storage: 3 replicas on S3, 14 days |
| `tempo` (5) | `tracing` | Trace storage: 1 replica on S3, 7 days, span metrics into Prometheus |
| `alloy` (6) | `logging` | One collector per node (all 7, control planes included) that ships pod logs to Loki |

Also changed: a `longhorn-single` StorageClass (1 replica, for software that replicates itself); a
trust-manager `Bundle` that publishes the CA as ConfigMap `lab-ca` to namespaces labelled
`trust.lab.internal/inject=true` (`monitoring` now is); four more chart repos allowed in the
`platform` AppProject; and **metrics switched on in the earlier phases**: cert-manager, Traefik,
Sealed Secrets, metrics-server, CloudNativePG (operator and the `keycloak-db` PodMonitor), Keycloak.
`platform/monitoring-config` adds scrape targets for what isn't installed through Helm here (Argo CD,
Longhorn, MetalLB, lab-dns) and a short list of alerts of our own.

### How the data flows

```
 metrics   every component  <--scrape--  Prometheus x2  --rules-->  Alertmanager x2   (evaluated, not delivered: see Limits)
 logs      pod stdout --> kubelet --> API server <--tail-- Alloy (1 per node) --push--> Loki gateway --> Loki x3 --+
 traces    app --OTLP :4317/:4318--> Tempo --+--> span metrics --remote write--> Prometheus                         |
                                             +------------------------------------------------------+            |
                                                                                                    v            v
                                                                              SeaweedFS S3 gateway  (buckets: loki, tempo, ...)
 you       browser --> grafana.lab.internal (Traefik, lab-ca cert) --> Grafana --reads--> Prometheus / Loki / Tempo
                                  login: Grafana --> keycloak.lab.internal (group -> role)
```

### Decisions you can defend

- **Why object storage for Loki and Tempo.** Logs and traces are large, append-mostly and
  disposable after N days. Putting the bulk in S3 leaves the pods nearly stateless (small local
  volumes for the write-ahead log only), so they can be restarted, rescheduled and scaled freely.
  Both products are designed around it.
- **SeaweedFS, not MinIO or Garage.** The MinIO community edition was archived in 2026, and Garage
  needs imperative layout and key commands that don't fit GitOps. SeaweedFS is Apache-2.0 with a
  maintained chart, and its buckets, identities and replication are all declarative.
- **One store endpoint, one value.** Loki and Tempo take
  `http://seaweedfs-s3.storage-system.svc.cluster.local:8333` from their values files. Pointing them at
  an off-cluster S3 later is that value plus a key change, nothing else: the storage choice is
  isolated, the same trick as the single `lab-ca` issuer.
- **Per-consumer, least-privilege keys.** Loki's key can touch only bucket `loki`, Tempo's only
  `tempo`. A leaked Loki key cannot read traces or, later, backups. They are generated in memory,
  sealed, and never printed ([scripts/seal-s3-secrets.sh](../scripts/seal-s3-secrets.sh)).
- **`longhorn-single` where the application already replicates.** Prometheus (two replicas), the
  SeaweedFS volume servers (two copies of every object) and Loki (replication factor 3) keep their
  own copies. On the default Longhorn class (3 copies) each byte would be stored 6 to 9 times for no
  extra safety. The data that does *not* replicate itself (Grafana, the SeaweedFS filer) stays on the
  3-replica class.
- **A Prometheus *pair*, not one.** Two independent replicas scrape the same targets and are kept on
  different nodes (hard anti-affinity), so losing a worker loses no monitoring. The trade-off, stated
  honestly: Grafana reaches them through one Service, so a graph can come from either, and
  after a restart the two differ slightly. Production answer: Thanos or Mimir for de-duplication and
  long-term storage.
- **CRDs in their own Application.** cert-manager, Traefik and the rest now ship a `ServiceMonitor`,
  and they sync *before* kube-prometheus-stack. Traefik's chart will not even *render* one unless the
  cluster already advertises the API, so the CRDs are installed first, by a chart that contains only
  CRDs (`prometheus-operator-crds`, wave 1), and the stack runs with `crds.enabled: false`. One owner
  per CRD, and a CRD upgrade path that is not tied to the stack's.
- **Logs through the API server, no `hostPath`.** Alloy tails logs with `loki.source.kubernetes`
  instead of mounting `/var/log/pods`. It needs no host access and runs under restricted Pod Security.
  The cost, extra API-server traffic, is negligible here. (Promtail, Loki's old agent, is end of life.)
- **A deliberately small label set.** Loki indexes only `namespace`, `pod`, `container`, `app`, `job`
  and `cluster`. Every distinct label combination is a separate stream; request ids or pod UIDs as
  labels are the classic way to make Loki slow. Everything else is searched in the log line.
- **Grafana: SSO for people, a sealed local admin for emergencies.** Keycloak groups map to roles
  (`grafana-admins` -> GrafanaAdmin, `grafana-editors` -> Editor, `grafana-viewers` -> Viewer) with
  `role_attribute_strict`, so someone in none of them is *refused* rather than quietly made a Viewer.
  The pod verifies Keycloak's certificate with the CA that trust-manager mounted; the client secret
  arrives as an environment variable from a Sealed Secret, never in `grafana.ini`. The admin password
  is sealed too: left to the chart it regenerates on every render, which Argo CD would see as endless
  drift.
- **Unmonitorable targets are switched off, not left red.** On kubeadm, etcd, the scheduler, the
  controller-manager and kube-proxy listen on `127.0.0.1`, which a pod cannot reach. Left on, those
  targets sit permanently down and their alerts fire forever, which trains everyone to ignore alerts.
  They are disabled with their default rules, and the fix is written down ([below](#control-plane-metrics-the-node-level-fix)).
- **A short alert list.** The stack's defaults cover generic Kubernetes failures. `platform-alerts`
  adds four that only this platform can know: a certificate not Ready, a certificate within 14 days of
  expiry, an Argo CD application Degraded, and fewer than 3 healthy `keycloak-db` instances (written
  so that losing *all* of them also fires: `sum()` of nothing is nothing, hence `or vector(0)`).
- **Alerts have a pipeline, even without a destination.** Alertmanager runs as a pair with a
  `Watchdog` alert that always fires; if the pair or Prometheus dies, that alert disappears, which is
  what a dead-man's switch is for. A switch only works if something *outside* watches for the silence:
  the `heartbeat` receiver sends `Watchdog` about every 3 minutes to a check at an external service,
  which alerts a person when the pings stop (`scripts/seal-heartbeat.sh` seals the ping URL; see the
  roadmap for what is still to do by hand).

### Capacity

Measured on the live cluster (Longhorn, read-only): 776 GiB raw across the four workers, 153 GiB
already scheduled to volumes, and a 25% reserve per disk. About **429 GiB** is still schedulable.

| Consumer | Volumes | Longhorn replicas | Raw GiB |
|---|---|---|---|
| Prometheus | 2 x 30 | 1 | 60 |
| Alertmanager | 2 x 1 | 1 | 2 |
| Grafana | 1 x 2 | 3 | 6 |
| SeaweedFS masters | 3 x 2 | 1 | 6 |
| SeaweedFS volume servers | 3 x 40 | 1 | 120 |
| SeaweedFS filer | 1 x 5 | 3 | 15 |
| Loki | 3 x 5 | 1 | 15 |
| Tempo | 1 x 5 | 1 | 5 |
| **Phase 3 total** | | | **229** |

Phase 2's database adds 60 GiB (3 x 10 GiB, 2 replicas). That leaves roughly **140 GiB**, about a third,
for everything after. The store's usable size is what matters next: 3 x 40 GiB with every object on two
servers is **about 60 GiB**. Phase 4 will want to write Longhorn and database backups there, and
153 GiB of volumes will not fit; it will have to grow the volume servers (Longhorn can expand a PVC)
or choose which volumes to back up. Better to know now than at the restore drill.

### Order of operations

#### Before merging: seal the secrets (needs the live controller, so Phase 1 must be running)

The sealing certificate is public and Phase 1 already provides it, so the secrets can be sealed **on
this branch before it merges**. Everything then comes up healthy in one pass.

```bash
./scripts/seal-s3-secrets.sh        # the S3 identities (store, Loki, Tempo): one key per consumer
./scripts/seal-oidc-secrets.sh      # safe to re-run: keeps Phase 2's client secrets, adds Grafana's admin
./scripts/validate.sh
git add -A && git commit -m "chore(observability): seal S3 and Grafana secrets" && git push
```

The first script refuses to overwrite existing keys (`--rotate` issues new ones). The second never
changes secrets that must match the imported Keycloak realm, creates only what is missing, and
registers every sealed file it finds. Both print nothing secret.

#### Merge, then watch it converge

1. Merge Phases 1 and 2 first (this PR is stacked on them) and finish their manual steps. **Check that
   a pod resolves `lab.internal` and trusts the CA.** Grafana's login needs exactly that.
2. Merge this PR. Argo CD creates the seven Applications; all are automated. Expect a few minutes of
   restarts while things find each other Expect a few minutes of
   restarts while things find each other. The five buckets are created by a Helm hook Job that Argo
   CD runs as a PostSync hook, i.e. once everything in the `seaweedfs` Application is healthy, and
   that deletes itself on success (so `kubectl get jobs` shows nothing afterwards; use the listing
   under Verify). Until it has run, expect Loki and Tempo to complain about a missing bucket.
3. If you merged **before** sealing: the S3 gateway, Grafana, Loki and Tempo cannot start (their
   Secrets don't exist), and `seaweedfs` may sit with a sync still waiting on the gateway pods. Seal as
   above, merge, and if `seaweedfs` still shows an operation waiting, **Terminate** it in the UI and
   sync again.
4. Give yourself access: in Keycloak (realm `homelab`) your user should already be in `grafana-admins`
   (Phase 2, step 8).

### Verify

```bash
kubectl -n gitops-system get applications                        # all Synced / Healthy
kubectl get crd | grep -c monitoring.coreos.com                  # 10: the CRDs are in
kubectl -n storage-system get pods                               # masters 3/3, volume 3/3, filer, s3 x2
kubectl -n storage-system exec seaweedfs-filer-0 -- wget -qO- --header 'Accept: application/json' http://localhost:8888/buckets/
                                                                 # lists loki, tempo, velero, longhorn-backups, pg-backups
kubectl -n monitoring get pods -o wide                           # 2 prometheus + 2 alertmanager on different nodes; node-exporter on all 7
kubectl -n logging get pods -o wide                              # loki x3, gateway x2, alloy on all 7 nodes
kubectl -n tracing get pods                                      # tempo 1/1
kubectl -n monitoring get certificate grafana-lab-tls            # Ready=True
kubectl get pvc -A | grep -c longhorn-single                     # volumes landed on the single-replica class
```

**Metrics.** Prometheus has no login and is not exposed; look at it through a port-forward:

```bash
kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090 &
curl -sG localhost:9090/api/v1/query --data-urlencode 'query=count(up == 0)'          # ideally 0
curl -sG localhost:9090/api/v1/query --data-urlencode 'query=up == 0' | python3 -m json.tool | grep -E '"(job|instance)"'
```

If the down targets are `node-exporter` or `kubelet` on port 9100 or 10250, read the note in the
values file: nodes advertise their **Tailscale** address (100.x), so those scrapes cross the tailnet and a
Tailscale ACL may be blocking pod-to-node traffic. The same cause would make `kubectl top nodes` fail.

**Logs and traces.** In Grafana: Explore -> Loki -> `{namespace="identity"}` should show Keycloak lines.
`{namespace="kube-system", pod=~"kube-apiserver-.*"}` proves the control-plane nodes are covered (the
Alloy toleration). Tempo will be empty until something sends OTLP traces; that is expected.

**Alerts.** `kubectl -n monitoring port-forward svc/kube-prometheus-stack-alertmanager 9093` then
open `localhost:9093`: the **Watchdog** alert must be firing. It always does; its absence is the problem.

**Login.** Open `https://grafana.lab.internal` -> **Sign in with Keycloak**. Check *Administration ->
Users* shows you with the Grafana Admin flag. Then prove the break-glass path (the local form at the
bottom of the login page; the password is in the `grafana-admin` Secret) so you know it works before
you need it. If the Keycloak login fails with a connection or certificate error, it is the pod-to-
`keycloak.lab.internal` path from the Phase 1 verify section (DNS stanza, CA trust, access to a
`Local`-policy LoadBalancer); `kubectl -n monitoring logs deploy/kube-prometheus-stack-grafana` says which.

### Control-plane metrics: the node-level fix

Off today because they cannot work. To switch them on you need a change on the three control-plane
nodes, which is why it waits for the hardening phase:

| Component | Listens on | Change (a kubeadm extra argument) |
|---|---|---|
| etcd | `127.0.0.1:2381` | `etcd.local` -> `listen-metrics-urls=http://0.0.0.0:2381` |
| kube-scheduler | `127.0.0.1:10259` | `scheduler` -> `bind-address=0.0.0.0` |
| kube-controller-manager | `127.0.0.1:10257` | `controllerManager` -> `bind-address=0.0.0.0` |
| kube-proxy | `127.0.0.1:10249` | in the `kube-proxy` ConfigMap, `metricsBindAddress: 0.0.0.0:10249` |

Put them in the kubeadm `ClusterConfiguration` (v1beta4 takes `extraArgs` as a list of name/value pairs)
so they survive `kubeadm upgrade`, and restrict who
can reach those ports (a node firewall), because `0.0.0.0` also opens them to the LAN. Then set the four
`kube*: { enabled: true }` flags and the matching `defaultRules` back on in
`platform/kube-prometheus-stack/values.yaml`. Also tracked for then: the kubelet's self-signed serving
certificate (`serverTLSBootstrap` plus a CSR approver), after which `insecureSkipVerify` can go.

### Rollback

| Problem | Undo |
|---|---|
| Grafana login broken | Use the local admin form (its password is in `grafana-admin`); fix `auth.generic_oauth` in values, PR, sync |
| A chart misbehaves | Delete its Application and `kubectl delete namespace <ns>` (`prune: false` leaves objects behind). The others are independent. **Loki, Tempo and Alloy** only need the store and each other |
| Store full or unhealthy | Loki and Tempo buffer and retry. Shorten `retention_period` / `retention`, or grow the volume servers' PVCs (Longhorn expands them online) |
| Wrong S3 key after `--rotate` | Merge the new files, then restart Loki, Tempo and the S3 gateways (`kubectl -n <ns> rollout restart ...`): they read the Secret at start |
| Prometheus volume full | `retentionSize: 25GB` is meant to prevent it; lower it or grow the 30 GiB PVC |
| Need the CRDs gone | Don't. Deleting a CRD deletes every `ServiceMonitor` and `PrometheusRule` in the cluster. That Application has `prune: false` on purpose |

### Limits (say these out loud in an interview)

- **The store is inside the cluster.** It survives a deleted volume, a node loss and a bad upgrade; it
  does **not** survive losing the cluster or its disks. Logs and traces are acceptable to lose; for
  backups (Phase 4) a copy must eventually leave the cluster.
- **Alerts are evaluated but not delivered.** Alertmanager's default route is a `null` receiver, so you
  see them in the UI, but nothing wakes you. A real receiver (ntfy, Discord, email) needs a credential,
  which belongs in a Sealed Secret; it arrives with Argo CD notifications in the hardening phase.
- **The filer is a single point of failure** (one replica on an embedded store). Losing it stops S3
  reads and writes for the minutes it takes to reschedule; Loki and Tempo retry, and nothing is lost.
- **Grafana and Tempo are single replicas.** Grafana keeps its state in SQLite on a volume; two
  replicas would need a shared database. Tempo's single-binary mode has no replicated ingest.
- **Nothing emits traces yet**, so Tempo is deployed to prove the storage, datasource and span-metrics
  wiring, not because it is in use. Keycloak's `tracing-enabled` or the CI/CD phase's demo service is
  the first source.
- **Prometheus and Alertmanager are not exposed** (no authentication on either); port-forward or
  Grafana's Explore. Exposing them properly means an authenticating proxy in front.
- **`monitoring` has no Pod Security enforcement.** node-exporter legitimately needs the host's `/proc`,
  `/sys`, network and PID namespaces, which rules out `baseline`. The hardening phase should label the
  namespace `privileged` explicitly and keep everything else `restricted`, so that exception is visible.
- **The Alloy configuration is validated only by its chart render** (the `alloy` binary was not
  available offline). If logs don't arrive, its pod logs show a syntax or relabel error first:
  `kubectl -n logging logs ds/alloy`.
- **NetworkPolicies are still not enforced** by Flannel, so "Prometheus can scrape everything" is
  enforced by nothing but good manners until the CNI changes.
