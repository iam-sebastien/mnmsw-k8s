# Interview guide

For reading the night before. It is written in the first person because you will say these things
out loud. Every fact comes from this repo and its docs as of **2026-12-12**. Where something is
parked, planned or not checked, the text says so. The night-before checks are at the end of
[interview-qa.md](interview-qa.md#c-night-before-checks-read-only-for-me-to-run); run them before you claim anything marked UNVERIFIED.

Status words used throughout:

- **LIVE**: running, and the docs record that it was checked.
- **PARKED**: written, deployed once, then switched off on purpose.
- **PLANNED**: on the roadmap, nothing built yet.
- **MANUAL**: done by hand on the cluster or in a console, so it is not in git.
- **UNVERIFIED**: the docs say it should be so, but nothing in the repo records that it was done.

Contents of this file: [0 Where things stand](#0-where-things-stand-read-this-first) |
[1 Pitch and walkthrough](#1-the-pitch-and-the-walkthrough) | [2 Architecture](#2-architecture).
The rest is split so no file is over 500 lines:
[interview-decisions.md](interview-decisions.md) (3 Decision log, 4 What went wrong) and
[interview-qa.md](interview-qa.md) (5 Likely questions, 6 Honest limits, Appendix).

---

## 0. Where things stand (read this first)

| Area | State | Where to see it |
|---|---|---|
| GitOps core: root Application, 2 AppProjects, 33 Applications (16 of them Helm charts) | **LIVE**. 19 Applications are automated, 14 are manual-sync on purpose | `bootstrap/root-app.yaml`, `clusters/homelab/` |
| Secrets: Sealed Secrets | **LIVE**. Off-cluster backup of the sealing key is a documented step, not a recorded one (**UNVERIFIED**) | `platform/sealed-secrets/`, `docs/phase-1-foundations.md` step 6 |
| TLS: cert-manager and the private CA `lab-ca` | **LIVE**. trust-manager restarted repeatedly earlier and was steady on 2026-12-05; the cause was not investigated (roadmap open item) | `platform/cert-manager-config/`, `docs/roadmap.md` |
| Front door: MetalLB, Traefik (1 replica), lab-dns (1 replica) | **LIVE**. The old ingress-nginx is still installed and unused per the docs; retiring it is a pending clean-up | `platform/metallb/`, `platform/traefik/`, `platform/lab-dns/` |
| Identity: CloudNativePG (1 instance, no standby), Keycloak (1 instance), realm as code, Argo CD SSO | **LIVE**. SSO login and the local `admin` fallback were both verified | `platform/identity*/`, `platform/argocd-config/` |
| Remote access: Tailscale operator, kube-apiserver ProxyGroup, subnet-router `Connector` | **LIVE** | `platform/tailscale*/` |
| Resource metrics: metrics-server | **LIVE** (this is `kubectl top`, not monitoring) | `platform/metrics-server/` |
| Observability: Prometheus, Alertmanager, kube-state-metrics, node-exporter | **LIVE, lean** since 2026-12-11: one Prometheus (3 days, 60 s scrape, 6 Gi volume), one Alertmanager, 59 targets up, 111 alerts loaded; metrics and alerts only until the next row is synced. **In git, NOT synced yet** ("SRE Observability, 24x7 On-Call & Postmortems"): Grafana with Keycloak sign-in and three dashboards as code (service levels with an API-availability objective and burn-rate alerts, nodes, logs), one Loki and an Alloy log shipper staged by node label, and one Tempo for traces (nothing sends spans yet). Do not call it live until it has been synced and the dashboards checked. Alerts go to Slack by severity (critical in its own channel, with a team ping); Jenkins CI notifications are being retired with the CI repo split and may remain live until cleanup. It was brought up one filtered sync at a time under the `/readyz` stop line. Earlier, on 2026-12-09, the full stack (Prometheus, Alertmanager, Grafana, Loki, Jaeger, Tempo, Alloy, SeaweedFS) was **removed on purpose**: it could not run beside the control plane on one shared HDD. Gaps: the outside heartbeat (`Watchdog` pinged to a dead-man's-switch check every ~3 minutes) is live since 2026-12-11 but its alert path has not been drilled (stop the pings, see the message), and the control-plane disk pressure reads 12 to 14% | `docs/roadmap.md` (item 3), `platform/kube-prometheus-stack/` |
| Backups and disaster recovery | **PLANNED** (Phase 4), with the first pieces **RUNNING**: a lean in-cluster SeaweedFS backup store (synced 2026-12-10) and a nightly Longhorn backup of the Jenkins, Keycloak database and Nexus volumes into it (SonarQube's database joined on 2026-12-11; its first nightly run is not recorded yet). The first run (2026-12-10, 04:30 UTC) completed for all three but stalled the control plane for about 45 s on the shared HDD (one failed `/readyz`, two control-plane components restarted, all recovered); it repeats nightly. One restore drill (2026-12-11): the Nexus backup came back into a scratch volume and its files matched the live volume; Nexus was not started on it, and Jenkins and Keycloak were not restored. Velero is **RUNNING** with both schedules paused; one drill (2026-12-20) backed up `app-dev`'s objects (no Secrets, no volumes) and restored them into a scratch namespace with no pod started: 18 of 18 items backed up, 11 of 11 restored, the copies matched the live objects. It found that a SealedSecret cannot be decrypted in another namespace and that the namespace comes back without its Pod Security labels, so a real restore syncs namespaces from git first. It is a copy in the same cluster, not DR. The Keycloak database has no WAL archiving, there is no etcd snapshot job | `docs/roadmap.md`, `docs/phase-4-resilience.md`, `platform/longhorn/values.yaml`, `platform/velero/` |
| Policy and hardening: admission policy engine, quotas, enforcing CNI, Argo CD notifications | **PLANNED** (Phase 5), except Argo CD notifications: **LIVE** since 2026-12-11 (deploys, failed syncs and degraded health to a Slack channel). Otherwise there are Pod Security labels and CI checks only | `docs/roadmap.md`, `platform/namespaces/` |
| CI server: Jenkins (non-root, Longhorn volume, `jenkins.lab.internal`) | **RUNNING** (synced 2026-12-06). Keycloak SSO, group-based permissions and a break-glass login are applied and proven by a green `smoke-test` build on an agent pod (2026-12-10), with a quota and limits on the `ci` namespace; the first SSO login failed with `invalid_scope` (the plugin asked for every scope Keycloak lists) and is fixed by `scopesOverride` in `platform/jenkins/values.yaml`. **CI ownership transition is in this working tree and not synced:** the Kubernetes repo retains the controller and seed bootstrap; job provisioning and CI tools move to `mnmsw-api-spec`. The old `mnmsw-k8s-ci` and security jobs, manifest publishing, and CI Slack hook are removed from desired state here. Existing Jenkins jobs and live Secrets need explicit verification and cleanup after the replacement jobs are seeded. | `platform/jenkins/`, `clusters/homelab/platform/jenkins.yaml` |
| Artifact repository: Nexus Community Edition, the chosen one (one node, Longhorn volume, own namespace `artifacts` with a quota, `nexus.lab.internal`) | **RUNNING** (synced 2026-12-10; `nexus-0` Ready, `nexus.lab.internal` answers). The first start made `/readyz` fail twice for about 30 s on the shared HDD, then recover. A person created the raw repository `manifests` (write-once), a role and a user for Jenkins, and anonymous access is off (an anonymous request gets 401). Nexus has no SSO: SAML login is a paid-edition feature (Sonatype's documentation; not tested), so it keeps local accounts. One bundle from a Jenkins build was published; manifest publishing is removed from this repo's desired pipeline and the repository/user should be retired only after confirming no consumers. Its volume is in the nightly backup (first run 2026-12-10; restored once into a scratch volume on 2026-12-11, files only) and its reclaim policy is `Retain` (set live, not in git) | `platform/nexus/`, `platform/namespaces/artifacts-guardrails.yaml`, `clusters/homelab/platform/nexus.yaml` |
| Code quality: SonarQube Community Build (own namespace `sonarqube` with a quota, its own PostgreSQL through CloudNativePG, `sonarqube.lab.internal`) | **RUNNING** (synced 2026-12-11; status `UP`, the ingress answers). It needed a person to set one kernel setting on one worker first (its Elasticsearch needs `vm.max_map_count` of 524288 and every worker had 65530) and to label that worker; both are done on `k8s-wrk3` and exist only on the node and in the cluster, not in git. The chart's privileged root init container, which normally sets it, is switched off on purpose (it would need a privileged namespace and changes the whole node from a pod). The start cost the control plane: four isolated `/readyz` failures and two control-plane components restarted, then recovered. Its database joins the nightly backup from the 2026-12-11 04:30 UTC run. The first login was a person's step and is done. Login goes through Keycloak with SAML (this edition has no OpenID Connect; working since 2026-12-11, admin rights from a Keycloak group, the local `admin` kept as break-glass); scanner pipeline is maintained in mnmsw-api-spec | `platform/sonarqube/`, `clusters/homelab/platform/sonarqube.yaml`, `platform/namespaces/sonarqube-guardrails.yaml` |
| CI/CD delivery of microservices (`services/`) | Disabled. Not wired into `clusters/homelab/` | `clusters/homelab/kustomization.yaml` |

### Claims I can make, and claims I should not make

| I can say | I should not say |
|---|---|
| "Argo CD login goes through Keycloak SSO with roles taken from groups. The local admin stays as a tested break-glass." | "SSO everywhere." Grafana's SSO is in git but not live until Grafana is synced; its Keycloak client is in the realm. |
| "Secrets are committed as ciphertext and only this cluster can decrypt them." | "Secrets are rotated." The sealing key renews every 30 days. The secret values do not rotate. |
| "The control plane has three etcd members." | "Highly available." All seven nodes are VMs on one host and one HDD pool. |
| "I measured that the full observability stack did not fit this hardware, removed it, and brought back a lean one in stages, with a stop line." | "I have full observability." Until the observability change is synced: metrics and alerts only, no dashboards, no logs. After: no traces, 3 days of metrics and 7 days of logs, one replica of everything. |
| "Some namespaces have NetworkPolicies, but Flannel does not enforce them." | "The network is segmented." |
| "A nightly backup of three volumes runs, and I restored one of them into a scratch volume and compared its files with the live copy. The first run stalled the control plane for about 45 seconds on the shared disk, and I measured it." | "I have DR." The copy sits in the same cluster on the same host, I did not start Nexus on the restored data, and Jenkins and Keycloak were not restored. |
| "The Kubernetes repo owns the Jenkins controller and GitOps deployment. Job definitions, pipelines and CI tooling live in `mnmsw-api-spec`, the CI repository, and the controller loads the jobs through a seed job. Nexus remains the image registry; the old manifest-bundle publisher has been retired." | "I have production-ready CI/CD." As of 2026-12-12 the seed job's first build failed because Job DSL authorization is not configured; scan, sign and delivery remain unverified. The seed needs a dedicated non-admin identity, and old Jenkins jobs and obsolete Secrets persist until deliberate cleanup. Argo CD, not Jenkins, applies merged Kubernetes changes. |
| "SonarQube signs in through Keycloak with SAML, because that edition has no OpenID Connect, and a Keycloak group gives admin rights. It took two real debugging steps: SonarQube did not know its public address, and a Keycloak mapper sent an attribute with no name, which I found by reading Keycloak's mapper tables." | "SSO everywhere." Nexus Community Edition has none and keeps local accounts. SonarQube's SAML settings live in its database, not in git, and the Keycloak client was built by hand: the block in git matches its mappers but has never been imported. Only one user has signed in, and sign-out is not single. |
| "Everything that runs the platform is in git, except a short list I can name." | "The cluster can be rebuilt from git alone." I have not run a rebuild drill. |

---

## 1. The pitch and the walkthrough

### 60 seconds

> I run a seven-node Kubernetes cluster at home: three control planes and four workers, as VMs on
> one Proxmox host. A public Git repo describes it, Argo CD keeps the cluster matching that repo,
> and I change things by pull request instead of `kubectl apply`.
>
> On top of that I built the pieces a team needs before it hosts anything. Sealed Secrets, so
> secrets can sit in a public repo as ciphertext. cert-manager with a private CA. MetalLB and
> Traefik as the front door, and a small DNS server for an internal zone. Keycloak on a
> single-instance Postgres, so Argo CD login goes through SSO with roles taken from groups. A local
> admin stays as break-glass.
>
> What I learned most from: the control-plane disks are HDDs, etcd fsync was around 44 ms, and
> deploying three phases at once, observability included, made the control plane flap. I measured
> it, tuned etcd, parked the observability stack and wrote down the gate for bringing it back.
>
> It is one host with no real backups yet. It is a learning platform, and I can explain why each
> piece is there and what I would change with a budget.

That is about 165 words, roughly 65 seconds at a calm pace. If you are short on time, drop the
second paragraph's list and keep "Sealed Secrets, private CA, Keycloak SSO".

### 5 minutes

| Time | What I say | What I can open |
|---|---|---|
| 0:00 to 0:40 | **The setup and the one rule.** Seven nodes, one host. One manifest is applied by hand, `bootstrap/root-app.yaml`. After that, a directory deploys only if an Application in `clusters/homelab/` points at it, so adding a file can never change the cluster by accident. | `clusters/homelab/` tree |
| 0:40 to 1:40 | **How change flows and how it is kept safe.** App-of-apps. Two AppProjects are the trust boundaries (`platform`, `workloads`). Sync waves only order the creation of Application objects, so every Application retries until its dependencies exist. `prune: false` and no finalizers, because deleting a namespace or a Longhorn volume is not recoverable. CI: `validate.sh` builds every kustomization and rejects `:latest`, plain Secrets, credential patterns and Applications their project would refuse. `render-charts.sh` renders all 13 pinned charts with my values and schema-checks them. gitleaks scans history. | `scripts/validate.sh` |
| 1:40 to 2:40 | **Secrets, TLS and names.** The repo is public, so Sealed Secrets. I have no domain, so a private CA and `lab.internal`. The reason that shapes everything: when Argo CD logs a user in through Keycloak, the pod itself calls Keycloak with the same HTTPS URL the browser used, so that name must resolve and be trusted from inside a pod. Traefik issues no certificates itself. An Ingress annotation names the `lab-ca` issuer and cert-manager does the rest. | `platform/cert-manager-config/issuers.yaml` |
| 2:40 to 3:40 | **Identity.** Keycloak via its operator, on CloudNativePG (one instance now; it ran three with synchronous replication until I cut it for memory and disk IO). Login flow in one breath: redirect, password at Keycloak, one-time code, the pod swaps code for tokens, reads the `groups` claim, Argo CD maps the group to a role. Deny by default. Local admin kept on a path that depends on none of DNS, the CA, Traefik, Keycloak or Postgres. | `platform/argocd-config/policy.csv` (two lines) |
| 3:40 to 4:40 | **What went wrong.** Slow disks. etcd fsync about 44 ms, the control plane flapping when I deployed everything at once, etcd tuned, observability parked, a staged restore that failed at its first step and was rolled back by a gate I had set. If there is time: Argo CD pruning its own defaults. | `clusters/homelab/platform/seaweedfs.yaml` (the PARKED comment) |
| 4:40 to 5:00 | **Limits and next.** One host, no DR, HDD. With budget: SSD for the control plane first, then backups that leave the cluster, then an enforcing CNI. | `docs/roadmap.md` |

If they interrupt, the two parts to protect are the **pod-to-Keycloak reason** (it explains the
private CA, the DNS server and the CoreDNS edit) and the **disk story** (it is the most honest and
most senior-sounding part of the project).

---

## 2. Architecture

### 2.1 At a glance

```mermaid
flowchart TB
    subgraph host["One Proxmox host, HDD storage"]
        CP["3 control-plane VMs: kube-apiserver, etcd, scheduler, controller-manager"]
        WK["4 worker VMs: workloads and Longhorn volumes"]
    end
    CP --- WK
    subgraph plat["Platform, declared in git"]
        GIT["Argo CD: root plus 28 Applications"]
        NET["MetalLB, Traefik, lab-dns, Tailscale Connector"]
        TLS["cert-manager, private CA, trust-manager"]
        SEC["Sealed Secrets"]
        ID["Keycloak and CloudNativePG"]
    end
    host --> plat
```

Kubernetes is v1.34 (kubeadm; that minor reached end of life on 2026-10-27, see the limits in
[interview-qa.md](interview-qa.md)), the CNI is Flannel, storage is Longhorn. The cluster existed before
this repo: Argo CD managed one Application (`longhorn`), and most other things had been applied by
hand. The repo adopts what was there and adds Phases 1 to 3.

### 2.2 GitOps flow: from git to the cluster

```mermaid
flowchart LR
    A["Branch and edit manifests"] --> B["Local: validate.sh and render-charts.sh"]
    B --> C["Pull request to main"]
    C --> D["CI on the PR: manifests, charts and secrets jobs"]
    D --> E["I review and merge"]
    E --> F[("main on GitHub")]
    F -->|"Argo CD fetches main"| G["root Application, path clusters/homelab"]
    G --> H["2 AppProjects and 28 child Applications"]
    H --> I["Each Application renders a kustomize directory, or a pinned Helm chart plus my values file"]
    I --> J["Cluster"]
    J -.->|"selfHeal puts back anything edited by hand"| I
```

Points to be able to say about this picture:

- **One manifest by hand.** `kubectl apply -f bootstrap/root-app.yaml`. The root uses the `default`
  project because the AppProjects are created by the root itself.
- **Merge rights are deploy rights.** Argo CD applies whatever lands on `main`. That is why the PR
  and the CI checks matter, and why `docs/security.md` says not to auto-merge anything under
  `platform/` or `clusters/`.
- **Helm for third-party software, Kustomize for my own manifests.** For Helm, the chart comes from
  the vendor at a pinned version and the values live in this repo (multi-source Application with
  `$values/...`).
- **Automated vs manual.** In git today, 12 of 29 Applications are manual-sync: the adopted ones that
  needed a diff review first (`namespaces`, `rbac`, `metallb`, `tailscale`, `tailscale-subnet-router`,
  `homepage`), the two that need a human step first (`identity-realm`, `argocd-config`), the native
  admission policies (`admission-policies`, which only warn), and two that are image pulls or heavy installs on the shared HDD, synced by hand when the control plane is
  calm: `jenkins` (~300 MiB) and `nexus` (~480 MiB). (`eck-operator` and `elastic`, the heaviest of
  all at about 1.3 GiB of images, were removed on 2026-12-10.)
- **Waves order creation, not health.** The root app creates Application objects in wave order, but
  it does not wait for a child to be Healthy. What makes that safe is that every Application retries
  (5 attempts, 30 s doubling to 5 min, about 12 minutes in all).

| Wave | Applications |
|---|---|
| -1 | the two AppProjects |
| 0 | namespaces |
| 1 | rbac, prometheus-operator-crds (CRDs only, so ServiceMonitors from earlier components can land) |
| 2 | metallb, tailscale, longhorn, sealed-secrets, cert-manager, metrics-server, cnpg-operator, keycloak-operator, trust-manager |
| 3 | cert-manager-config, traefik, lab-dns, storage-classes, tailscale-subnet-router, homepage |
| 4 | identity (Keycloak and Postgres), seaweedfs (manual) |
| 5 | identity-realm (manual) |
| 6 | argocd-config (manual) |

Trust boundaries (AppProjects):

| Project | May deploy from | May deploy to | Cluster-scoped objects |
|---|---|---|---|
| `platform` | this repo plus a listed set of Helm repositories | any namespace | allowed |
| `workloads` | this repo only | `app-dev`, `app-staging`, `app-prod` only | none; `ResourceQuota` and `LimitRange` are forbidden (the platform owns them) |

`validate.sh` fails a PR if an Application uses a repo or namespace its project would refuse.
Without that check Argo CD would only complain at sync time on the cluster.

### 2.3 Login flow: Argo CD, Keycloak, groups, RBAC

```mermaid
sequenceDiagram
    autonumber
    actor U as Me in a browser
    participant A as argocd-server pod
    participant K as Keycloak pod, realm homelab
    U->>A: open https://argocd.lab.internal
    A-->>U: no session, redirect to Keycloak with client_id argocd
    U->>K: log in, the password goes to Keycloak only
    K-->>U: redirect to /auth/callback with a one-time code
    U->>A: callback with the code
    A->>K: back channel from the pod, code plus client secret
    Note over A,K: the pod must resolve keycloak.lab.internal and trust the lab CA
    K-->>A: ID token and access token carrying a groups claim
    A->>A: verify the token signature against Keycloak's published keys
    Note over A: argocd-rbac-cm maps argocd-admins to role:admin and argocd-readonly to role:readonly, policy.default is empty
    A-->>U: session, UI limited by role
```

Three things to say about it:

1. **Step 5 is pod to Keycloak.** That is why Phase 1 built a private CA and a DNS zone instead of
   using `*.ts.net` names, and why `oidc.config` carries the CA certificate as `rootCA`.
2. **Authorisation lives in the token.** A client-level mapper in the realm puts the user's groups in
   a `groups` claim. Adding someone to `argocd-admins` in Keycloak is the whole access change;
   nothing is edited in Argo CD.
3. **Deny by default.** `policy.default` is empty, so a user who authenticates but is in no mapped
   group can do nothing. The CLI (`argocd login --sso`) uses a separate public client with PKCE.

### 2.4 Network, DNS and TLS: laptop to a service

```mermaid
sequenceDiagram
    autonumber
    participant L as Laptop with Tailscale
    participant T as Tailscale split DNS
    participant R as Subnet router Connector
    participant D as lab-dns at 10.10.10.201
    participant X as Traefik at 10.10.10.200
    participant S as argocd-server pod
    L->>T: look up argocd.lab.internal
    T->>R: only lab.internal queries go to 10.10.10.201, over the advertised route
    R->>D: DNS query
    D-->>L: A record 10.10.10.200
    L->>R: HTTPS to 10.10.10.200 with SNI argocd.lab.internal
    R->>X: traffic reaches Traefik's MetalLB address
    Note over X: MetalLB announces .200 by ARP from a node that runs a Traefik pod
    X-->>L: certificate for argocd.lab.internal signed by lab-ca, trusted because I installed the CA
    X->>S: plain HTTP to the argocd-server Service, matched by the Ingress Host rule
    S-->>L: response through Traefik
```

At home on the LAN the subnet-router hop disappears. The same names and addresses work.

Pods use a different resolver path to reach the same place:

```mermaid
flowchart LR
    P["Pod, for example argocd-server"] -->|"asks cluster CoreDNS for keycloak.lab.internal"| C["kube-system CoreDNS"]
    C -->|"lab.internal stanza forwards to 10.10.10.201, a manual edit that is not in git"| D["lab-dns, 1 replica"]
    D -->|"A record 10.10.10.200"| P
    P -->|"HTTPS, verifies the certificate against lab-ca"| T["Traefik at 10.10.10.200"]
    T --> K["Keycloak Service"]
```

And `kubectl` takes a third path, which is separate from the service path:

```mermaid
flowchart LR
    M["My Mac, kubectl with the admin kubeconfig"] -->|"kubeconfig points at 10.10.10.100:6443"| TS["Tailscale"]
    TS --> C["lan-subnet-router Connector, tag k8s, no auth key"]
    C --> E["kube-apiserver at the control-plane endpoint 10.10.10.100"]
    G["A person in a Tailscale group"] -->|"kube-apiserver ProxyGroup, mode auth"| PG["homelab-cluster ProxyGroup, 2 replicas"]
    PG -->|"calls the API as that person's Tailscale groups"| R["kube-apiserver, RBAC bindings from platform/rbac decide"]
```

Things to be able to say about the network:

- **Who owns which address.** The MetalLB pool is `10.10.10.200` to `.220` with `autoAssign: false`.
  `.200` is Traefik, `.201` is lab-dns, `.202` to `.207` are spare. The Connector advertises
  `10.10.10.200/29` plus the control-plane endpoint `10.10.10.100/32`.
- **TLS ends at Traefik.** Inside the cluster Argo CD (`server.insecure`) and Keycloak speak plain
  HTTP. One certificate path, one place to renew. Re-encrypting to the pod is the next step up.
- **One issuer, one annotation.** An Ingress names `cert-manager.io/cluster-issuer: lab-ca`.
  Moving to a real domain would change that annotation and the issuer, not the Ingresses' structure.
- **lab-dns is authoritative for `lab.internal` only.** It answers every name under the zone with
  `10.10.10.200`, answers AAAA and other record types with "no data" so clients do not wait for a
  timeout, and refuses everything else so it cannot be used as an open resolver.
- **The Tailscale Ingresses still exist** for things I only reach myself. `argocd-mobility` is the
  break-glass path to Argo CD.
- **Nodes advertise their Tailscale address as `InternalIP`** (the pod overlay runs on the LAN).
  metrics-server and Prometheus therefore reach kubelets across the tailnet, and a Tailscale ACL that
  blocks pod-to-node traffic would break `kubectl top`. The docs list this as the first thing to check.
