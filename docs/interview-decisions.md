# Interview guide, part 2: decisions and what went wrong

Part of the [interview guide](interview-guide.md), which defines the status words (LIVE, PARKED, PLANNED,
MANUAL, UNVERIFIED). Entries are labelled D1 to D8 (decisions) and S1 to S6 (stories); the questions in
[interview-qa.md](interview-qa.md) refer to them by label.

---

## 3. Decision log

Each entry has the same shape: what I chose, what I rejected, why, what it costs, and any caveat I
should volunteer before they find it.

### D1. Public repo, scrubbed history

- **Chose:** a public GitHub repo. The local history was squashed onto the remote's single
  `Initial commit` before the first push, so an old commit that held a Tailscale auth key (already
  expired) was never uploaded. Argo CD reads the repo without any credential.
- **Rejected:** a private repo with a read-only deploy key or token in Argo CD. That works and is
  what a company would do. Public means no credential in the cluster to read the repo, and the repo is
  something I can show.
- **Why it is safe enough:** no plaintext Secret is ever committed. `validate.sh` fails if a
  kustomization renders `kind: Secret` or if tskey, private-key-block, AWS-key or GitHub-token patterns
  appear anywhere in the tree. CI also runs gitleaks over the full history. `.gitignore` blocks key
  files, kubeconfigs, `.env` and the CA export, and the one allowed `.pem` is the sealing
  controller's public certificate. The raw cluster dump from the homepage recovery is git-ignored
  and never pushed. Docs use `<tailnet>` placeholders instead of the real tailnet name.
- **Cost:** everything committed is world-readable: LAN addressing (`10.10.10.x`), hostnames,
  component versions, how the platform is built. That is a map, not a key, and the LAN is private
  (from outside it is reachable only through the tailnet). Squashing is only free before a first
  push: anything pushed once stays in clones and forks.
- **Caveat:** branch protection is **not** switched on for `main` (the GitHub API answers "Branch not
  protected", checked 2026-12-05). The `validate` workflow runs on every PR and on `main` and passed on
  the PRs merged so far, but it does not block a merge. The gate is me reading each PR and merging it
  myself. Roadmap Phase 0 item 3 is still unticked.

### D2. Sealed Secrets

- **Chose:** Sealed Secrets. `kubeseal` encrypts against the controller's public certificate, which is
  committed (`platform/sealed-secrets/pub-cert.pem`). The controller decrypts in-cluster. Scripts seal
  with `--scope strict`, so a SealedSecret only opens as that exact name in that exact namespace.
- **Rejected:** SOPS with age (files stay diffable, but Argo CD needs a plugin such as ksops or
  helm-secrets). External Secrets Operator (needs a secret store such as Vault or a password manager
  service, so another system to run). Plain Secrets in git (never). Secrets created by hand with
  `kubectl` (the cluster would no longer be rebuildable from git).
- **Why:** one cluster, public repo, the fewest moving parts. The seal scripts generate each value in
  memory, pass it by environment-variable name (never as an argument, so not in `ps` or shell
  history), write atomically, and print nothing secret.
- **Cost:** the sealing key is the crown jewel. Lose it and every SealedSecret is unrecoverable. The
  controller makes a new key every 30 days and keeps the old ones, so the backup has to be repeated
  after each renewal. Only this cluster can decrypt, and nobody can read a value back out of git.
  Sealing does not rotate the secret values.
- **Caveat:** the off-cluster backup of the sealing key is step 6 of the Phase 1 runbook. The repo
  does not record that it was done (**UNVERIFIED**). Know your answer before you are asked.

### D3. Private CA and `lab.internal`, not a real domain

- **Chose:** cert-manager builds a private CA: a self-signed bootstrap issuer signs a root CA
  certificate, and a `lab-ca` ClusterIssuer signs every service certificate. Names live under
  `lab.internal`, served by my own small DNS server. `.internal` is reserved for private use, so it can
  never collide with a real domain.
- **Rejected:** a real domain with Let's Encrypt using DNS-01 (needs a domain; I chose not to have
  one). `*.ts.net` names (they resolve to tailnet addresses that pods cannot reach, and the pod calls
  Keycloak itself).
- **Why:** the pod-to-Keycloak requirement. The name has to resolve and the certificate has to be
  trusted from a laptop and from inside a pod.
- **Details I can defend:** the root is ECDSA P-256, valid 10 years, renewed 2 years before expiry with
  `rotationPolicy: Never`, so a renewal re-signs with the same key and devices that already trust it
  keep trusting it. Leaf certificates are the ones that renew often, automatically.
- **Cost:** every device must trust the root once (a manual step on my Mac). Argo CD is told to trust it
  explicitly through `rootCA` in `oidc.config`, which `scripts/export-lab-ca.sh` fills in from the
  public certificate only. It refuses anything that is not a CA certificate or that contains private
  key material.
- **The design point to make:** the trust decision is isolated to one issuer. With a real domain I would
  delete `lab-dns` and the CA and point the issuer at Let's Encrypt. Ingresses name it with one annotation.

### D4. In-cluster S3 (SeaweedFS), and why it is not real DR

- **Chose:** an in-cluster S3 store, SeaweedFS, so Loki and Tempo have object storage. The endpoint is a
  single value in their values files, so pointing at an off-cluster S3 later is that value plus a key.
- **Rejected:** MinIO (the Phase 3 doc says the community edition was archived in 2026) and Garage
  (its layout and keys are set with imperative commands, which do not fit GitOps). SeaweedFS is
  Apache-2.0 with a maintained chart, and its buckets, identities and replication are declarative.
  Each consumer gets its own key limited to its own bucket.
- **Why not real DR:** the store lives inside the failure domain it would protect. It survives a deleted
  volume, a lost node and a bad upgrade. It does not survive losing the cluster or its disks. Because
  all seven nodes are VMs on one host, "another node" does not help against losing the host either.
  A backup copy has to leave the cluster, and ideally the host.
- **Capacity trap I found before it bit:** usable space is about 60 GiB (3 x 40 GiB, every object on two
  servers), but about 153 GiB of volumes exist. Longhorn backups would not fit without growing it.
- **Status:** the original store was **PARKED** with the rest of Phase 3 and removed on 2026-12-09. A
  lean single-node SeaweedFS came back on 2026-12-10, and it is still in-cluster, so the reasoning above
  holds. In Phase 4 so far: a nightly Longhorn backup into it, one Longhorn restore
  (2026-12-11), and Velero's first backup and restore, of `app-dev`'s objects into a scratch namespace
  (2026-12-20, objects only, [results](phase-4-resilience.md#velero-drill-objects-only-2026-12-20)). Postgres
  WAL archiving, etcd snapshots and a copy that leaves the cluster are still **PLANNED**.

### D5. Traefik replacing ingress-nginx

- **Chose:** Traefik as the single front door (one replica now with a loosened PodDisruptionBudget: it
  was two replicas with `minAvailable: 1` until memory was freed on purpose). The Tailscale Ingresses stay for the things only I reach.
- **Rejected:** staying on ingress-nginx. The Kubernetes project retired it and maintenance ended
  in March 2026 (the announcement is linked in `platform/traefik/values.yaml`), so it gets no more
  security fixes. Tailscale Ingress alone (private and simple, but its `*.ts.net` names fail the
  pod-to-Keycloak requirement). Going straight to the Gateway API: Keycloak's operator, Argo CD and
  Grafana all emit `Ingress` objects, so Ingress support had to come first. Traefik also speaks Gateway
  API, and that flag is off until a later phase.
- **Why Traefik:** maintained, serves both Ingress and Gateway API, ships Helm values I can review.
- **Cost:** 25 CRDs ship inside the chart, so the Application needs Server-Side Apply. Annotations differ
  from ingress-nginx. The repo records no comparison against other controllers, so I should not claim one.
- **Status:** the old ingress-nginx is still installed and unused. Its Service had to stop being a
  LoadBalancer before Traefik could take `10.10.10.200` (see story S3). Removing it is pending.

### D6. A `Connector` for the subnet router, not a Deployment with a key

- **Chose:** one operator-managed Tailscale `Connector` (`lan-subnet-router`, tagged `tag:k8s`) that
  advertises `10.10.10.100/32` (the control-plane endpoint, so my `kubectl` path) and `10.10.10.200/29`
  (Traefik and lab-dns). It needs no auth key, no Secret and no Deployment: the operator mints a
  short-lived key for each pod from its own OAuth client.
- **Rejected:** the original hand-applied Deployment, which held a reusable pre-approved auth key as a
  plain environment variable that `group:readonly` could read. A Deployment reading the key from a
  Secret (prepared, then dropped: it only moves a reusable credential into a Secret I would have to
  rotate every 90 days and keep out of git). Removing the secret beats guarding it.
- **Order of the cutover, which is the interesting part:** `kubectl` itself travels this route, so the
  Connector went up beside the old router, the route was approved, the old router was scaled to 0
  while I proved the route with the Connector as the only router, the old objects were deleted, and
  only then was the old key revoked. Revoking first would have stopped a restarted old pod from
  re-authenticating.
- **Cost:** route approval is a console click, because the tailnet policy file is not managed in this
  repo. `autoApprovers` for `tag:k8s` is left for me to add, and a recreated Connector would need
  re-approval until I do. It runs one replica, so it is a single point of failure for `kubectl` from
  outside the LAN. `replicas: 2` is documented. At home the LAN reaches the endpoint directly, and the
  kube-apiserver ProxyGroup (2 replicas) is a second way in.
- **Caveat:** both routes were approved on 2026-12-05 and `10.10.10.200/29` is in use (the `lab.internal`
  names reached Traefik from my Mac and Argo CD SSO login worked), but an approval is a console click
  this repo cannot show. Separately, the Proxmox host also advertises `10.10.10.100/32` in the tailnet
  and is preferred for it, and its forwarding does not work, so `kubectl` over that one route can fail
  until that advertisement is fixed or un-approved. Open, and **MANUAL**.

### D7. Admission policy: native policies or Kyverno (NOT decided yet)

There is no policy document in the repo, and nothing here is enforced by a policy engine. Say that
plainly. What exists today:

- **Pod Security Admission labels**, which are native admission: `app-*` namespaces enforce `baseline`
  and warn and audit on `restricted`. `identity` enforces `baseline`. `cnpg-system` enforces `restricted`.
  Other platform namespaces are unlabelled because Longhorn, MetalLB and Tailscale need privileged pods.
- **Argo CD AppProjects**, which constrain what an Application may deploy and where.
- **CI checks** in `validate.sh`: no `:latest`, no plain Secret, secret patterns, project allow-lists.

The roadmap lists Phase 5 as "Kyverno (or built-in ValidatingAdmissionPolicy), starting in audit mode".
If I am asked, this is how I would reason, and I should label it as reasoning and not as something I
built:

| | Native `ValidatingAdmissionPolicy` (CEL) | Kyverno |
|---|---|---|
| Moving parts | None to install. It runs inside the API server and is GA from Kubernetes 1.30, so it is available on 1.34 | A controller, CRDs and an admission webhook |
| Failure mode | No webhook to be down | A webhook that is down can block or let through API writes, depending on `failurePolicy` |
| Strength | Simple validation rules, no extra pods | Mutation, generation, image verification, policy reports, a larger policy library |
| Cost here | Rules are less expressive and reporting is thinner | More pods and API traffic on a control plane that is already IO-limited |

My lean: start with native policies in audit-style rules for the few checks I care about (no `:latest`,
resource limits, non-root), because this cluster cannot spare more load on the API server path, and
move to Kyverno only if I need mutation or reporting. I have not tried either one here.

**Update 2026-12-12:** native policies exist now (docs/policy.md) and Kyverno has been asked for by name, so it is declared
next to them, not instead: one controller, no reports, every policy fails open, three policies that native cannot do. Not
synced. The reasoning above still holds as the reason it is the small install.

### D8. Break-glass local admin

- **Chose:** keep Argo CD's local `admin` account. The Tailscale Ingress `argocd-mobility` is untouched, and
  it depends on none of DNS, the CA, Traefik, Keycloak or Postgres. When SSO breaks, I can still get in
  and fix it. I proved the local login works before relying on SSO.
- **Rejected:** disabling `admin` as soon as SSO worked (the original roadmap suggested it). The risk
  it removes is a standing credential. The risk it adds is locking myself out of the tool that fixes SSO.
- **Cost:** a local account with a password sits beside SSO, with no group mapping and no Keycloak MFA.
  `admin.enabled: "false"` is the switch if I decide the trade has changed. The docs say to disable it
  "only if you accept that".
- **Other break-glass paths:** `docs/rbac.md` refers to the original admin kubeconfig as the way in if the
  tailnet grants are missing. Grafana's local admin password is sealed too (`platform/kube-prometheus-stack/extras/grafana-admin.sealed.yaml`); Grafana itself is in git but not synced yet.
- **Caveat:** the repo does not record where the admin password is kept or whether the temporary Keycloak
  admin (`temp-admin`) was deleted after I created my own admin (**UNVERIFIED**; the runbook says to).

### Smaller decisions, one line each

| Decision | Why, and the cost |
|---|---|
| App-of-apps with one explicit Application per component | "What is enabled" is readable in one folder. The archived ApplicationSet layout was retired because it targeted a missing namespace and the wrong repo URL. |
| `prune: false`, no `resources-finalizer` on platform Applications | Pruning a namespace or Longhorn volume is not recoverable. Cost: removing a file from git does not remove the object; I delete by hand. |
| CloudNativePG, one instance (it was three with `synchronous` replication, `any 1`, `dataDurability: required`) | Cut to one on 2026-12-09 to free memory and disk IO. Cost: no standby, no failover and no synchronous replication; a lost pod or node means Keycloak sign-in is down until the database restarts. Before that the rule was refusing writes over losing them. |
| `longhorn-db` class: 2 replicas, `Retain` | The default class keeps 3 copies. Under the original 3-instance Postgres that was 9 copies for no extra safety. `Retain` means deleting a PVC never deletes data by itself. |
| Keycloak by operator, realm as code | The cluster, database and realm are objects reviewed in PRs. Cost: `KeycloakRealmImport` only creates, so later edits need another tool. |
| Groups claim from a client-level mapper | The apps do not request a `groups` scope, and Keycloak rejects unknown scopes with `invalid_scope`. Cost: the mapper repeats per client (a YAML anchor shares it). |
| `argocd-config` uses Server-Side Apply and owns six keys | Git owns only what it lists. The trap is in story S2. |
| `externalTrafficPolicy: Local` on the LoadBalancers | Keeps the client IP and skips a hop. Cost: needs a replica on an announcing node; with Traefik at one replica the address follows the pod. |
| MetalLB pool `autoAssign: false` | Addresses that DNS depends on never move. Cost: a Service that asks for an address by name still gets it (story S3). |
| metrics-server runs with `--kubelet-insecure-tls` | kubeadm kubelets use self-signed certificates. A knowing shortcut. The fix is `serverTLSBootstrap` plus a CSR approver, which needs node access. |
| Park Phase 3 instead of forcing it | Keeps the work in git, makes the stop durable, and is reversible. Cost: I ran a platform with no monitoring (story S4) until 2026-12-11, when a lean stack (metrics and alerts only) went in one stage at a time, see `roadmap.md` item 3. |
| Access to the API by Tailscale group, never by individual | Onboarding and offboarding are group edits in the tailnet. Cost: the tailnet policy is not in this repo, so that half is not visible here. |
| Validate offline (`validate.sh`, `render-charts.sh`, gitleaks) | `helm template` silently ignores unknown values keys. Rendering and schema-checking the pinned charts turns "the PR looks right" into "these manifests are valid". |

---

## 4. What went wrong, and what I learned

Tell these plainly. They are the strongest part of the project.

### S1. The control plane flapping on slow disks

- **Signal.** After Phases 1 to 3 went onto the cluster at once, the control plane became unstable:
  apiservers restarting, kube-scheduler and kube-controller-manager in crash loops.
- **What I measured.** etcd's mean WAL fsync was about **44 ms** (healthy is a few ms; my gate for
  coming back is under about 10 ms), and IO pressure on the control-plane nodes was around **40%**.
- **Cause.** The control-plane VMs and the workers share one HDD. etcd syncs its write-ahead log to disk
  on every committed write, so disk latency is etcd latency, and the apiserver waits on etcd. Phase 3
  added a burst of image pulls, volume attaches and writes. (The mechanism for the scheduler and
  controller-manager is general Kubernetes knowledge, not something the repo records: they renew a
  leader lease through the API, and a stalled write path can make them miss it and exit.)
- **How I got there, in an order that makes sense to tell.** Everything that failed talks to etcd, so
  check etcd's latency. The fsync figure was far above healthy. Node IO pressure showed the disk was
  shared and busy. Scaling Phase 3 down made the control plane stable again, which is evidence by
  intervention, not only by measurement. Use your real order if it differs. The repo does not record
  which tool you used to read the fsync figure, so do not name one unless you remember.
- **Fix.**
  - Scaled Phase 3 down.
  - Tuned etcd: heartbeat **500 ms** and election timeout **5000 ms** (defaults are 100 and 1000), on
    all three control planes in `/etc/kubernetes/manifests/etcd.yaml`, and recorded in
    `kube-system/kubeadm-config` under `etcd.local.extraArgs` so `kubeadm upgrade` keeps it.
    Re-check both after any upgrade.
  - The real fix is hardware: control-plane VM disks on SSD or NVMe, apart from the worker and
    Longhorn disks.
- **What the tuning does and does not do.** It stops a slow fsync from looking like a missed heartbeat,
  which avoids needless elections. It trades slower failure detection (on the order of 5 seconds
  instead of 1) for stability. It does not make the disk faster. The 10 to 1 ratio between election
  timeout and heartbeat is the usual rule of thumb, and 5000 to 500 keeps it.
- **Lesson.** Measure the thing the platform depends on before adding load to it. Tuning is a
  bandage and the root cause is storage. Make the mitigation durable and visible, because the etcd
  arguments live on the nodes, not in git, and I have to say so.

### S2. Argo CD pruned its own installer defaults

- **Signal.** The first sync of `argocd-config` deleted `argocd-cm`'s installer defaults
  (`resource.exclusions` and the `resource.customizations.*` keys). Those are what stop the controller
  from watching noisy objects such as Endpoints and Leases.
- **Cause.** The kustomization comment claimed Server-Side Apply leaves everything outside git alone. It
  does not, for objects first created with `kubectl apply`. Before the first server-side apply, Argo CD
  runs a **client-side apply migration** that adopts the fields the install recorded as its own, and
  then the apply removes the adopted fields that git does not list.
- **The signal I dismissed.** A client-side `kubectl diff` of the same manifests had shown the
  `resource.exclusions` lines being removed. I waved it off because the comment said otherwise.
- **Fix.**
  - Restored the keys by hand from the upstream install manifest for my Argo CD version. Nothing was
    lost for good, because the lost keys matched the installer defaults.
  - Set `DisableClientSideApplyMigration=true` on the Application (the Argo CD 3.2 spelling; it is
    `ClientSideApplyMigration=false` from 3.3, and a comment says to change it when upgrading).
  - Corrected the comment, added a "back up `argocd-cm` first" step and a rollback row that re-applies
    the defaults under a separate field manager so `argocd-config` can never prune them.
- **Lesson.** Trust the diff over the comment, and back up a live object before the first sync that
  adopts it.

### S3. A stray LoadBalancer Service held Traefik's address

- **Signal.** Traefik's Service sat at `<pending>` with no external address.
- **Cause.** The old `ingress-nginx` Service had been switched to `LoadBalancer` by hand (its manifest
  says `NodePort`) with `spec.loadBalancerIP: 10.10.10.200` hard-coded. `autoAssign: false` stops
  automatic assignment, not an explicit request, so the old Service took the address the moment the pool
  existed. Removing the field alone does not release it, because MetalLB keeps an allocation a Service
  already holds. The Service has to stop being a LoadBalancer.
- **Fix.** Set that Service back to what its manifest declares, which released the address.
- **Lesson.** Before introducing an address pool, list every existing LoadBalancer Service
  (`kubectl get svc -A | grep LoadBalancer`). A live object that differs from its manifest is exactly the
  drift that GitOps exists to remove, and this one was outside Argo CD.

### S4. Parking Phase 3

- **Signal.** The deploy was done, then a careful staged restore failed at its **first** step: scaling
  only the three SeaweedFS master pods from 0 to 3 took control-plane IO pressure from **15% to 51% in
  about 70 seconds** and failed an apiserver `/readyz` etcd check once.
- **Cause.** Most likely the cold start (image pulls and Longhorn attaching volumes) on the shared disk.
  The docs say "likely", so say "likely".
- **What worked.** The gate rolled the step back, and the cluster recovered in about a minute. The stop
  line the docs now prescribe is: abort and scale back to 0 if control-plane IO pressure (`avg10`)
  stays above 30% for about 40 seconds, or `/readyz` fails twice.
- **Fix.** I parked it instead of forcing it. The five Applications (`seaweedfs`, `loki`, `tempo`,
  `kube-prometheus-stack`, `alloy`) carry `argocd.argoproj.io/skip-reconcile: "true"` in git with the
  reason beside it, and their workloads are at 0 by hand. Un-parking needs one of two things: control-plane
  disks on SSD or NVMe (mean WAL fsync under about 10 ms and idle IO pressure steadily under about 15%),
  or a footprint cut for this hardware that survives a gated trial. Then bring it up one stage at a
  time, and remove `skip-reconcile` only once everything is Ready.
- **Why park, rather than the alternatives (my reasoning).** Keep staging it: it had just failed at its
  first step. Delete the Applications: that loses the declared state. Park it: keeps the work in git,
  makes the stop durable and visible, and is reversible.
- **Cost.** There is currently no metrics, log or trace storage and no alerting. Resource metrics from
  metrics-server and the Argo CD UI are what I have. That is awkward for a platform, and I say so.
- **Update, 2026-12-11.** Metrics and alerting came back as a lean stack, brought up one filtered sync at a time under that
  stop line. Dashboards, logs and the SLO come back the same way, with one of each thing, no object store, a log
  shipper that reads files instead of the API server, and the shipper staged by a node label
  ([phase-3-observability.md](phase-3-observability.md)). The lesson was applied, not just written down.
- **Lesson.** A deploy order that is correct on paper still needs a measured gate. The limit here is the
  disk, not the YAML, and the way to find it is to watch the control plane, not to trust the plan.

### S5. A MetalLB annotation that was silently ignored

- **Signal.** Traefik and lab-dns Services stayed pending, and the MetalLB controller log said
  `no available IPs`.
- **Cause.** The installed MetalLB is v0.14.5, which only reads the
  `metallb.universe.tf/loadBalancerIPs` annotation. The newer `metallb.io/` prefix was ignored without
  an error, so MetalLB saw no explicit request, fell back to automatic allocation, and the pool's
  `autoAssign: false` refused.
- **Fix.** A small PR (#8) switched the prefix on both Services and the comments. Move to the new
  prefix when MetalLB is upgraded.
- **Lesson.** Check the installed version before following current documentation, and be wary of
  settings that are ignored silently. It is the same reason `render-charts.sh` exists.

### S6. A plain-text credential, found on the way

- **Signal.** Reading the cluster, I found a hand-applied subnet-router Deployment in `kube-system` with a
  reusable, pre-approved Tailscale auth key as a plain `TS_AUTHKEY` variable. `group:readonly` has
  cluster-wide `view`, so it could read it, and old ReplicaSets held copies. Separately, a key had been
  committed in a local commit that was never pushed (verified; it had already expired).
- **Fix.** Replaced the router with a `Connector` (decision D6), in an order that kept `kubectl` working,
  then revoked the old key last and deleted the old ReplicaSets. The history was squashed before the
  first push.
- **Lesson.** Remove a credential rather than guard it, and sequence the revocation last. Also, a local
  gitleaks pre-commit hook is recommended in `docs/security.md`, but the repo does not record that it is
  installed, so do not claim it.

### The lessons I keep coming back to

1. **Trust the diff over the comment** (S2).
2. **Measure before adding load, and gate the rollout** (S1, S4).
3. **List what already exists before adding to it** (S3, S5).
4. **Remove a secret instead of guarding it** (S6, D6).
5. **Isolate a trust decision to one place** (the `lab-ca` issuer, the one S3 endpoint value).
