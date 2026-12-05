# Kubernetes access model (Tailscale identity -> RBAC)

All human access to the cluster is **group based**. Nobody is bound to Kubernetes RBAC as an
individual, and no long-lived kubeconfig certificates are handed out.

```
Engineer -> Tailscale login -> Tailscale group -> kube-apiserver proxy -> Kubernetes RBAC
```

The proxy is the `ProxyGroup` in [`platform/tailscale`](../platform/tailscale/proxygroup-homelab-cluster.yaml)
(`type: kube-apiserver`, `mode: auth`). It impersonates the caller's Tailscale groups, and the
bindings in [`platform/rbac`](../platform/rbac) turn those groups into permissions.

## What each group can do

| Tailscale group | Where | Kubernetes role |
|---|---|---|
| `group:platform-admins` | cluster-wide | `cluster-admin` |
| `group:readonly` | cluster-wide | `view` |
| `group:sre` | `app-dev`, `app-staging` | `edit` |
| `group:sre` | `app-prod`, `gitops-system`, `logging`, `monitoring` | `admin` |
| `group:developers` | `app-dev`, `app-staging` | `edit` |
| `group:developers` | `app-prod`, `gitops-system`, `logging`, `monitoring` | `view` |

Files: [`platform/rbac/cluster/`](../platform/rbac/cluster) for the cluster-wide bindings and
[`platform/rbac/namespaces/<namespace>/`](../platform/rbac/namespaces) for the per-namespace ones.

Keep `group:platform-admins` very small. Everything else is deliberately unable to change RBAC,
nodes, CRDs or other namespaces.

## Prerequisites in the tailnet

The four groups must exist in the Tailscale policy file, and a grant must give them the
`tailscale.com/cap/kubernetes` capability on the `tag:k8s` proxy devices, with `impersonate.groups`
set to the group names used in the bindings (`group:platform-admins`, ...). Without that grant the
groups never reach Kubernetes and the only way in is the original admin kubeconfig. Check the
exact grant syntax against the current Tailscale docs; this repo does not manage the tailnet policy.

## Onboarding an engineer

1. In the Tailscale admin console (Access Controls -> Groups) add their identity to the right group.
   This is the only infrastructure-side step.
2. They install Tailscale and sign in with that identity; `tailscale status` should show the
   cluster proxy devices.
3. They fetch a kubeconfig context:
   ```bash
   tailscale configure kubeconfig homelab-cluster.<tailnet>.ts.net
   kubectl config use-context homelab-cluster.<tailnet>.ts.net
   ```
4. They verify their level:
   ```bash
   kubectl auth can-i get pods -A
   kubectl auth can-i delete pods -n app-prod
   ```
   If the answer is wrong, fix the Tailscale group membership, never add a Kubernetes binding.

## Offboarding

Remove the person from every group (and optionally remove their device) in the Tailscale
console. Access ends immediately and no Kubernetes change is needed.

## Auditing

```bash
kubectl get clusterrolebinding,rolebinding -A -o wide | grep -i "group:"
```

In Tailscale, review group membership under Access Controls -> Groups.

## Rules

- Access is granted through Tailscale groups only.
- Every RBAC change goes through a pull request (`platform/rbac`); Argo CD applies it.
- Never grant a service account or user `cluster-admin` "temporarily".
