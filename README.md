# mnmsw-k8s

Kubernetes GitOps and CD repository for the homelab cluster. Argo CD reconciles the desired state
from `main`; cluster changes are reviewed through pull requests.

This repository owns Kubernetes Applications, Helm values, Kustomize overlays, sealed cluster
secrets, and scripts that validate or promote deployed image digests. It is not the CI repository.

- The CI repository, strictly for CI: the CI/CD pipelines, the Jenkins job definitions and seed job, the CI tool
  images, and the small sample service those pipelines build, scan and sign:
  [mnmsw-api-spec](https://github.com/iam-sebastien/mnmsw-api-spec)
- Infrastructure underneath the cluster:
  [mnmsw-infra](https://github.com/iam-sebastien/mnmsw-infra)

The Jenkins controller deployment and cluster-specific configuration stay here. Jenkins job
definitions and pipeline code are maintained in the CI repository, `mnmsw-api-spec`.

Run `./scripts/validate.sh` and `./scripts/render-charts.sh` before opening a pull request.
