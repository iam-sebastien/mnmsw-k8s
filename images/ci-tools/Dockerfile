# The tools the repository's own checks need, in one image, so a Jenkins agent pod can run them without
# installing anything at build time (no apt, no downloads, nothing to fail halfway through a pipeline).
#
# What needs what:
#   scripts/validate.sh       kubectl (it bundles kustomize), ruby (the AppProject check), bash and coreutils
#   scripts/render-charts.sh  helm and kubeconform, plus network access to the chart repositories
#   gitleaks                  the same secret scan the GitHub `secrets` job runs, over the whole history
#   git, curl                 checkout, and fetching what the checks above fetch
#
# Every binary is pinned by version AND sha256, so a moved tag or a tampered release cannot change what runs
# here; the base image is pinned by digest. Bump a version together with its checksum (the release page
# publishes both). kubectl is the cluster's minor (1.34); helm is the one the charts were validated with.
#
# Built for amd64 only: every node of this cluster is amd64, and so are the GitHub runners that build it.
# The image tag in the Jenkinsfile is derived from this file (scripts/ci-tools-image-tag.sh), and
# scripts/validate.sh fails if they drift apart.
# debian:trixie-slim
FROM docker.io/library/debian@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0

ARG KUBECTL_VERSION=v1.34.13
ARG KUBECTL_SHA256=b4bb494e9466a7a94bb851414548bc0d3e2f8da90757e6eccc3371e648648591
ARG HELM_VERSION=v4.3.2
ARG HELM_SHA256=d1c0278d46beab79582d7e50f5b3dc206944ba8e577cde618513fd07daa53983
ARG KUBECONFORM_VERSION=v0.8.0
ARG KUBECONFORM_SHA256=9bc2bffbf71f261128533edaf912153948b7ff238f9a531ae6d34466ec287883
ARG GITLEAKS_VERSION=8.30.1
ARG GITLEAKS_SHA256=551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl git ruby \
 && rm -rf /var/lib/apt/lists/*

RUN set -eux; cd /tmp; \
    curl -fsSLO "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl"; \
    echo "${KUBECTL_SHA256}  kubectl" | sha256sum -c -; \
    install -m 0755 kubectl /usr/local/bin/kubectl; \
    \
    curl -fsSLO "https://get.helm.sh/helm-${HELM_VERSION}-linux-amd64.tar.gz"; \
    echo "${HELM_SHA256}  helm-${HELM_VERSION}-linux-amd64.tar.gz" | sha256sum -c -; \
    tar -xzf "helm-${HELM_VERSION}-linux-amd64.tar.gz" -C /usr/local/bin --strip-components=1 linux-amd64/helm; \
    \
    curl -fsSL -o kubeconform.tgz "https://github.com/yannh/kubeconform/releases/download/${KUBECONFORM_VERSION}/kubeconform-linux-amd64.tar.gz"; \
    echo "${KUBECONFORM_SHA256}  kubeconform.tgz" | sha256sum -c -; \
    tar -xzf kubeconform.tgz -C /usr/local/bin kubeconform; \
    \
    curl -fsSL -o gitleaks.tgz "https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/gitleaks_${GITLEAKS_VERSION}_linux_x64.tar.gz"; \
    echo "${GITLEAKS_SHA256}  gitleaks.tgz" | sha256sum -c -; \
    tar -xzf gitleaks.tgz -C /usr/local/bin gitleaks; \
    \
    rm -rf /tmp/*; \
    kubectl version --client; helm version --short; kubeconform -v; gitleaks version; ruby -v

# Same uid as the Jenkins agent container (1000), so both write the shared workspace volume without
# permission games. HOME must exist and be writable: helm keeps its cache there.
RUN useradd --uid 1000 --create-home --shell /bin/bash ci
USER 1000
ENV HOME=/home/ci
WORKDIR /home/ci
