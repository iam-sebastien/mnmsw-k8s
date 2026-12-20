# Interview guide, part 3: questions, limits and appendix

Part of the [interview guide](interview-guide.md), which defines the status words (LIVE, PARKED, PLANNED,
MANUAL, UNVERIFIED). Answers refer to decisions (D1 to D8) and stories (S1 to S6) in
[interview-decisions.md](interview-decisions.md) and to the diagrams in section 2 of
[interview-guide.md](interview-guide.md).

---

## 5. Likely questions and model answers

Answers are short on purpose. Cross-references point to the sections above.

### GitOps and Argo CD

**Q1. What is GitOps, and how do you do it here?**
The desired state of the cluster lives in Git, and a controller makes the cluster match it. A change is
a pull request and a rollback is a revert. Here one manifest, `bootstrap/root-app.yaml`, is applied by
hand. It points Argo CD at `clusters/homelab/`, which declares every other Application.

**Q2. What happens between "I merge" and "it is running"?**
Argo CD fetches `main`, the root Application renders `clusters/homelab/`, and each child Application
renders its own source: a kustomize directory, or a pinned Helm chart plus my values file. Automated
Applications apply. Manual ones wait for me to press Sync after reading the diff (9 of 28). `selfHeal`
reverts hand edits. Prune is off, so deleting a file in git does not delete the object.

**Q3. Why an explicit Application per component and not ApplicationSets?**
I wanted "what is enabled" to be readable in one folder, and the components differ a lot (manual or
automated, wave, Server-Side Apply, the parked annotation). The older ApplicationSet wiring (once in `archive/`,
since removed) was broken: wrong namespace, wrong repo URL, mixed template syntaxes. ApplicationSets pay off with many
near-identical targets, such as per-environment services. The repo records no comparison between the
two approaches, so I should not claim one.

**Q4. What do sync waves do, and what do they not do?**
In an app-of-apps the root only orders the creation of the Application objects. It does not wait for a
child to be Healthy, because there is no health check for the `Application` kind unless you add one. So
waves 2 to 6 start almost together and each Application syncs on its own. What makes it safe is the retry
policy (5 attempts, 30 s doubling to 5 min). Dependencies that cannot be retried into existence are
installed early on purpose: the Prometheus CRDs are their own Application in wave 1, because Traefik's
chart will not even render a `ServiceMonitor` unless the cluster advertises that API.

**Q5. Why `prune: false` and no finalizers?**
Cascade deletion of a namespace or a Longhorn volume is not recoverable, so deletion is opt-in. The cost
is drift: removing a file from git leaves the object behind and I delete it by hand. The retire procedure
is written down.

**Q6. What are AppProjects for?**
They are trust boundaries. `platform` may deploy from this repo and a listed set of Helm repositories,
anywhere, including cluster-scoped objects. `workloads` is limited to this repo, the three `app-*`
namespaces, no cluster-scoped objects and no quotas. `validate.sh` fails a PR that breaks a project's
rules, which Argo CD would otherwise only report at sync time.

**Q7. How do you stop a bad change reaching `main`?**
Pull request plus CI: `validate.sh` (every kustomization builds, no `:latest`, no plain Secret, no
credential patterns, every Application permitted by its project), `render-charts.sh` (every Helm chart
at its pinned version with my values, schema-validated), and gitleaks over history. Honest gap: branch
protection is off, so `validate` runs on every PR but does not block a merge. I am the only gate, and I
merge every PR myself.

**Q8. How did you bring hand-made resources under GitOps without breaking them?**
The adopted ones start as manual sync. I read the diff first. Some should be empty (RBAC), some should
show one expected change (a label, a new route), and an unexpected diff means do not sync, fix the repo
or the live object first. Longhorn's values had to match the live release exactly. The lesson from
`argocd-cm` is to back up a live object before the first sync that adopts it (S2).

**Q9. What happens if Argo CD itself breaks?**
The cluster keeps running, because Argo CD is not in the data path. I still have `kubectl` through the
subnet router and the local `admin` account. Honest limit: Argo CD's own install is not in git. Only its
SSO settings and an Ingress are, through `argocd-config`. Rebuilding it means installing it again and
re-applying the root app. Managing Argo CD with Argo CD is deliberately last.

**Q10. How do you roll back?**
Revert the PR and Argo CD syncs the old state. With `prune: false`, anything the bad change created has to
be deleted by hand. Manual-sync Applications only change when I press Sync.

### Secrets and security

**Q11. How do you handle secrets in a public repo?**
Sealed Secrets (D2). Only ciphertext is committed, scoped to one name and namespace. The sealing
certificate is public and the key never leaves the cluster. Scripts generate values in memory, never
print them, and write atomically. CI blocks plain Secrets and credential patterns.

**Q12. What if you lose the sealing key, or the cluster?**
Every SealedSecret becomes unrecoverable and I would re-create each secret and seal it again. The
controller renews its key every 30 days and keeps old ones, so a backup has to be repeated after each
renewal. The runbook has the backup step. I need to confirm it was done (**UNVERIFIED**).

**Q13. Why not SOPS or External Secrets?**
Sealed Secrets has the fewest moving parts for one cluster and a public repo. SOPS needs a decryption
plugin in Argo CD. External Secrets needs a secret store to run first. Either becomes the better choice
with several clusters or an existing store.

**Q14. What can a stranger learn from a public repo?**
A map: LAN addressing, hostnames, versions, how the platform is built, the public CA certificate, the
public sealing certificate and ciphertext. Not keys or tokens. The tailnet name is a placeholder in the
docs. The LAN is private, and from outside it is reachable only through the tailnet. Squashing history is
only free before a first push.

**Q15. Tell me about a security problem you found.**
S6. A reusable auth key in a Deployment's environment, readable by the read-only group. I removed the
credential by moving to a `Connector` and revoked the old key last, after proving I could still reach the
cluster.

**Q16. What Pod Security and network controls exist?**
Pod Security Admission labels: `baseline` enforced and `restricted` warned and audited on `app-*`,
`identity` enforces `baseline`, `cnpg-system` enforces `restricted`. Some platform namespaces are
unlabelled because Longhorn, MetalLB and Tailscale need privileged pods. NetworkPolicies exist in a few
namespaces, but Flannel does not enforce them, so I do not rely on them. There are no ResourceQuotas yet.

### Identity

**Q17. Walk me through logging in to Argo CD.**
[Section 2.3](interview-guide.md#23-login-flow-argo-cd-keycloak-groups-rbac). Redirect to Keycloak, password typed into Keycloak only, redirect back with a one-time code,
the argocd-server pod exchanges it with the client secret for tokens, verifies the signature, reads the
`groups` claim, and `argocd-rbac-cm` maps `argocd-admins` to `role:admin`.

**Q18. Why does the pod need to reach Keycloak, and why does that matter?**
The token exchange is pod to Keycloak, using the same HTTPS URL the browser used. So the name must
resolve from a pod and the certificate must be trusted there. That single requirement drives the private
DNS zone, the private CA, the CoreDNS forward, and the `rootCA` in `oidc.config`.

**Q19. Where does authorisation happen, and what is the default?**
In the application, from the token. Keycloak supplies group names in a `groups` claim, and Argo CD's
`policy.csv` has two lines mapping `argocd-admins` and `argocd-readonly`. `policy.default` is empty, so
an authenticated user in no group can do nothing.

**Q20. What if Keycloak or Postgres is down?**
New SSO logins fail. Argo CD keeps reconciling, and I use the local `admin` account through the Tailscale
Ingress, which depends on none of DNS, the CA, Traefik, Keycloak or Postgres (D8). I proved that login
before relying on SSO.

**Q21. Why CloudNativePG, and what does synchronous replication cost?**
A database has a failure mode, the primary dies. I first ran a primary and two streaming replicas on
different workers with synchronous replication (`any 1`, `dataDurability: required`): every commit waited
for one standby, so a failover lost no committed change, and with both standbys down writes blocked. For an
identity provider I chose refusing over losing. On 2026-12-09 I cut it to one instance to free memory and
disk IO on the shared HDD. That means no standby, no failover and no synchronous replication: a lost pod or
node takes Keycloak sign-in down until the database restarts, and nothing is backed up yet.

**Q22. How do you change the Keycloak realm after the first import?**
Honestly, not cleanly yet. `KeycloakRealmImport` only creates, and it skips a realm that exists, so edits
to the file do not change a running realm. The production answer is `keycloak-config-cli` or the
Terraform provider run from CI. The realm has no users and no passwords: config is code, identities are
data, and client secrets arrive through placeholders from a Sealed Secret.

**Q23. Why Keycloak?**
A Keycloak operator was already running on the cluster, so I built on it, with a proper database and the
realm as code. The repo records no comparison against Dex or another provider, so I should not claim one.

### Networking, DNS and TLS

**Q24. Trace a request from my laptop to a service.**
[Section 2.4](interview-guide.md#24-network-dns-and-tls-laptop-to-a-service). Split DNS sends only `lab.internal` queries to `10.10.10.201`, lab-dns answers
`10.10.10.200`, the laptop opens HTTPS to that address through the subnet router when away from home,
MetalLB announces the address from a node running a Traefik pod, Traefik matches the Ingress host and
presents a certificate from `lab-ca`, then forwards plain HTTP to the Service.

**Q25. Why a private CA and `lab.internal`?**
D3. I have no domain, and a pod must resolve and trust the Keycloak name. The trust decision is isolated to
one issuer, so a real domain is a swap of the issuer and a deleted DNS server.

**Q26. How do certificates get issued and renewed?**
An Ingress carries `cert-manager.io/cluster-issuer: lab-ca`. cert-manager creates a Certificate, signs it
with the CA, stores it in the Secret the Ingress names, and renews it automatically. The root is valid
10 years with `rotationPolicy: Never`, so renewal keeps the key and device trust survives. Two alerts
exist in git for a certificate not Ready and one within 14 days of expiry, but they are in the parked
stack, so nothing evaluates them today.

**Q27. How do pods resolve `lab.internal`, and why is that not in git?**
Cluster CoreDNS forwards `lab.internal` to lab-dns through an added stanza. kubeadm owns that ConfigMap,
and a `kubeadm upgrade` can rewrite it, so I did a one-time, documented, reversible edit, took a backup
first, and I re-check it after upgrades. The trade-off is a piece of state outside git.

**Q28. Why pin MetalLB addresses and set `autoAssign: false`?**
DNS points at `10.10.10.200` and `.201`, so they must never move. With `autoAssign: false` only a Service
that asks by name gets an address. The trap is that an explicit request is still honoured, which is how a
stray Service took Traefik's address (S3).

**Q29. Why `externalTrafficPolicy: Local`?**
It keeps the real client IP and skips an extra hop. MetalLB then announces the address only from nodes
that run a replica. It needs a replica on an announcing node; Traefik is now a single replica, so the
address follows the pod when it moves (a few seconds of outage during a drain).

**Q30. How do you reach the cluster from outside the LAN?**
D6. A Tailscale `Connector` advertises `10.10.10.100/32`, the control-plane endpoint my kubeconfig points
at, and `10.10.10.200/29`. It has no stored key. Separately, a kube-apiserver ProxyGroup lets people use
their Tailscale identity for Kubernetes RBAC.

**Q31. How are people authorised to the Kubernetes API?**
By Tailscale group, never as individuals (`docs/rbac.md`). `platform-admins` get `cluster-admin`,
`readonly` gets `view`, `sre` and `developers` get roles in specific namespaces. The bindings are in
`platform/rbac`. The tailnet's groups and grants are not managed in this repo, so that side is something I
cannot show you from git.

**Q32. Why did you replace ingress-nginx?**
D5. It was retired and gets no more security fixes. Traefik is maintained and speaks Ingress and Gateway
API. The repo records no comparison with other controllers, so I should not claim one.

### Storage, backup and resilience

**Q33. What is your backup and DR story?**
Backups, yes; disaster recovery, not yet. Phase 4 has started: a nightly Longhorn backup into an in-cluster
S3 store (a lean SeaweedFS, running since 2026-12-10), one Longhorn restore of the Nexus volume into a scratch
volume (2026-12-11), and Velero's first backup and restore, of `app-dev`'s objects into a scratch namespace
(2026-12-20, objects only). Still to do: Postgres WAL archiving, etcd snapshots copied off the node, Velero's
schedules (paused) and its volume path, and a copy that leaves the cluster. The in-cluster store protects
against a deleted volume or a bad upgrade but not against losing the cluster, and everything is on one host. A
backup I have not restored is a hope, so each kind of backup gets a restore drill before I count it. The Velero
drill found two things a real restore has to know: a SealedSecret cannot be decrypted in another namespace, and
namespaces come back without their Pod Security labels unless git creates them first
([results](phase-4-resilience.md#velero-drill-objects-only-2026-12-20)).

**Q34. Why Longhorn, and why two extra StorageClasses?**
Longhorn was already on the cluster and I adopted it into git with its one non-default value. The default
class keeps 3 copies. For software that replicates itself that multiplies writes for no safety, so
`longhorn-db` keeps 2 copies with `Retain` for Postgres and `longhorn-single` keeps 1 copy (it served Prometheus, Loki
and SeaweedFS, all removed on 2026-12-09; nothing uses it now). The cost of one copy is that losing that node makes the
volume unavailable until it returns.

**Q35. What breaks if the Proxmox host dies?**
Everything, because all seven nodes are VMs on it. I could rebuild from git plus the sealing key plus the
manual steps (CoreDNS stanza, etcd arguments, tailnet settings, CA trust), but I have not rehearsed that.
A rebuild drill on a scratch cluster is on the roadmap as the best proof.

### Operations and incidents

**Q36. Tell me about an outage you handled.**
S1, then S4. Lead with the signal, what I measured (44 ms fsync, 40% IO pressure), the fix, and what the
gate did on the failed restore.

**Q37. What does your etcd tuning do, and is it safe?**
Heartbeat 500 ms and election timeout 5000 ms instead of 100 and 1000. A slow fsync no longer looks like
a missed heartbeat, so etcd stops holding needless elections. The cost is slower failure detection, on
the order of 5 seconds. It does not fix the disk, and it lives on the nodes and in `kubeadm-config`, so I
re-check it after every upgrade.

**Q38. Why not add CPU or memory?**
The bottleneck was IO latency on a shared HDD, not compute. More RAM or CPU does not shorten an fsync.
The fix is SSD or NVMe for the control-plane disks, separate from workers and Longhorn.

**Q39. How would you bring Phase 3 back?**
Only when control-plane disks are on SSD or NVMe (mean WAL fsync under about 10 ms, idle IO pressure
steadily under about 15%) or the footprint is cut and a gated trial survives. Then one stage at a time:
apply each stage's sealed secret, scale only that stage, wait for the control plane to be calm for a few
samples, with a stop line (scale back if `avg10` stays above 30% for about 40 seconds or `/readyz` fails
twice). None of it is in git any more (removed on 2026-12-09), so it would be a fresh, staged install, not
an un-park.

**Q40. How do you observe the platform right now?**
Poorly. Phase 3 was removed, so there is no Prometheus, Loki, Tempo or Alertmanager. I have metrics-server
(`kubectl top`), the Argo CD UI's health, and manual checks. The ServiceMonitors in git are idle, and the
CRDs are installed so they do not break syncs.

**Q41. How do you upgrade things?**
Chart versions are pinned, so an upgrade is a PR that bumps the version, and `render-charts.sh` renders
and schema-checks it. Kubernetes itself is upgraded with kubeadm by hand, and that is unfinished: the
nodes sit between v1.34.2 and v1.34.13, and 1.34 is past end of life (2026-10-27). After an upgrade I re-check the etcd arguments and the CoreDNS
stanza. In git I left a note to rename an Argo CD sync option when going from 3.2 to 3.3.

**Q42. How do you test a platform change with no staging cluster?**
Offline first: build every kustomization and render every chart. Then manual sync with a diff review for
anything sensitive, and a measured gate with a stop line for heavy rollouts. For something risky like
swapping the CNI, the roadmap says to rehearse on a throwaway cluster first. I do not have a staging
cluster, and that is a real limit.

**Q43. What is not in git?**
The Argo CD installation itself, the CoreDNS `lab.internal` stanza, the etcd arguments (also in
`kubeadm-config`), the tailnet policy and route approvals, console actions in Keycloak (users, MFA), the
sealing-key backup, and trusting the CA on my devices. Most are written down in the runbooks (the Argo CD
install is only noted as not adopted), and none are reproducible from git alone.

### Judgement and honesty

**Q44. Kyverno or native admission policy?**
D7. Both, and each does what the other cannot. Native `ValidatingAdmissionPolicy` for the six simple rules (it adds
no webhook and no pods to a control plane that is IO-limited), and Kyverno declared next to it for mutation and the checks
native cannot do, installed small: one controller, no report objects, every policy fails open, an alert for the silent
case. Declared in git, not synced yet.

**Q45. What would you do differently?**
Check etcd fsync before adding any load, and roll Phases 1 to 3 out one at a time with a measured gate
from the start. Take a backup of any live object before the first sync that adopts it. List existing
LoadBalancer Services before creating an address pool.

**Q46. Did you use AI tools to build this?**
Expect this one: roughly half of the commits carry an AI co-author trailer, and the repo is public. Answer
plainly and in your own words. A true version, if it matches what you did: I used an AI assistant to
draft and review manifests and docs, I decide what goes in, I read every diff, I merge every PR myself,
and I can explain each decision, which is why this guide exists. Do not claim you wrote lines you did not.

**Q47. Is this production-grade?**
No, and I do not claim it. It is one host with no backups or DR, on an HDD, with NetworkPolicies that are
not enforced, no quotas, and observability parked. It is built to production patterns so I can learn them
and explain them, and section 6 of this guide is the list of what I would change.

**Q48. What are you proudest of, and what are you least happy with?**
Proudest: that I measured the disk problem, wrote the stop line and the un-park conditions, and parked the
stack instead of forcing it. Least happy: that I run a platform I cannot currently observe, and that some
state lives outside git.

---

## 6. Honest limits

### What this setup is not

- **Not hardware-resilient.** One Proxmox host, one HDD pool. Three control planes and four workers are
  separate VMs, not separate failure domains.
- **Not disaster-recoverable.** No etcd snapshots and no off-site copy. The backups that exist (a nightly
  Longhorn backup, one Velero backup of `app-dev`'s objects) and their restore drills (2026-12-11 and
  2026-12-20) stay inside the cluster, in an S3 store that shares the host and the disks.
- **Only leanly observable.** The full stack removed on 2026-12-09 came back small. Since 2026-12-11:
  one Prometheus (3 days) and one Alertmanager posting to Slack, with a Watchdog heartbeat to a check
  outside the cluster; Loki for logs, shipped by Alloy from all 7 nodes. On 2026-12-12 one test trace, log
  record and metric went through the OpenTelemetry Collector and were found in Tempo, Loki and Prometheus.
  Limits: single instances with short retention on the shared HDD; etcd, the scheduler and the
  controller-manager are not scraped; whether the outside check alerts a person when the pings stop is
  not recorded; nothing real sends traces beyond that test; and Grafana, with the dashboards and SSO, is
  in git but the roadmap does not record it as synced.
- **Not network-segmented.** Flannel does not enforce NetworkPolicy.
- **Not quota-protected.** No ResourceQuota or LimitRange, so one runaway pod can starve a node.
- **Not fully in git.** The list is in Q43. There has been no rebuild drill.
- **Not self-managing.** Argo CD's own install is outside git.
- **Not load-tested, not multi-user, not a compliance anything.**

### Known open items, from the docs

- trust-manager restarted repeatedly earlier and has been steady since; the cause was not investigated (roadmap).
- Node versions between v1.34.2 and v1.34.13 (an unfinished upgrade). Kubernetes 1.34 itself reached end of
  life on 2026-10-27, so even 1.34.13 gets no more fixes. The fix is 1.35 and then 1.36, one minor at a time.
- ingress-nginx still installed and unused.
- A default StorageClass whose reclaim
  policy is `Delete`. (The hand-applied `studyapps` and `databases`, the former with unpinned and
  unmaintained images, were removed on 2026-12-09.)
- Keycloak: no SMTP (password reset is off), the stock image builds at start (slow start), the database
  connection is unencrypted inside the cluster, and `KeycloakRealmImport` only creates.
- `--kubelet-insecure-tls` in metrics-server, and `insecureSkipVerify` for the kubelet scrape.
- One-replica subnet-router Connector, and route auto-approval not configured.
- The first microservice delivery half (a `gitops.py` promotion script, adapted from an upstream tutorial repo)
  was removed on 2026-12-12; delivery now runs through `scripts/promote-image.sh`, which opens the pull request.
  The `archive/kustomize-study/` folder (also removed, still in git history) was learning material. Be upfront
  that Phases 1 to 3 are the platform work and that part is tutorial-derived.

### What I would do with a real budget, in order

1. **SSD or NVMe for the control plane**, ideally on separate machines. It removes the root cause of S1
   and S4 and lets me un-park observability using the written gate.
2. **Backups that leave the failure domain:** etcd snapshots copied off the node, Longhorn backups,
   Velero's object backups and Postgres WAL archiving to off-site object storage, then one restore drill from
   those copies and one rebuild drill on a scratch cluster.
3. **A real domain and Let's Encrypt** for the front door, so devices stop needing to trust my CA. The
   change is the issuer and a deleted DNS server.
4. **An enforcing CNI** (Cilium, or Canal) with default-deny NetworkPolicies, plus admission policy (D7)
   in audit mode first, plus quotas and limit ranges.
5. **Alerts that reach me** (ntfy, Discord or email) and Argo CD notifications. Thanos or Mimir if I keep
   two Prometheus replicas.
6. **Fewer standing credentials.** A tested break-glass kept offline, the realm managed by
   `keycloak-config-cli` or Terraform, a custom Keycloak image with the build baked in, and kubelet
   `serverTLSBootstrap` so the insecure TLS flags can go.
7. **Day-2 tooling.** Renovate for chart and image bumps, a staging cluster for rehearsal, a two-replica
   Connector with `autoApprovers`, and Argo CD self-managed last.

### One closing sentence

"I built this to learn how a small platform team works, I can tell you what each piece is for and where it
breaks, and I can tell you exactly where it is not production."

---

## Appendix

### A. Numbers worth knowing

| Thing | Value |
|---|---|
| Nodes | 3 control planes, 4 workers, VMs on one Proxmox host, HDD storage |
| Kubernetes | v1.34 (nodes v1.34.2 to v1.34.13; 1.34 reached end of life 2026-10-27), kubeadm, Flannel |
| Argo CD | v3.2.2 in namespace `gitops-system` (not `argocd`) |
| Applications | 28 (13 Helm charts), 2 AppProjects, 19 automated and 9 manual, 5 parked |
| Addresses | `10.10.10.100` control-plane endpoint, `.200` Traefik, `.201` lab-dns, pool `.200` to `.220` |
| Advertised routes | `10.10.10.100/32` and `10.10.10.200/29` |
| MetalLB | v0.14.5 (annotation prefix `metallb.universe.tf/`) |
| Keycloak | operator 26.8.2, 1 instance. Postgres 17, 1 instance (3 with synchronous replication until 2026-12-09) |
| Access tokens | 5 minutes. Brute-force lockout after 5 failures. Password policy: length 12 |
| CA | ECDSA P-256 root, 10 years, renew 2 years before, `rotationPolicy: Never` |
| Sealing key | renews every 30 days (`keyrenewperiod: 720h`), old keys kept |
| etcd | heartbeat 500 ms, election timeout 5000 ms (defaults 100 and 1000) |
| The disk story | WAL fsync about 44 ms (target under about 10 ms). IO pressure about 40%. Restore: 15% to 51% in about 70 s |
| Stop line | abort if control-plane `avg10` above 30% for about 40 s, or `/readyz` fails twice |
| Object store | SeaweedFS, lean single node (running since 2026-12-10; in-cluster, so a copy and not DR) |
| Retries | 5 attempts, 30 s doubling to 5 min, about 12 minutes in all |

### B. Files to open if I share a screen

- `clusters/homelab/` and `bootstrap/root-app.yaml`: the one rule and the one manifest.
- `scripts/validate.sh`: the policies, readable in a minute.
- `platform/cert-manager-config/issuers.yaml`: the private CA, with its reasoning in comments.
- `platform/argocd-config/policy.csv`: two lines that are the whole authorisation model.
- `platform/argocd-config/kustomization.yaml`: the comment that records story S2.
- `platform/tailscale-subnet-router/README.md`: the Connector, and why there is no key.

### C. Night-before checks (read-only, for me to run)

These are the open or **UNVERIFIED** items. Decide what I will say for each before the interview.

- `kubectl -n gitops-system get applications`: the five parked ones, and anything unexpectedly OutOfSync.
- `kubectl -n cert-manager get pods`: is trust-manager still crash-looping? What will I say about it?
- GitHub: is the `validate` workflow green (it was on 2026-12-05)? Do I want branch protection requiring it (it is off)?
- Password manager: does it hold a backup of the sealing key from after the most recent renewal?
- Tailscale console: is `10.10.10.200/29` still approved on `lan-subnet-router` (it was on 2026-12-05), and is the Proxmox host's competing `10.10.10.100/32` advertisement still unfixed?
- `kubectl -n ingress-nginx get all`: is the old controller still there?
- `kubectl get nodes`: what versions do the nodes report now?
- Keycloak admin console: is the temporary `temp-admin` account gone, and is MFA on for my user?
