# Phase 5: hardening and delivery (what remains, in what order, at what cost to this control plane)

Phases 1 to 3 built the platform: secrets, TLS, ingress, identity, observability. What remains is the
list a production team would call "hardening": policy, quotas, network isolation, notifications, supply
chain, scanning, audit, rotation, upgrades. On a healthy cluster you would order that list by value.
On this one you order it by **what each item asks of the control plane**, because the limit here is the
disk, not the YAML: etcd's WAL fsync is about **44 ms** (healthy is a few ms) and a cold start of three
tiny pods took control-plane IO pressure from 15% to 51% ([roadmap](roadmap.md#parked-phase-3-observability)).
So every item below is rated for the two things that hurt: **etcd writes** and **admission webhooks**.

> **Status: a design. Nothing here has been applied, measured or run against the cluster, and this
> phase adds no manifests.** The load ratings are reasoning from the roadmap's measurements, not tests.
> The native admission policies are designed separately in [docs/policy.md](policy.md) (it may not exist
> yet); nothing below depends on it. Item 3 says what to do either way. The resilience work in
> [Phase 4](phase-4-resilience.md) comes first for anything that touches the nodes: an upgrade or a
> node-level change without an etcd snapshot and a copy of the PKI is a gamble.

## How to read the ratings

| Column | Meaning |
|---|---|
| **etcd writes** | *none*; *small* (a few objects, rarely changed); *continuous* (an object written per pod, per scan or per sync). Continuous is what this disk cannot take |
| **Admission webhook** | A service that must be up for every matching API request. Built-in admission plugins and in-process CEL (native ValidatingAdmissionPolicy) are **not** webhooks. There are already several here: cert-manager, CloudNativePG (`failurePolicy: Fail`, per `platform/cnpg-operator/values.yaml`), trust-manager and the Prometheus Operator (when un-parked); MetalLB and Longhorn also ship them, as I recall from those projects, none checked on the live cluster |
| **Node-level** | Edits to `/etc/kubernetes` or the kubelet on the nodes, with component restarts |
| **IO** | Image pulls, cold starts and replica rebuilds: the Phase 3 failure mode |

## The list, rated

| # | Item | Interview value | etcd writes | Admission webhook | Other load or risk | Do now? |
|---|---|---|---|---|---|---|
| 1 | CI/CD supply-chain checks | High | none | none | None on the cluster (GitHub minutes) | **Yes**, all of it |
| 2 | Image scanning | Medium to high | none (CI side) | none | None on the cluster | **Yes**, in CI |
| 3 | Policy as code (Pod Security, native VAP, CI rules) | High | small | none for PSA and VAP; **yes** for Kyverno or Gatekeeper | A wrong Deny rule blocks syncs | **Yes**, warn first |
| 4 | Argo CD notifications | High for the effort | small | none | Egress to one push or chat service | **Yes** |
| 5 | Upgrade policy | High | moderate (rescheduling churn) | none | **IO spikes**: drain, cold starts, Longhorn rebuild. Node-level | Write now; run after Phase 4 steps 1 to 3, one node first |
| 6 | Quotas and limits | Medium | small | none (built-in plugins) | A too-tight quota blocks a sync | `app-*` yes, platform later |
| 7 | Secrets rotation | High | small | none | Consumer restarts | Runbook and one drill now |
| 8 | Audit logging, and the node-level batch | High as a concept, medium in practice | none for audit; a one-time burst for encryption at rest | none | **Node-level.** Extra append IO on the etcd disk; three apiserver restarts | Design now; **apply after SSD** |
| 9 | NetworkPolicy and an enforcing CNI | High | small (Canal); continuous (Cilium) | none | **CNI rollout is a cold start on 7 nodes; a wrong policy is an outage** | A canary test and a rehearsal now; **the change after SSD** |
| 10 | Kyverno, in-cluster scanners, runtime security | Medium | continuous | **yes** | Privileged DaemonSets, big objects | **Parked on purpose** |

## Recommended order

0. **Hardware, then Phase 4 steps 1 to 3.** An SSD or NVMe for the control-plane disks, separate from the
   workers and Longhorn, unlocks Phase 3 and everything marked "after SSD" here. Nothing in this phase is
   worth as much. Before any node-level change or upgrade: the sealing key and PKI exported, an etcd
   snapshot taken that day, `kubeadm certs check-expiration` read.
1. **Supply-chain checks in CI (item 1).** Free for the cluster, and protects every PR that follows.
2. **Image scanning in CI (item 2).** Same runner, same cost.
3. **Policy as code (item 3).** Pod Security labels, then native VAP in warn mode, then the same rules in
   CI.
4. **Argo CD notifications (item 4).** While Phase 3 is parked this is the only alert path that can
   exist, and it needs neither Prometheus, Loki nor S3.
5. **Upgrade policy (item 5).** Written now; executed after Phase 4's snapshot, one worker as a trial to
   measure the IO cost before the rest. It does not depend on items 1 to 4: reorder it earlier if the
   unpatched nodes worry you more than the risk of the roll-out.
6. **Quotas on `app-*`, plus PriorityClasses (item 6).** Platform namespaces wait for measured usage.
7. **Secrets rotation (item 7).** Runbook and one rotation that does not need Phase 3.
8. **Audit logging, with the other node-level changes in one batch (item 8).** After SSD.
9. **Enforcing CNI and NetworkPolicy (item 9).** Last, because it is the only item that can take the
   whole network down. The canary test and the rehearsal on the Mac can start much earlier.
10. **The parked tools**, only for a stated need, after SSD.

The ordering rule: ascending load on etcd and the disk, then value; changes that restart the apiserver
are batched into one window; the CNI goes last.

---

## 1. CI/CD supply-chain checks

**What and why.** Merge rights are deploy rights: Argo CD applies whatever reaches `main`
([security.md](security.md)). So the PR gate is the cheapest admission control available. It runs on
GitHub and costs the cluster nothing.

**What exists:** `validate.sh` (every kustomization builds, no `:latest`, no plaintext Secret, credential
patterns), `render-charts.sh` with kubeconform pinned by version **and** sha256, gitleaks over history,
`permissions: contents: read`, every Helm chart at an exact version.

**What is missing:**

- **Actions pinned by tag**, not commit: `actions/checkout@v4`, `gitleaks/gitleaks-action@v2`. Tags move.
  The workflow already does it properly for kubeconform; do the same here and let Renovate (or Dependabot)
  bump the SHAs.
- **Automated bumps** (the roadmap's Renovate item) for chart versions, image digests (CloudNativePG's is
  already digest-pinned) and Actions: one bump per PR so each diff is reviewable, with `render-charts.sh`
  as the test.
- **Policy over rendered output**, not only `:latest`: every container has resources and a security
  context with `runAsNonRoot`, no `privileged`, no `hostPath` outside an allow-list, images pinned by
  digest or at least an exact tag, no `LoadBalancer` address outside `10.10.10.200-220`. The same rules
  as item 3, evaluated before merge instead of at admission.
- **Branch protection**: `main` requires the `validate`, `charts` and `secrets` checks, no force-push
  (roadmap Phase 0, item 3). A GitHub setting the repo cannot show; check it. The workflow's header still
  says "not yet run on GitHub", which twelve merged PRs suggest is stale: confirm the checks are
  *required*, not advisory.
- **Provenance for images this owner builds** (in the CI repo, to GHCR): SBOM, build provenance, a keyless
  signature, verified in that pipeline and in the tag-bump PR check here. Verifying a signature at
  *admission* needs a webhook, so it waits (item 10).

**Value (interview):** "The PR gate is my admission controller, and it costs the cluster zero."
**Load:** none. **Risk:** a new check that blocks merges. Introduce each as report-only for a week first.
**Now:** all of it. **Wait:** signature verification at admission.
**Say out loud:** on a one-person repo "required review" is a click-through. Required status checks and
no force-push are the real controls.

## 2. Image scanning

**What and why.** Know which images carry known CVEs, and how big the replace-unmaintained-images work
(roadmap Phase 3) really is.

**Plan:** a weekly scheduled workflow builds the image list from the rendered manifests (kustomize plus
`helm template`, the way `render-charts.sh` already does), scans on the runner with Trivy or Grype (pinned
by commit SHA), and writes a job summary or a single issue. **Report-only** for third-party images (the
upstream owns the fix); fail a PR only for an image this owner builds, with a fixable CRITICAL (none yet).
The first findings were `bitnami/redis:latest` and `bitnamilegacy/rabbitmq` (both left with
`studyapps` on 2026-12-09; see security.md). The scanner turns a hunch into a list.

**Triage rule to state in an interview:** a CVE count is noise until it is *exploitable, fixable and
reachable*. An unreviewed report trains everyone to ignore reports, the same reason the platform alert
list is kept short.

**Why not inside the cluster.** Scanner operators scan with Jobs that pull every image (cold-start IO)
and store a report object per workload in etcd, rewritten on every rescan, and those objects are large.
As I understand it, not measured here. That is *continuous etcd writes* on the disk that fell over, so it
is parked (item 10).

**Value:** medium to high, and easy to demo. **Load:** none (CI). **Now:** all of it.

## 3. Policy as code

Four layers, in increasing cost. Do the first three.

**(a) Pod Security Admission completion.** Built into the apiserver, no webhook, label-only. Today:
`app-*` enforce `baseline` and warn/audit `restricted`; `identity` the same; `cnpg-system` `restricted`.
Gaps: `monitoring` has no label (node-exporter needs the host's namespaces, and Phase 3 says to label it
`privileged` explicitly), and the other platform namespaces are unlabelled *by design* because Longhorn,
MetalLB and Tailscale need privileges. Label them `privileged` **explicitly**, so the exception is
written in git instead of implied by an absence, and everything else can move toward `restricted`.
Before tightening any namespace, `kubectl label --dry-run=server --overwrite ns <ns>
pod-security.kubernetes.io/enforce=restricted` prints which running pods would violate it (read-only). A
label change only affects pods created afterwards; running pods are not evicted.

**(b) Native ValidatingAdmissionPolicy**, designed in [docs/policy.md](policy.md). Why it fits this
cluster: CEL is evaluated **inside** the apiserver, so there is no webhook, no pod that can crash or be
evicted, nothing that must be Ready at 03:00. A policy and its binding are a few small objects. Roll out
with `Warn` and `Audit` actions, scoped to `app-*` first, then switch to `Deny`. Confirm the cluster
serves it (it has been GA since Kubernetes 1.30, as I recall; `kubectl api-resources | grep -i
validatingadmissionpolic` is read-only). Caveat: a warning is shown to the *requester*, Argo CD may not
surface it, and audit annotations only land in the API audit log, which does not exist yet (item 8). Until
then warn-mode feedback is thin: test candidate manifests with `kubectl apply --dry-run=server` against the
live API.

**(c) The same rules in CI** (item 1), so most violations never reach the cluster.

**(d) Kyverno or Gatekeeper: not now.** Both are admission *webhooks*. With `failurePolicy: Fail`, an
outage of the policy pods blocks every matching request, and on a cluster whose controllers have
crash-looped, "creating a pod depends on another pod being up" is a deadlock waiting to happen. With
`Ignore` the policy silently stops. Kyverno's report controllers also write policy report objects per
resource (as I understand it, not measured here): more etcd traffic. What they add that native policy does
not: mutation (default security contexts), image signature verification, generate and cleanup rules.
Revisit after SSD, if a concrete need exists. The webhook surface is already large enough.

**Update 2026-12-12: asked for by name, then synced.** The install is the small one that answers the paragraph
above: one controller, no report objects, every policy fails open, and an alert for the silent case. What it does, what it
cannot do and what was not checked: [policy.md](policy.md#kyverno-alongside-the-native-policies-synced-2026-12-12).

**Value:** high (policy as code, admission control, the webhook-versus-in-process trade-off).
**etcd:** small. **Webhook:** none for (a) to (c). **Now:** (a), (b) in warn mode, (c). **Wait:** (d).

## 4. Argo CD notifications

> **Status 2026-12-11: done, in a different shape.** Slack through a generic webhook service, templates and triggers in
> `platform/argocd-config/notifications/`, the URL in a SealedSecret. It also announces successful deploys
> (`on-deployed`), which the advice below tells you not to do: the reasoning and the way back are in
> [roadmap.md](roadmap.md) (item 3). One more thing the text below did not know: the controller logs the whole
> webhook URL on every send.

**What and why.** Argo CD ships a notifications controller (check that the `argocd-notifications-controller`
Deployment exists in `gitops-system`: the install here was done by hand). Triggers: sync failed, health
degraded, an operation running too long. A destination (ntfy, Discord, Slack or email) and its credential.
A bare ntfy topic or a webhook URL on a public server **is** the credential, so it goes in a SealedSecret,
never in git or in a ConfigMap. Subscribe centrally with default subscriptions in
`argocd-notifications-cm` instead of annotating every Application.

**Why now.** Phase 3 is parked, so Alertmanager is not running and nothing wakes you. This is the one alert
path that can exist today, and it covers the one failure that matters to a GitOps repo: the sync.

**Pattern.** The same as `argocd-config` (Server-Side Apply, `DisableClientSideApplyMigration=true`),
because the install created these ConfigMaps and Secret. Phase 2's lesson applies in full: back up the
live objects before the first sync, and trust the diff over the comment.

**Load:** etcd small (the controller records what it has sent as an annotation on an Application, as I
understand it, only when state changes). No webhook. Egress to one external service; the nodes already pull
images from the internet. **Risk:** a notification storm during an upgrade or the Phase 3 un-park. Use
`oncePer`, and do not subscribe to `on-sync-succeeded`.

**Value:** high for the effort ("the cheapest observability I could buy: an alert on the thing that has to
work"). **Say out loud:** it does not tell you that Argo CD itself or a node is down. That needs an external
heartbeat, which the Watchdog alert in Phase 3 will be once it runs.
**Now:** yes. **Wait:** Alertmanager receivers (Phase 3).

## 5. Upgrade policy

**The situation.** The nodes run kubelets from v1.34.2 to v1.34.13 ([security.md](security.md)); the roadmap
lists "finish the node upgrade". Patch differences inside one minor are within Kubernetes' supported
version skew, so the exposure is **unpatched fixes**, not API breakage. v1.34 **reached end of life on 2026-10-27** (public release data from endoflife.date; confirm on
kubernetes.io/releases), and 1.34.13 was its final patch. Converging every node on 1.34.13 is therefore only a
stopgap that picks up the last fixes. The real fix is a minor upgrade, one minor at a time with kubeadm: 1.35,
then 1.36 (supported until 2027-06-28), rehearsed on a scratch cluster first.

**First, find out why the roll-out stopped.** If it stopped because the control plane was flapping,
resuming it reproduces the Phase 3 incident. `kubectl get nodes -o wide` (read-only) shows which node is
on which version.

**The policy:**

1. **Preconditions.** Phase 4 steps 1 to 3 done (snapshot taken today, PKI copied, `kubeadm certs
   check-expiration` read). Every Application Synced and Healthy, every Longhorn volume healthy,
   control-plane `avg10` calm.
2. **One kind of change at a time.** Kubernetes, CNI, Longhorn, Argo CD and charts never share a day.
3. **Order.** Control planes one at a time (`kubeadm upgrade apply` on the first, `kubeadm upgrade node` on the
   others), then workers one at a time. A control-plane upgrade restarts its etcd member: wait for etcd
   health and `/readyz` before the next. kubeadm renews its own certificates during an upgrade, which is
   how the one-year certificates stay valid.
4. **The gate between nodes is IO, not the clock.** After each node: Ready, PodDisruptionBudgets
   satisfied, Longhorn volumes healthy again (replica **rebuild** is the heavy IO on a shared HDD), control
   plane back to its baseline. Hours between nodes, not minutes. Use the roadmap's stop line.
5. **Drain traps here.** Traefik, metrics-server, cert-manager and lab-dns run ONE replica with a
   loosened PodDisruptionBudget (`maxUnavailable: 1`), so a drain does not block on them but does restart them (seconds of front-door or
   DNS outage, and Keycloak sign-in is down while its single pod moves). The Keycloak database is a single instance with `enablePDB: false`, so
   draining its node does not block but restarts it (no replica to promote), and Keycloak sign-in is down until it is back.
6. **After every node, re-check what an upgrade can overwrite**, all recorded elsewhere in this repo: the etcd
   tuning (heartbeat 500 ms, election timeout 5000 ms: in `kubeadm-config` and the etcd manifest), the
   CoreDNS `lab.internal` stanza (Phase 1 step 4), and the kube-proxy and flannel configuration.
7. **Applications and charts.** Renovate PRs one at a time, `render-charts.sh` as the test, read the Argo
   diff, then sync. Charts that own CRDs stay separate (`prometheus-operator-crds`, trust-manager with
   `keep: true`). Known traps in this repo: Argo CD 3.3 renames `DisableClientSideApplyMigration` to
   `ClientSideApplyMigration=false` (noted in `argocd-config.yaml`); a newer MetalLB changes the annotation
   prefix Traefik and `lab-dns` use today (`metallb.universe.tf/`); the Longhorn chart's pre-upgrade
   checker is **disabled** in `platform/longhorn/values.yaml` (`preUpgradeChecker.jobEnabled: false`), so
   check "all volumes healthy" by hand before any Longhorn upgrade.
8. **Cadence.** Patch releases about monthly after a week of soak; one minor at a time, never skipping,
   once its first patches are out.
9. **Rollback.** kubeadm backs up the static-pod manifests (and the etcd data) before changing them and
   rolls back a failed apply; check the path on your version. Past that, the rollback is the etcd snapshot
   from step 1, which is why that step is not optional.

**Value:** high ("how do you patch a cluster safely" is the most common operations question).
**Load:** the worst IO of any item, plus rescheduling churn on etcd. **Node-level:** yes.
**Now:** write the policy down and do the read-only checks. Upgrade one worker as a measured trial after
Phase 4's snapshot. **Wait:** the rest, ideally for SSD. If the cluster cannot take a one-node-at-a-time
upgrade without flapping, that is a finding about the hardware, not a failure of the procedure.

## 6. Quotas and limits

**What and why.** `ResourceQuota` caps a namespace; `LimitRange` sets per-container defaults and bounds.
Neither can limit **disk IO**, the scarce resource here, so be honest about what they do protect:
CPU and memory overcommit (a runaway pod OOM-killing a worker), **PVC count and capacity** (about
429 GiB schedulable at the Phase 3 measurement, with a 25% reserve per disk), and **pod count**, which
bounds how many pods one mistaken scale-up can create, and therefore how big a cold-start storm can get.

**Ownership.** The `workloads` AppProject forbids apps from creating quotas or limit ranges; the platform
owns them. Where they live (beside the namespaces, or a new platform directory) is a decision for the PR.

**Rollout.**
- `app-dev`, `app-staging`, `app-prod` are empty today: quota there costs nothing and risks nothing. Cover
  pods, CPU and memory requests and limits, and `requests.storage` (a per-StorageClass form exists).
- Platform namespaces wait until you have measured usage (`kubectl top` works through metrics-server). A
  quota makes every pod need requests and limits, and operator-created pods (CloudNativePG, Keycloak) must
  still fit mid-rollout. Use pod-count and storage caps there, or nothing.
- **PriorityClasses**: give Traefik, `lab-dns` and the Keycloak database a higher priority than anything
  batch-like, so pressure evicts the right pods. A few cluster-scoped objects.

**Load:** etcd small (a few objects; the quota controller updates `status.used` when pods change). No
webhook: both are built-in admission plugins. **Risk:** a too-tight quota shows up as "exceeded quota" in
an Argo CD sync. **Value:** medium (noisy neighbours, guardrails). **Now:** `app-*` and PriorityClasses.
**Wait:** platform namespaces, ephemeral-storage limits.

## 7. Secrets rotation

**What and why.** Sealed Secrets protects secrets **at rest in git**. It says nothing about how often they
change. A real answer to "how do you rotate a secret" is a table and a drill, not a tool.

One property of this repo helps: the sealing scripts generate each value in memory, seal it and print
nothing, so rotation is **regenerate and reseal**, never read-and-edit. One property hurts: the repo is
public, so old ciphertext is permanent. A leaked sealing key means rotating every secret *value*.

| Secret | Where | How it rotates | Suggested interval | State |
|---|---|---|---|---|
| Sealing key | `security-system` | Controller renews its key every 30 days and keeps the old ones. That rotates the *key*, not the secrets already sealed | Automatic, first around 2027-01-04. Re-export (Phase 4) | Live |
| S3 identities (store, Longhorn) | SealedSecrets in `seaweedfs/extras` | `scripts/seal-s3-secrets.sh --rotate`, merge, sync `seaweedfs`, restart the consumers | 90 days | **Live** (store synced 2026-12-10) |
| OIDC client secrets (Argo CD, Grafana) | SealedSecret **and** the Keycloak client | Regenerate in Keycloak, reseal the consumer. The realm import only creates, so it is not re-read; `seal-oidc-secrets.sh` deliberately keeps existing values | 180 days | Argo CD live, Grafana parked |
| Grafana admin | SealedSecret | Reseal | 180 days | Parked |
| Keycloak database password | `keycloak-db-app` (generated by CloudNativePG) | The operator's documented procedure (check its docs); Keycloak restarts | Yearly | Live |
| Argo CD local `admin` and session key | `argocd-secret`, not in git | Change the password; rotating `server.secretkey` logs everyone out. Prove the break-glass path afterwards | Yearly | Live |
| Tailscale operator OAuth | `operator-oauth` in `tailscale`, not in git | New client in the Tailscale console, replace the Secret, restart the operator | Yearly | Live. The `Connector` has no key to rotate |
| Keycloak temporary admin | Deleted after first login (Phase 2 step 7) | Verify it is gone | Once | Unverified |
| Private CA root | `lab-ca-root` | A 10-year certificate re-signed with the **same** key (`rotationPolicy: Never`), so devices keep trusting it. Plan the renewal window for about December 2034. A real key rotation means re-trusting everywhere | 10 years | Live |
| Leaf certificates | cert-manager | Automatic | Automatic | Live |
| kubeadm certificates | Control-plane nodes | `kubeadm upgrade` or `kubeadm certs renew` | **One year** | Check expiry now |
| GitHub token for `gitops.py` | Your environment | Fine-grained, repo-scoped, with an expiry | 90 days | Yours |

**Drill that needs no Phase 3:** rotate the Argo CD OIDC client secret. Regenerate it in Keycloak, reseal
the consumer, sync, then prove the new secret logs you in, the old one is refused, and the local `admin`
break-glass path still works. That exercises the whole loop on something live.

**Load:** etcd small; no webhook; a consumer restart per rotation. **Value:** high (secrets lifecycle is a
standard question, and "encrypted in git is not the same as rotated" is a good answer). **Now:** the
runbook above, the calendar, the one drill. **Wait:** S3 and Grafana rotations (both components removed on 2026-12-09). An external
secrets manager (Vault, External Secrets Operator) adds stateful workloads and webhooks; Sealed Secrets
fits a single cluster ([security.md](security.md)).

## 8. Audit logging and the node-level batch

**What and why.** The API server's audit log records who did what, and when. With the Tailscale proxy in
`auth` mode the caller is impersonated, so an entry can carry both the proxy and the person's Tailscale
groups (as I understand the audit event fields). It is also what makes the *audit* half of item 3 useful.
Keycloak already audits logins and admin changes (`eventsEnabled` in the realm), so this covers the
cluster API.

**How (kubeadm).** An audit policy file on each control plane plus apiserver flags (`--audit-policy-file`,
`--audit-log-path`, and the age, backup and size limits) through the kubeadm `ClusterConfiguration`
(`apiServer.extraArgs`, a list of name and value pairs in v1beta4, plus `extraVolumes` for the file and the
log directory), so the change survives `kubeadm upgrade`. Option: `--audit-log-path=-` writes to stdout and
lands in the apiserver pod's container log, which a log collector could tail (Alloy was removed on 2026-12-09; its design avoided
`hostPath`); the kubelet then rotates it.

**Policy design.** `Metadata` for Secrets, ConfigMaps and tokens (never log secret bodies);
`RequestResponse` only for RBAC and admission configuration; `None` for the noise (reads and watches by
system components, leases, endpoints, node-status updates, health checks) and `omitStages:
RequestReceived`. Without that, a busy control plane writes a lot.

**Load, honestly.** Not etcd, but extra append-only writes on the **same HDD as etcd**, proportional to the
request rate (as I understand it the file backend does not fsync per event; not measured), plus **three
apiserver restarts**, and the apiservers were restarting in the Phase 3 incident. Bound the disk with the
size and backup limits. Node-level.

**The batch.** Each of these needs a control-plane component restarted. Do them in **one window, one control
plane at a time**, not as four separate incidents, and only after SSD:

- Audit logging (above).
- **Encryption at rest for Secrets** (an `EncryptionConfiguration`). Existing Secrets are rewritten once;
  count them first and do it a namespace at a time, because each rewrite is an etcd write at the current
  fsync cost. The key lives on the control-plane nodes: it **joins the Phase 4 backup set**, or an etcd
  snapshot becomes unreadable. It protects snapshots and disks, not against someone with API access.
- The control-plane metrics bind addresses (the table in
  [Phase 3](phase-3-observability.md#control-plane-metrics-the-node-level-fix)).
- Kubelet `serverTLSBootstrap` plus a CSR approver, which retires `--kubelet-insecure-tls` (metrics-server)
  and `insecureSkipVerify` (the kubelet ServiceMonitor).

**Value:** high as a concept (forensics, accountability), medium in practice for one admin.
**Now:** write the audit policy as a reviewed file; run the read-only check of whether the apiserver
already sets any audit or encryption flag (`kubectl -n kube-system get pod kube-apiserver-<cp> -o yaml` and
look for them): the repo cannot tell. **Wait:** applying any of it, for SSD.

## 9. NetworkPolicy and an enforcing CNI

**What and why.** The CNI is flannel, which does not enforce NetworkPolicy. The policies that exist in
`gitops-system`, and the operator's own policy for Keycloak, do nothing, and Phase 3's
"Prometheus can scrape everything" is "enforced by good manners". An unenforced security control is not a
control, and the sharpest version of that story is that it was found by reading, not by testing.

**Do first, today: prove it.** A **canary test** turns "probably not enforced" into a measured fact for
almost no cost: a scratch namespace, one pod serving HTTP (a small pinned image, e.g. busybox `httpd`), a
NetworkPolicy that selects all pods and allows no ingress, and a second pod that tries to fetch from it
with a short timeout. If the fetch **succeeds**, nothing is enforced (the expected result today). Delete
the namespace after. Two small pods on a calm cluster; run it, and every later change, the same way.

**The choice.**

| Option | Change to the data path | etcd | Verdict |
|---|---|---|---|
| **Canal**: keep flannel for networking, add Calico for policy only | Smallest: the overlay and addressing stay | Small (as I understand it, policy-only mode does no IP allocation objects) | **Recommended** if the goal is enforced policy |
| Calico or Cilium as the full CNI | Every pod's networking changes | Cilium writes endpoint and identity objects per pod: continuous | Only on a rebuild |

The overlay runs on the LAN while the nodes advertise their Tailscale address as `InternalIP`; flannel uses
the `vxlan` backend and detects its interface itself, which matters for any CNI change. Unknown until rehearsed: whether pods that already exist are
policed immediately or only after a restart.

**Rehearse on the Mac, not on a Proxmox VM.** A kind cluster on the laptop (default CNI disabled, the
chosen CNI installed) costs the fragile host nothing; another VM would load the same HDD. Build the
allow-lists there for the flows that exist today:

- DNS to CoreDNS and `lab-dns`; Traefik to every backend; Argo CD's components to each other.
- Pods to `keycloak.lab.internal` through the LoadBalancer address (`externalTrafficPolicy: Local`), which
  is a pod-to-LoadBalancer path a naive deny-all breaks.
- Prometheus scraping nodes by their addresses; kubelet probes from the host; operators to the API server.
- CloudNativePG instances to each other (5432 and its status port); Longhorn's manager and instance-manager
  traffic. Host-network pods (the MetalLB speaker, node-exporter) are outside NetworkPolicy anyway.

**Authoring order.** Write policies in git only once enforcement exists, and apply **default-deny one
namespace at a time**: `app-*` (empty), then `identity`, then the rest. Authoring them earlier is harmless
but untestable, and they would all switch on at once the day the CNI changes.

**Load:** a CNI install is image pulls and DaemonSet rollouts on seven nodes (a cold start, the Phase 3
failure mode). A wrong policy is an outage. No webhook. **Value:** high (zero trust, default-deny, and the
honest story above). **Now:** the canary test, the rehearsal, drafting the flow table. **Wait:** the CNI
change and every default-deny, until SSD and after items 3, 4 and 5 are done.

## 10. Parked on purpose

| Tool | What it would give | Why it waits |
|---|---|---|
| ~~Kyverno~~, Gatekeeper | Mutation, image-signature verification, generate rules | **Kyverno synced 2026-12-12** (item 3, policy.md). Gatekeeper still parked |
| In-cluster scanners | A live CVE view | Image-pulling Jobs and large reports in etcd (item 2) |
| Runtime security (Falco, Tetragon) | Detection of odd behaviour | Privileged DaemonSets and eBPF on a loaded control plane |
| ~~Vault~~, External Secrets Operator | Central secrets, automatic rotation | **Vault synced 2026-12-12, sealed and not yet initialised** ([security.md](security.md#5-vault)): one pod, no injector, sealed after every restart. The operator that would make something USE it is still parked |
| ~~Service mesh~~ | mTLS between pods | **Linkerd synced 2026-12-12, section 10a.** In one demo namespace only; the namespaces that would benefit cannot join yet |

Each needs a stated problem it solves that nothing above solves, and the SSD.

## 10a. Service mesh: Linkerd (synced 2026-12-12, demo namespace only)

The table above parked a mesh for good reasons (a proxy on every pod, on this disk). It was then asked for by name,
for what a mesh actually gives: **mTLS, service identity and authorization.** So it is declared, in a form that costs
nothing until a namespace opts in. `platform/linkerd` and the three Applications `linkerd-crds`, `linkerd` and
`linkerd-demo` (all manual) are synced and healthy. What was measured and what was not is in "What the first sync
showed" below.

**What it gives, one line each.** *mTLS*: every connection between two meshed pods is mutually authenticated and
encrypted by the proxies, with no change to the application. *Identity*: each meshed pod gets a 24 hour certificate
named after its ServiceAccount (`<sa>.<namespace>.serviceaccount.identity.linkerd.cluster.local`), which no other pod
can claim. *Authorization*: `Server`, `MeshTLSAuthentication` and `AuthorizationPolicy` objects say which identities
may call which port. `platform/linkerd/demo` shows it with three clients on one server: one allowed by identity (200),
one with a valid identity that is not in the policy (403), one with no proxy at all (refused).

**The decisions, and why.**
- **A trust chain that cert-manager owns, separate from the lab CA.** The lab CA root is the one on your devices;
  whatever signs mesh identities can mint any pod's identity, so the two must not share a key. A dedicated root (10
  years, key kept on renewal) signs an identity issuer that is **re-issued every 48 hours with a new key**. A chain made
  by hand (the `step` commands in Linkerd's docs) expires and has to be rotated by hand; here cert-manager and
  trust-manager, already installed, do it. Replacing the *root's* key is still manual and restarts every meshed pod.
- **Edge releases only.** Since 2024 the project publishes no open-source stable; the pin (`2026.12.1` = edge-26.12.1) is a
  week old on purpose. Said plainly in an interview: this is what the project's own CI runs, and the vendor's supported
  distribution is a paid product that is not used here.
- **Webhooks fail open and carry cert-manager certificates.** `webhookFailurePolicy: Ignore` is the opposite of the
  ingress-nginx webhook that took every Ingress write down with it. The chart's own generated webhook certificates
  change on every render, so Argo CD would never settle; `externalSecret` plus `injectCaFrom` hand that to cert-manager.
- **One replica of each of three Deployments, not the HA profile.** One host, one disk. While a control-plane pod restarts, new
  pods start without a proxy (fail open) and proxies cannot renew (they have hours of slack).
- **Default inbound policy stays `all-unauthenticated` cluster-wide.** A stricter default would break every meshed pod that
  is called by an unmeshed client; Traefik is the first. A namespace tightens itself with
  `config.linkerd.io/default-inbound-policy` when it joins, as `mesh-demo` does with `deny`.

**The limit that matters most: the namespaces that would benefit cannot join yet.** Each meshed pod gets an init
container with `NET_ADMIN` and `NET_RAW` to set the traffic redirect, and Pod Security level `baseline` forbids
exactly that. `app-dev`, `app-staging`, `app-prod`, `artifacts`, `ci`, `identity` and `sonarqube` are labelled
`baseline`. The fix is Linkerd's CNI plugin, a DaemonSet that edits the CNI config on all 7 nodes. It sits in the same
class of risk as item 9 (a node-level network change) and is a separate, gated step; nothing here depends on it, and
it is not in this change. Until then the mesh runs in the demo namespace only.

**Not included, on purpose.** `linkerd-viz` (a web UI and a Prometheus of its own: the rule is a homepage tile for every
UI, and it would be a second metrics store), multicluster, the CNI plugin, and the Gateway API CRDs. Metrics from the proxies
are not scraped yet.

**What the first sync showed (2026-12-12).** Order: trust chain only (five certificates Ready), the 10 CRDs, everything
that is not a Deployment, the three Deployments one at a time, the three webhook configurations last, then the demo.
Each stage waited for `/readyz` and disk wait to settle and was watched under the stop line, which never tripped.
- **One bug, found by the first start.** The `policy` container of `linkerd-destination` crash-looped with `failed to
  read TLS key: could not load private key`: cert-manager writes ECDSA keys as SEC1 (`BEGIN EC PRIVATE KEY`), the Rust
  policy controller wants PKCS8. Linkerd's own page on webhook credentials sets `encoding: PKCS8` on that one
  certificate (the Go webhooks take either). Fixed in #98; the existing Secret was not re-issued by the change and was
  deleted once to come back as `BEGIN PRIVATE KEY`.
- **The demo does what it says, by identity.** `allowed-client` gets 200. `denied-client`, a valid mesh identity that is
  not in the policy, gets 403, and the echo proxy's log names who it authenticated
  (`denied-client.mesh-demo.serviceaccount.identity.linkerd.cluster.local`). `unmeshed-client` gets 403 too, logged as
  `client.tls=None(NoClientHello)`: no identity, no entry.
- **Cost, from `kubectl top`:** the three control-plane pods together about 11m CPU and 70Mi; each meshed pod's proxy
  about 2m CPU and 2 to 3Mi. Webhooks fail open; a server-side dry-run pod create took 0.3 to 0.7 s (three tries).
- **Cost to the control plane:** the etcd 99th percentile seen from the API servers (calm baseline 0.98 to 1.0 s, right at
  the alert's 1 s threshold) rose to 2 to 4.7 s during the last three stages (new pods, image pulls, webhooks).
  `ControlPlaneEtcdRequestsSlow` fired on two API servers and was pending on the third; it was back at baseline within
  ten minutes. That is the cost of starting pods on a shared disk, not of Linkerd as such.
- **An alert I got wrong, now fixed:** `CertificateExpiringSoon` (under 14 days) would fire for the 48 hour identity
  issuer for its whole life. It is excluded there and has its own rule, `LinkerdIdentityIssuerNotRenewing` (under 12
  hours left; it renews with 25 hours left). Live once the `kube-prometheus-stack` extras are synced.
- **Not verified:** the first issuer renewal (2026-12-13 01:15:30 UTC; check that `linkerd-identity` picks up the new
  issuer without a restart), meshed pods while the control plane is down, the proxies' metrics (not scraped), root rotation.

## Carried over from earlier phases

- **Kubelet `serverTLSBootstrap`, control-plane metrics bind addresses:** in item 8's batch.
- **Disabling Argo CD's local `admin`:** only when SSO is proven *and* a second recovery path exists. The
  local account is the deliberate break-glass ([Phase 2](phase-2-identity.md)).
- **Retire `ingress-nginx` and its Tailscale proxy; adopt the hand-applied workloads into git:** roadmap
  items, also in [Phase 4](phase-4-resilience.md).
- **`autoApprovers` for `tag:k8s`** in the tailnet policy (the repo does not manage it; security.md,
  "left for you").
- **The trust-manager crash loop** listed as open in the roadmap, not yet investigated.

## Verify

| Item | Proof it works |
|---|---|
| 1 | A PR adding an unpinned action, a container without limits or `image: x:latest` **fails** the gate. Negative tests, on a throwaway branch |
| 2 | The weekly report lists the two known unmaintained images |
| 3 | `kubectl apply --dry-run=server` of a violating pod in `app-dev` is warned, then denied; `kubectl label --dry-run=server` shows no surprise violations |
| 4 | Break a throwaway Application on purpose (a bad path), receive the message, fix it |
| 5 | After each node: versions listed, `kubeadm certs check-expiration`, the etcd flags and the CoreDNS stanza present, all Applications Healthy, `avg10` at baseline |
| 6 | `kubectl describe quota` in `app-dev`; exceeding it is refused with "exceeded quota" |
| 7 | After a rotation the new secret works and the old is refused |
| 8 | Delete a ConfigMap in a scratch namespace and find the event with the caller's identity; confirm Secret bodies are not logged |
| 9 | The canary: deny-all blocks the fetch, an allow rule restores it; then each namespace's flows |

## Rollback

| Problem | Undo |
|---|---|
| A new CI check is too noisy | Make it report-only, fix the rule, re-enable |
| A VAP binding or PSA label breaks syncs | Change the binding's actions to `Warn` and `Audit`, or delete the binding (a policy without a binding does nothing); remove the PSA label |
| A notification storm | Remove the default subscription from the ConfigMap |
| A quota blocks a sync | Delete the quota in git; the self-heal would recreate a hand-deleted one |
| Audit or encryption config breaks an apiserver | Restore the previous static-pod manifest on that node (kubeadm keeps a copy), one node at a time. **Never lose the encryption key** |
| A default-deny breaks a namespace | `kubectl delete networkpolicy` in that namespace restores traffic at once. The CNI itself is the hard one to undo: that is why it is rehearsed first |
| An upgrade goes wrong | Item 5, step 9: the Phase 4 etcd snapshot |

## Limits (say these out loud in an interview)

- **Nothing here was applied or measured.** The load ratings are reasoning from the roadmap's measurements
  (44 ms fsync, 15% to 51%), not tests. The first real data point per item replaces the guess.
- **Hardening on one host does not change the failure domain.** That is [Phase 4](phase-4-resilience.md).
- **Without enforcing CNI, "isolation" is documentation.** The canary test is what makes it a fact.
- **Policy without audit logging is advisory**, and audit logging waits for the SSD.
- **Native admission policy cannot mutate or verify image signatures.** The supply chain is trusted by
  pinned versions, not by provenance, until a webhook is acceptable.
- **A solo repo has no second reviewer.** Required checks and no force-push are the controls; review rules
  are ceremony until there is a second person.
- **CI is GitHub**, a dependency of its own.
- **Checked on 2026-12-05:** branch protection on `main` is off. The apiserver on cp1 has no audit or
  `--encryption-provider-config` flags. Kubernetes 1.34 is past end of life. The notifications controller
  runs. Flannel uses the `vxlan` backend with no `--iface` flag, so it picks the default-route interface, not
  the Tailscale one. Admission webhooks on the live cluster: cert-manager, CNPG, Longhorn, MetalLB,
  trust-manager, ingress-nginx and kube-prometheus-stack (the last has no backend while Phase 3 is parked).
  **Still unverified:** whether pods that already exist are policed at once by a new CNI.
