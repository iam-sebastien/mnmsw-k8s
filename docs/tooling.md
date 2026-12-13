# Repository tooling

The repository exposes a small, repeatable command surface:

```bash
make test       # local shell and script tests
make validate   # Kustomize builds and repository policy checks
make render     # Helm rendering and schema validation
make policy-test # server-side admission-policy fixture test
```

`make test` is designed to run without a Kubernetes cluster. `make validate` needs `kubectl` with
Kustomize support and Ruby for the AppProject check. `make render` needs Helm, `curl` and
`kubeconform`. `make policy-test` needs a reachable Kubernetes API with the repository's admission
policies installed.

CI runs the local test and validation targets. Tool versions used by CI should be updated as
reviewed changes, not silently pulled from a moving `latest` tag.
