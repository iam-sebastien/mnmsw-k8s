# mnmsw-k8s

GitOps repository for the homelab Kubernetes cluster (3 control-plane + 4 worker nodes, reached
over Tailscale). **Argo CD** reconciles the cluster from the `main` branch of this repo;
changes are made by pull request, not with `kubectl apply`.

The application source and its pipelines (build, test, scan, sign, deliver) live in
[mnmsw-api-spec](https://github.com/iam-sebastien/mnmsw-api-spec), and the Terraform for the layer
under the cluster in [mnmsw-infra](https://github.com/iam-sebastien/mnmsw-infra). This repo holds the
cluster's desired state and the tooling that edits and checks it.

## Layout

```
bootstrap/          The one manifest applied by hand: the root Argo CD Application
clusters/homelab/   WHAT IS ENABLED on this cluster: Argo CD projects and Applications
  projects/           AppProjects (trust boundaries: `platform`, `workloads`)
  platform/           one Application per platform component
  apps/               one Application per cluster app (homepage)
  services/           the per-environment Applications (dev, staging, prod) that deliver the sample app
platform/           Cluster platform config (kustomize / Helm values)
  namespaces/         namespaces + Pod Security labels
  rbac/               group-based RBAC (see docs/rbac.md)
  metallb/            address pool
  tailscale/          kube-apiserver ProxyGroup
  longhorn/           Helm values for the Longhorn chart
apps/               Kustomize apps:   <app>/base + <app>/overlays/<env> (homepage, mnmsw-sample-app)
services/envs/      one Application per environment for the sample app (dev, staging, prod)
scripts/            validate.sh (the CI check), promote-image.sh and wait-for-promotion.sh (the
                    pipeline's deploy step), seal-*.sh (encrypt a secret for this cluster)
images/             Dockerfile of the CI tools image (the Jenkins controller image is built in mnmsw-api-spec)
docs/               bootstrap, roadmap, security, rbac, upgrades, interview guide
Jenkinsfile, Jenkinsfile.security
                    the CI of this repository itself (manifest checks; Trivy and SonarQube)
.github/workflows/  the same manifest checks on GitHub, and the CI tools image build
```

**The rule that ties it together:** a directory only gets deployed if an Application in
`clusters/homelab/` points at it. A directory that exists but isn't referenced is "available,
not deployed", so adding a file can never change the cluster by accident.

## What lives where

| Repository | Holds | Does not hold |
|---|---|---|
| [mnmsw-api-spec](https://github.com/iam-sebastien/mnmsw-api-spec) | the app's source, tests and Dockerfile, its two pipelines (`Jenkinsfile`, `Jenkinsfile.deliver`), and the build of the Jenkins controller image (`images/jenkins-controller`) | cluster manifests |
| **mnmsw-k8s** (this one) | what the cluster should run: Argo CD Applications, Helm values, Kustomize overlays, sealed secrets, and the scripts that edit and check them | application source |
| [mnmsw-infra](https://github.com/iam-sebastien/mnmsw-infra) | Terraform for the layer under the cluster | cluster manifests, application source |

The two Jenkinsfiles in this repo are not the app's pipelines: they are this repo's own CI. A delivery run
in `mnmsw-api-spec` ends by opening a pull request here that changes one `digest:` line, and merging that
pull request is the deploy. The promotion scripts live here, not next to the app, on purpose: `main` here is
protected and needs a review, so changing how production is written to takes a reviewed change.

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
