# mnmsw-k8s

GitOps repository for the homelab Kubernetes cluster (3 control-plane + 4 worker nodes, reached
over Tailscale). **Argo CD** reconciles the cluster from the `main` branch of this repo;
changes are made by pull request, not with `kubectl apply`.

The CI half of the pipeline (build, test, push images) lives in
[mnmsw-api-spec](https://github.com/Sebastine-Atemnkeng/mnmsw-api-spec). This repo is CD only.

## Layout

```
bootstrap/          The one manifest applied by hand: the root Argo CD Application
clusters/homelab/   WHAT IS ENABLED on this cluster: Argo CD projects and Applications
  projects/           AppProjects (trust boundaries: `platform`, `workloads`)
  platform/           one Application per platform component
  apps/               one Application per cluster app (homepage)
  services/           per-environment microservice Applications (disabled for now)
platform/           Cluster platform config (kustomize / Helm values)
  namespaces/         namespaces + Pod Security labels
  rbac/               group-based RBAC (see docs/rbac.md)
  metallb/            address pool
  tailscale/          kube-apiserver ProxyGroup
  longhorn/           Helm values for the Longhorn chart
apps/               Kustomize apps:   <app>/base + <app>/overlays/prod
services/           CI/CD-delivered microservices (users, payments)
  charts/             Helm charts (+ Argo CD Image Updater write-back files)
  envs/<env>/<svc>/   one Application manifest per service per environment
scripts/            validate.sh (runs in CI), gitops.py (promotion PRs)
docs/               bootstrap, roadmap, security, rbac
archive/            Retired or never-deployed material. Not deployed, safe to delete
```

**The rule that ties it together:** a directory only gets deployed if an Application in
`clusters/homelab/` points at it. A directory that exists but isn't referenced is "available,
not deployed", so adding a file can never change the cluster by accident.

## Conventions

- **Kustomize** for our own manifests, **Helm** for third-party software. For Helm, the chart
  comes from the vendor and the values live in this repo (`platform/<name>/values.yaml`).
- **Namespaces and RBAC are owned by the platform** (`platform/`); workloads never create them.
- **No secrets in git.** Commit them encrypted or reference an external store. `docs/security.md`.
- **Pin images** by digest or exact version. No `:latest`. `scripts/validate.sh` enforces this.
- **Argo CD runs in `gitops-system`** (not `argocd`).
- **Cascade deletion is opt-in.** Platform Applications have no `resources-finalizer` and no
  `prune`, because pruning a namespace or Longhorn volume is not recoverable.

## Everyday commands

```bash
./scripts/validate.sh                     # build every kustomization + policy checks (same as CI)
kubectl kustomize apps/homepage/overlays/prod   # see exactly what Argo CD will apply
```

## Where to go next

| I want to... | Read |
|---|---|
| Put this repo in charge of the cluster for the first time | [docs/bootstrap.md](docs/bootstrap.md) |
| Decide what to deploy next | [docs/roadmap.md](docs/roadmap.md) |
| Handle secrets / the leaked-key cleanup | [docs/security.md](docs/security.md) |
| Give someone cluster access | [docs/rbac.md](docs/rbac.md) |
