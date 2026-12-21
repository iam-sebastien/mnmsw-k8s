# Repository architecture

This repository is the Kubernetes desired-state repository for the homelab cluster. It is not the
application source repository and it does not build application images.

## 30-second mental model

```mermaid
flowchart LR
    Dev[Developer] --> AppRepo[mnmsw-api-spec<br/>source + CI]
    AppRepo --> Image[Signed immutable<br/>container image]
    Image --> PR[Promotion PR<br/>in mnmsw-k8s]
    PR --> Main[main branch<br/>desired state]
    Main --> Argo[Argo CD<br/>reconciler]
    Argo --> K8s[Kubernetes cluster]
    K8s --> User[Users and services]
    K8s --> Obs[Metrics, logs,<br/>traces and alerts]
```

> CI proves that an artifact is safe to deploy. Git records where it should be deployed. Argo CD
> makes the cluster match Git. Kubernetes runs it. Observability tells us whether it worked.

## What happens, why it exists, and when it runs

| Stage | Tool or location | What it does | Why it exists | When it runs |
| --- | --- | --- | --- | --- |
| 1. Source | `mnmsw-api-spec` | Stores application code and CI | Separates application delivery from cluster state | Developer change |
| 2. Build | Jenkins/CI | Builds the container image | Produces a deployable artifact | Every application release |
| 3. Verify | CI scanners and signing | Tests, scans, signs and attests the image | Prevents unverified artifacts from being promoted | Before dev promotion |
| 4. Promote | `scripts/promote-image.sh` | Changes one environment digest and opens a PR | Makes deployment approval auditable and reversible | After CI succeeds |
| 5. Review | GitHub pull request | Reviews the desired-state change: dev is approved and auto-merged by `.github/workflows/promote-dev.yaml`, staging and prod by a person | Separates “built” from “approved for environment” | Before merge |
| 6. Reconcile | Argo CD | Compares Git with Kubernetes and applies differences | Makes Git the source of truth | After merge and continuously |
| 7. Admit | Kubernetes policies and Kyverno | Checks workload safety and trust | Stops unsafe resources at the API boundary | During create/update |
| 8. Run | Kubernetes, containerd and nodes | Schedules and starts containers | Provides the runtime platform | After admission |
| 9. Observe | Prometheus, Grafana, Loki, Tempo and Alloy | Collects health signals | Shows whether the change is healthy | Continuously |
| 10. Recover | Velero, Longhorn and runbooks | Restores state after failure | Limits data loss and downtime | During drills or incidents |

## The repository map

```mermaid
flowchart TB
    Root[bootstrap/root-app.yaml<br/>manual bootstrap only]
    Root --> Cluster[clusters/homelab/<br/>cluster composition]
    Cluster --> Projects[projects/<br/>Argo CD boundaries]
    Cluster --> Platform[platform/<br/>shared platform services]
    Cluster --> Apps[apps/<br/>workload manifests]
    Cluster --> Services[services/<br/>environment Applications]
    Platform --> Security[RBAC, policies,<br/>sealed secrets]
    Platform --> Observability[metrics, logs,<br/>traces and alerts]
    Platform --> Storage[storage, backups<br/>and recovery]
    Apps --> Base[base/<br/>shared workload shape]
    Apps --> Overlays[overlays/<br/>dev, staging, prod differences]
    Services --> ArgoApps[Argo CD Applications<br/>targeting each overlay]
    Scripts[scripts/<br/>promotion and operations] --> Apps
    Tests[tests/<br/>local and policy tests] --> Scripts
    Docs[docs/<br/>architecture and runbooks]
```

### Directory decision rule

```text
Is it below Kubernetes?
  └─ Yes → mnmsw-infra

Is it application source, tests, or image-building logic?
  └─ Yes → mnmsw-api-spec

Is it Kubernetes desired state, an Argo Application, policy, or recovery procedure?
  └─ Yes → this repository
```

## GitOps reconciliation loop

```mermaid
sequenceDiagram
    participant Git as GitHub main
    participant Argo as Argo CD
    participant API as Kubernetes API
    participant Policy as Admission policies
    participant Runtime as Scheduler/containerd
    participant Obs as Observability
    Git->>Argo: Desired state changes after merge
    Argo->>API: Apply manifests
    API->>Policy: Validate resources
    Policy-->>API: Allow or reject
    API-->>Argo: Resource status
    API->>Runtime: Schedule allowed workloads
    Runtime-->>API: Ready / failed status
    Obs->>API: Collect health signals
    Obs-->>Argo: Health becomes visible
    Argo-->>Git: No write-back; Git remains source of truth
```

```text
Git commit       = desired state
Argo sync        = reconciliation attempt
Kubernetes Ready = workload condition
User traffic     = business outcome
```

An Argo sync can succeed while the application is unhealthy. Deployment completion also requires
rollout health and an application-level health check.

## Environment promotion

```mermaid
flowchart LR
    Build[Build image] --> Scan[Test + scan]
    Scan --> Sign[Sign digest<br/>and create provenance]
    Sign --> DevPR[Dev promotion PR]
    DevPR --> Dev[app-dev]
    Dev --> DevCheck[Health and smoke checks]
    DevCheck --> StagePR[Staging promotion PR]
    StagePR --> Stage[app-staging]
    Stage --> StageCheck[Health + security test]
    StageCheck --> Approval[Human approval]
    Approval --> ProdPR[Production promotion PR]
    ProdPR --> Prod[app-prod]
    Prod --> ProdCheck[Health, SLOs<br/>and alert watch]
    ProdCheck -. failure .-> Rollback[PR restores<br/>previous digest]
```

`scripts/promote-image.sh` enforces the parts that can be proven from this repository:

- The digest is immutable and correctly formed.
- Staging receives the digest already held by dev.
- Production receives the digest already held by staging.
- Promotion uses a branch and pull request rather than writing to `main`.

The CI repository provides the rest of the evidence: tests, scanning, signing, provenance and
application-specific release checks.

## What an Argo CD Application means

```mermaid
flowchart TB
    RootApp[root Application] --> PlatformApps[platform Applications]
    RootApp --> ServiceApps[services Applications]
    ServiceApps --> DevApp[mnmsw-sample-app-dev<br/>apps/.../overlays/dev]
    ServiceApps --> StageApp[mnmsw-sample-app-staging<br/>apps/.../overlays/staging]
    ServiceApps --> ProdApp[mnmsw-sample-app-prod<br/>apps/.../overlays/prod]
    DevApp --> DevNS[namespace app-dev]
    StageApp --> StageNS[namespace app-staging]
    ProdApp --> ProdNS[namespace app-prod]
```

For each Argo CD `Application`, learn these five fields first:

1. `source.repoURL`: where the desired state comes from.
2. `source.path`: which directory is rendered.
3. `targetRevision`: which Git revision is used.
4. `destination.namespace`: where objects are created.
5. `syncPolicy`: whether Argo syncs, self-heals and prunes automatically.

## Request and runtime path

```mermaid
flowchart LR
    Client[Client] --> Ingress[Ingress / Traefik]
    Ingress --> Service[Kubernetes Service]
    Service --> Pod[Application Pod]
    Pod --> Runtime[containerd]
    Runtime --> Registry[registry.lab.internal]
    Pod --> DB[Database or PVC]
    Pod --> Telemetry[Alloy / metrics / logs / traces]
```

Image pulls happen through the node runtime, not through a Kubernetes pod. The node therefore needs
registry name resolution, the private CA in containerd's trust directory, a `hosts.toml` pointing
containerd at that CA, an active containerd 2.x `config_path`, and registry credentials from the
workload's pull secret.

### Homepage authentication boundary

The Homepage prod overlay adds oauth2-proxy between Traefik and the existing
Homepage Service. `homepage.lab.internal` requires Keycloak's
`platform-lab-ops-readonly` group; the direct Tailscale hostname remains the selected
tailnet-ACL-controlled break-glass route. The proxy has no Kubernetes credentials,
uses a fixed HTTPS callback and verifies Keycloak using trust-manager's lab CA.

This is prepared desired state, not a claim that the live gate is active. The
existing realm requires day-2 client/group setup before deployment. See
[Homepage Keycloak activation and evidence](runbooks/homepage-keycloak.md).

## Failure and recovery loop

```mermaid
flowchart TD
    Change[Change merged] --> Sync[Argo sync]
    Sync --> Admit{Admission allows?}
    Admit -- No --> GitFix[Fix Git and open PR]
    Admit -- Yes --> Rollout[Rollout]
    Rollout --> Healthy{Healthy?}
    Healthy -- Yes --> Observe[Observe metrics, logs,<br/>traces and alerts]
    Healthy -- No --> Diagnose[Check Application,<br/>events, logs and runtime]
    Diagnose --> Rollback[Rollback digest or revert PR]
    Rollback --> Sync
    Observe --> Incident{Incident?}
    Incident -- No --> Done[Release complete]
    Incident -- Yes --> Diagnose
```

Use this order during an incident:

```text
1. Argo Application status
2. Kubernetes events
3. Deployment and Pod status
4. Container logs
5. Node and containerd logs
6. Registry, storage, network and certificate paths
7. Git diff and last known-good digest
```

## Tool map for interviews

| Tool | Layer | Question it answers |
| --- | --- | --- |
| GitHub | Source and approval | Who changed the desired state and why? |
| GitHub Actions | Repository CI | Does the repository still render and pass checks? |
| Jenkins | Application CI/CD | Was the application artifact built, tested and signed? |
| Helm | Packaging | How are complex third-party platform components templated? |
| Kustomize | Composition | How do environment overlays change a common base? |
| Argo CD | Reconciliation | Does the cluster match Git? |
| Kubernetes API | Control plane | Is this resource valid and admitted? |
| Kyverno / CEL | Policy | Is this workload allowed by platform rules? |
| containerd | Node runtime | Can the node pull and run the image? |
| Longhorn | Persistent storage | How are volumes replicated and snapshotted? |
| Velero | Kubernetes recovery | How are objects and volume restores coordinated? |
| Prometheus | Metrics | Is the system meeting its health and SLO signals? |
| Loki | Logs | What did the components report? |
| Tempo | Traces | Where did a request spend time? |
| Grafana | Visualization | Can operators see the system's condition? |

## How to study this repository

Read in this order:

1. `README.md`
2. `docs/architecture.md` (this file)
3. `bootstrap/root-app.yaml`
4. `clusters/homelab/kustomization.yaml`
5. `clusters/homelab/platform/kustomization.yaml`
6. `clusters/homelab/services/kustomization.yaml`
7. One platform Application and one workload Application
8. The corresponding app base and environment overlay
9. `scripts/promote-image.sh`
10. `docs/release-contract.md`
11. `docs/runbooks/restore.md`

For every resource, answer:

```text
Who creates it?
What depends on it?
What does it create?
What happens if it is unavailable?
How is it observed?
How is it rolled back or restored?
```

## Directory responsibilities

| Directory | Responsibility |
| --- | --- |
| `bootstrap/` | The one manifest applied manually to establish the Argo CD root Application |
| `clusters/` | Cluster composition and Argo CD Applications |
| `platform/` | Shared cluster services, policies, RBAC and operators |
| `apps/` | Workload bases, overlays and workload-owned configuration |
| `services/` | Per-environment Argo CD Application definitions |
| `scripts/` | Small, auditable operational and promotion helpers |
| `tests/` | Local tests and Kubernetes admission-policy fixtures |
| `docs/` | Architecture, decisions, operations and recovery procedures |

`mnmsw-infra` owns infrastructure below Kubernetes, such as node operating-system configuration,
containerd, disks and networking. Host changes should be automated there rather than performed by
SSH as a normal deployment mechanism.

## Reconciliation contract

`bootstrap/root-app.yaml` is the only intended manual apply. After bootstrap, a change reaches the
cluster by merging a reviewed pull request to `main`. Argo CD then compares Git's desired state with
the live cluster and applies the difference. A manual emergency change is temporary and must be
followed by either a Git change or an explicit rollback.

Environment behavior is intentionally different:

- Dev and staging use automated sync, pruning and self-healing.
- Production uses automated sync and self-healing, but does not automatically prune.
- Image promotion changes one immutable digest in one environment overlay.

## Boundaries and current limitations

The three environments currently use namespaces in one cluster. That demonstrates promotion and
reconciliation, but it is not equivalent to separate production infrastructure or failure domains.
The repository also depends on the CI repository for image build, scan and signing evidence. The
promotion contract is documented in `docs/release-contract.md`.
