# Subnet router (Tailscale `Connector`)

Makes `10.10.10.100/32` reachable from every device on the tailnet, even when you're away from
home. That address is the cluster's **control-plane endpoint** (`controlPlaneEndpoint:
10.10.10.100:6443` in the kubeadm config, answering on 22 and 6443), and the kubeconfig on the
admin Mac points at it. So this route is the path `kubectl` takes from outside the LAN: treat a
change to it as a change to your own access, and keep the rollback in mind.

It is one operator-managed resource, [`connector.yaml`](connector.yaml). **There is no auth key,
no Secret and no Deployment to maintain.**

## Why a Connector instead of a Deployment

The first version of this router was a hand-applied Deployment in `kube-system`. It logged in
with a long-lived **auth key written as a plain env var**, so anyone allowed to `get deployments`
(including `group:readonly`) could read a credential that adds devices to your tailnet.

The obvious fix is "put the key in a Secret", but that only moves the problem: you still have a
reusable secret to create, rotate every 90 days, back up, and keep out of git. The Tailscale
operator is already installed and already holds its own OAuth client, so it can mint a short-lived
key for each pod itself. Letting it own the router removes the secret instead of guarding it.

| | hand-made Deployment | `Connector` |
|---|---|---|
| Credential | reusable auth key (<=90 days) | none stored; operator mints per pod |
| Rotation | manual, calendar reminder | n/a |
| Readable by `group:readonly` | yes (env var) | nothing to read |
| Image | whatever you pinned | the operator pins it (same version as the operator) |
| Device identity | tied to a person's login | tagged `tag:k8s`, key expiry disabled |

## What is deployed

```bash
kubectl get connector lan-subnet-router        # ConnectorReady, SUBNETROUTES 10.10.10.100/32
kubectl -n tailscale get sts,pods | grep lan-subnet-router
kubectl -n tailscale logs sts/ts-lan-subnet-router-<suffix> --tail=20
```

The operator creates a StatefulSet `ts-lan-subnet-router-*` in the `tailscale` namespace
(next to the other `ts-*` proxies) and a device `lan-subnet-router` in the tailnet.

Connector is **cluster-scoped**, which is why the kustomization sets no `namespace:`.

## The one manual step: route approval

Advertising a route is not enough: the tailnet must *approve* it. Today that is a click
(**Machines -> lan-subnet-router -> Review**, tick `10.10.10.100/32`). It was approved on
2026-12-05. A replacement pod re-registers as the same device, so you do not repeat it.

To make it automatic (and survive recreating the Connector), add to the tailnet policy file:

```json
"autoApprovers": { "routes": { "10.10.10.100/32": ["tag:k8s"] } }
```

This repo does not manage the policy file, so that edit is yours to make.

## Verify it end to end

`tailscale ping` does not work for non-Tailscale IPs; test the service behind the route instead:

```bash
route -n get 10.10.10.100 | grep interface   # must be the Tailscale utun, not a LAN interface
tailscale status --json | jq -r '.Peer[] | select(.PrimaryRoutes != null) | "\(.HostName) \(.PrimaryRoutes)"'
nc -vz 10.10.10.100 6443
ping -c 3 10.10.10.100
```

If the first command shows a LAN interface, you are on the same network and the test proves
nothing. Check that no other peer advertises an overlapping route before trusting a pass.

## Operating it

- **Change the route**: edit `advertiseRoutes`, merge, sync. Newly advertised routes need approval.
- **High availability**: `replicas: 2` gives a standby router. Each replica is its own device, so
  each needs its route approved (another reason to add `autoApprovers`).
- **Pin or tune the pod** (resources, nodeSelector, image): create a `ProxyClass` and reference it
  with `spec.proxyClass`.
- **Troubleshooting**: `kubectl describe connector lan-subnet-router` (conditions), then the pod
  logs above. A pod stuck without a device usually means the operator's OAuth client cannot own
  `tag:k8s` (see the comment in `connector.yaml`).

## Argo CD

Argo CD's `tailscale-subnet-router` Application (manual sync) adopts the Connector that was applied
by hand from this same manifest; the spec is identical, so syncing it changes nothing. Once you
have synced it and the diff is empty, you can enable `automated` in
[`clusters/homelab/platform/tailscale-subnet-router.yaml`](../../clusters/homelab/platform/tailscale-subnet-router.yaml).

## History (2026-12-05)

Replaced the `kube-system/tailscale-subnet-router` Deployment (plain-text auth key). Sequence:
Connector applied beside the old router -> route approved -> old router scaled to 0 and
reachability proven with the Connector as the only router -> old Deployment, ServiceAccount, Role,
RoleBinding and its node-state Secret deleted -> old auth key revoked in the console.
