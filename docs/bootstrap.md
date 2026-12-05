# Bootstrapping: putting this repo in charge of the cluster

Argo CD is already running in `gitops-system` and manages one Application today (`longhorn`).
This procedure makes this repo the source of truth for the platform, **adopting what already
exists** and changing as little as possible on the first pass.

Nothing here has been applied for you. Every command below is for you to run, in order.

## 0. Before anything else

- [x] **Retire the plain-text Tailscale auth key.** Done 2026-12-05: the `kube-system` subnet
      router was replaced by an operator-managed `Connector` (no auth key) and its key revoked.
      The key that was once committed to git had already expired. See [security.md](security.md).
- [ ] Decide whether the GitHub repo is public or private (affects step 2).
- [ ] Review the restructure on this branch, then merge to `main`. Argo CD tracks `main`,
      so nothing below works until the files are on `main`.

```bash
git status                 # review renames (R) and the removals
./scripts/validate.sh      # must print ALL CHECKS PASSED
```

## 1. Give Argo CD read access to the repo (only if the repo is private)

In the Argo CD UI: **Settings -> Repositories -> Connect Repo**, HTTPS with a fine-grained
read-only personal access token (Contents: read), or SSH with a deploy key. Do it in the UI so
the token never lands in shell history, and never commit it.

## 2. Apply the root Application

```bash
kubectl apply -f bootstrap/root-app.yaml
```

The root app syncs `clusters/homelab/`, which creates two AppProjects and seven Applications
(`platform-namespaces`, `platform-rbac`, `metallb-config`, `tailscale-config`, `longhorn`,
`tailscale-subnet-router`, `homepage`). It creates **Application objects only**; all of them
except `longhorn` are set to manual sync, so nothing in the cluster changes yet.
`tailscale-subnet-router` needs nothing created first (no Secret): its `Connector` was already
applied by hand from this same manifest during the key retirement, so syncing it only adopts it
(row 6 in step 3; details in
[platform/tailscale-subnet-router/README.md](../platform/tailscale-subnet-router/README.md)).

```bash
kubectl -n gitops-system get applications      # expect most to show OutOfSync / Missing
```

`longhorn` is automated and should go Synced/Healthy. The *Application object* changes (project
`default` -> `platform`, values read from `platform/longhorn/values.yaml` instead of inline,
`prune: true` -> `false`), but the rendered Longhorn resources must not: the values are the same
single value it was installed with. If its App Diff shows resource changes, stop and compare
`platform/longhorn/values.yaml` with the live release before going on.

## 3. Review each diff, then sync, in this order

Use the UI (App -> **App Diff**, then **Sync**) or the CLI (`brew install argocd`, then
`kubectl config set-context --current --namespace=gitops-system` and `argocd ... --core`).

| # | Application | What you should see in the diff | Risk |
|---|---|---|---|
| 1 | `platform-rbac` | **No diff.** These bindings were applied by hand earlier | none |
| 2 | `platform-namespaces` | PSA labels on `app-dev/staging/prod`; new empty namespaces `platform`, `security-system`, `storage-system` | low (nothing runs in `app-*`) |
| 3 | `tailscale-config` | One line: a stray `app: tailscale-subnet-router` label on the live ProxyGroup (left over from the old kustomization) is removed. Spec is identical | none, but it is your way in, so read the diff |
| 4 | `metallb-config` | New `IPAddressPool` + `L2Advertisement`. `ingress-nginx` then gets an external IP | low; confirm `10.10.10.200-220` is free on your LAN first |
| 5 | `homepage` | Brand-new objects in `platform` (see below) | low; runs beside the old copy |
| 6 | `tailscale-subnet-router` | **No spec diff.** The `Connector` is already live; Argo CD just starts tracking it | none, but it carries your `kubectl` access to `10.10.10.100`, so read the diff |

For anything with an unexpected diff, don't sync. Fix the repo or the live object first.

After steps 1-3 look right, switch those Applications to automated by uncommenting the
`automated:` block noted in each file under `clusters/homelab/platform/`. Keep `prune: false`
for namespaces and RBAC.

## 4. Homepage cutover (migration from `default` to `platform`)

The live homepage is in `default`, runs the Techno Tim default config, and is exposed as
`default-homepage-ingress.<tailnet>.ts.net`. The repo version lives in `platform`, uses your
recovered config, and is exposed as `homepage.<tailnet>.ts.net`. Both can run side by side.

1. Sync `platform-namespaces` (creates `platform`), then sync `homepage`.
2. Wait for it, then open the new URL:
   ```bash
   kubectl -n platform rollout status deploy/homepage
   kubectl -n tailscale get pods | grep homepage      # a new tailscale proxy pod appears
   ```
   HTTPS must be enabled for your tailnet (Tailscale admin -> DNS -> HTTPS Certificates), as it
   already is for your other `https://...ts.net` links.
3. If a widget needs an API key, create `homepage-secret` in `platform` (template:
   `apps/homepage/overlays/prod/homepage-secret.example.yaml`) and restart the Deployment.
   Your recovered `homepage-secret.yaml` held URLs only, and those now live in `homepage.env`.
   (This repo never read the live Secret, so check it for anything else before step 4 deletes it.)
4. When satisfied, remove the old copy:
   ```bash
   kubectl -n default delete deployment,service,configmap,serviceaccount,ingress -l app.kubernetes.io/name=homepage
   kubectl -n default delete secret homepage-secret       # only after copying any real values
   ```
   The `homepage` ClusterRole/ClusterRoleBinding are shared by both copies. Argo CD takes them
   over in step 1 (the binding now points at the `platform` ServiceAccount), so don't delete them.
5. Turn on `automated: { prune: true, selfHeal: true }` in `clusters/homelab/apps/homepage.yaml`.

Rollback at any point before step 4: delete the new Application's objects, and the old copy is
still serving.

## Day-2: how changes happen now

```
branch -> edit manifests -> ./scripts/validate.sh -> PR (CI: validate) -> merge to main -> Argo CD syncs
```

- Never `kubectl edit` a managed object; `selfHeal` will revert it.
- To enable something that exists but isn't deployed, add its Application under
  `clusters/homelab/` and list it in that directory's `kustomization.yaml`.
- To retire something: remove it from `clusters/homelab/`, then delete the Application by hand
  (`prune: false` means Argo CD will not do it for you).
