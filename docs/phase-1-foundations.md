# Phase 1: platform foundations

Everything later (Keycloak SSO, Grafana, Loki, backups) needs the same five things first: a way
to keep secrets in git, TLS certificates, a front door for HTTP(S) traffic, names that resolve
to it, and basic cluster metrics. This phase adds them, all as Argo CD Applications.

> **Status:** nothing here has touched the cluster yet; it takes effect only after you merge the PR. The manifests were validated offline (`./scripts/validate.sh`,
> `./scripts/render-charts.sh`); the first real test is the sync, so read
> [Verify](#verify) and [Rollback](#rollback) before you start.

## What gets installed

| Application (wave) | Namespace | What it is | Why it is here |
|---|---|---|---|
| `sealed-secrets` (2) | `security-system` | Controller that decrypts `SealedSecret` objects | Secrets can live in a **public** repo as ciphertext only the cluster can open |
| `cert-manager` (2) | `cert-manager` | Certificate controller, 1 replica | Issues and renews every TLS certificate; no manual `openssl` |
| `metrics-server` (2) | `kube-system` | Resource-metrics API, 1 replica | `kubectl top`, HPAs, Grafana/Homepage node tiles |
| `cert-manager-config` (3) | `cert-manager` | Private CA: self-signed bootstrap -> root CA -> `lab-ca` ClusterIssuer | One issuer every Ingress can name |
| `traefik` (3) | `traefik` | Ingress controller, 1 replica, LoadBalancer `10.10.10.200` | The single front door; replaces the retired ingress-nginx |
| `lab-dns` (3) | `dns-system` | CoreDNS answering `*.lab.internal` -> `10.10.10.200`, LoadBalancer `10.10.10.201` | Names for the services, for browsers **and** pods |

Also changed: `metallb-config` (pool `autoAssign: false`, so MetalLB assigns nothing
automatically: a Service gets an address only by asking for it by name), two new namespaces (`traefik`, `dns-system`), and the Tailscale `Connector`
(now also advertises `10.10.10.200/29`).

Waves order only the *creation of the Application objects* by the root app; Argo CD does not wait
for one to be Healthy before creating the next (see [bootstrap.md](bootstrap.md), "Ordering").
`cert-manager-config` is wave 3 because it creates `ClusterIssuer` objects, which exist only after
cert-manager's CRDs do; in practice the race is covered by each Application's retry/backoff.

## How a request flows

```
 browser / Tailscale client                              pod (Argo CD, Grafana)
        |  grafana.lab.internal ?                                |  keycloak.lab.internal ?
        v                                                        v
 Tailscale split DNS (lab.internal -> 10.10.10.201)      kube-system CoreDNS
        |                                                        |  forward lab.internal
        +-------------------------> lab-dns (10.10.10.201) <------+
                                     answers 10.10.10.200
        |
        v  HTTPS to 10.10.10.200 (MetalLB, announced by one worker via ARP)
   Traefik --- matches Host(...) of an Ingress --> Service --> Pods
        ^
        +-- certificate from cert-manager, signed by the private CA `lab-ca`
```

### Why a private CA and `lab.internal` instead of a real domain
You chose "no domain". The constraint that shapes everything: when Argo CD or Grafana logs a
user in through Keycloak, **the pod itself calls Keycloak** (token exchange), using the same
HTTPS URL the browser used. So that name has to resolve, and the certificate has to be trusted,
both from a laptop and from inside a pod. `*.ts.net` names can't do that (they resolve to tailnet
IPs that pods can't reach). A private zone served by us can.

The cost is trust: devices must trust the CA (step 5 below), and Argo CD / Grafana are told to
trust it explicitly. With a real domain you would delete `lab-dns` and the CA and point the
`ClusterIssuer` at Let's Encrypt (DNS-01). Ingresses name the issuer with one annotation, so
that swap is one line per Ingress. Worth saying in an interview: *the design isolates the trust
decision to one issuer.*

### Decisions you can defend
- **Sealed Secrets, not "just Secrets"**: the repo is public, so plaintext is never an option and
  creating secrets by hand makes the cluster unrebuildable. Trade-off: the sealing key is now
  the crown jewel. Lose it and every `SealedSecret` is unrecoverable (step 6 backs it up).
- **cert-manager `rotationPolicy: Never` on the root CA, 10-year life**: rotating a root would
  invalidate trust on every device. Leaf certificates (the ones that matter) renew automatically.
- **Traefik over ingress-nginx**: ingress-nginx was retired upstream in March 2026 (no more
  security fixes). Traefik is maintained and speaks both Ingress and Gateway API.
- **`externalTrafficPolicy: Local` on the LoadBalancers**: keeps the real client IP and avoids an
  extra hop; MetalLB then announces the address only from nodes that run a replica. Trade-off:
  needs >=1 replica on an announcing node; with one replica the address follows the pod when it moves.
- **One replica and a loosened PodDisruptionBudget (`maxUnavailable: 1`)** on Traefik, lab-dns,
  cert-manager and metrics-server (they were 2 replicas + `minAvailable: 1` + per-node spread). A
  `minAvailable: 1` budget on a single pod would block every drain, so it was loosened (not deleted:
  Argo CD prunes nothing here, a deleted budget would linger). Draining a node restarts these pods,
  and the front door or DNS is down for a few seconds. Chosen on purpose to free memory; the cost is
  no tolerance for a lost node.
- **metrics-server uses `--kubelet-insecure-tls`**: kubeadm's kubelets serve self-signed
  certificates. Production fix is `serverTLSBootstrap: true` in the kubelet config plus approving
  the serving-certificate CSRs. That needs node access, so it's a documented, deliberate
  shortcut (see `platform/metrics-server/values.yaml`), scheduled for the hardening phase.

## Manual steps

Only the **first** is hard to undo; do them in this order.

1. **Confirm the address range is free.** MetalLB will answer ARP for `10.10.10.200-220`. Make
   sure your router's DHCP pool doesn't hand those out and nothing static uses them. We use `.200`
   (Traefik) and `.201` (DNS). Also check no existing Service already holds one:
   `kubectl get svc -A | grep LoadBalancer`. Here a hand-edited `ingress-nginx` Service held `.200`
   and left Traefik `<pending>`; setting it back to `NodePort` (what its manifest declares)
   released the address.
2. **Merge the PRs, bootstrap Argo CD** per [bootstrap.md](bootstrap.md). The Phase 1 Applications
   are automated (nothing existing to adopt). Sync `platform-namespaces` and `metallb-config`
   first, then everything else follows its wave.
3. **Approve the new Tailscale route.** After syncing `tailscale-subnet-router`, open the Tailscale
   admin console -> Machines -> `lan-subnet-router` -> Review and approve `10.10.10.200/29`. The
   existing `10.10.10.100/32` (your `kubectl` path) is unaffected, but read the diff before syncing
   because that route is how you reach the cluster from outside.
4. **Make pods resolve `lab.internal`** (one-time, reversible). kubeadm owns CoreDNS's ConfigMap, so
   this is deliberately *not* in git:
   ```bash
   kubectl -n kube-system get cm coredns -o yaml > coredns-cm.backup.yaml   # keep this
   kubectl -n kube-system edit cm coredns
   ```
   Add this block **next to** the existing `.:53 { ... }` block, not inside it:
   ```
   lab.internal:53 {
       errors
       cache 30
       forward . 10.10.10.201
   }
   ```
   CoreDNS's `reload` plugin picks it up within ~2 minutes (or `kubectl -n kube-system rollout
   restart deploy/coredns`). Re-check it after any `kubeadm upgrade`.
5. **Make devices resolve and trust `lab.internal`.**
   - *DNS:* Tailscale admin -> DNS -> Nameservers -> Add -> Custom, `10.10.10.201`, **Restrict to
     domain** `lab.internal`. (Needs the route from step 3 when you're off the LAN.)
   - *Trust:* export only the **public** certificate and trust it on your Mac. Never `tls.key`.
     ```bash
     kubectl -n cert-manager get secret lab-ca-root -o jsonpath='{.data.tls\.crt}' | base64 -d > lab-ca.crt
     sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain lab-ca.crt
     ```
6. **Back up the Sealed Secrets key, off the cluster.** Store the file in your password manager
   (not in git, not on the cluster):
   ```bash
   kubectl -n security-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml > sealed-secrets-key.backup.yaml
   ```
   The key rotates every 30 days (`keyrenewperiod`); old keys are kept so old secrets still
   decrypt, so re-run this after each rotation (or whenever you seal something you can't re-create).

## Verify

```bash
kubectl -n gitops-system get applications                      # all Synced / Healthy
kubectl top nodes                                              # metrics-server works (if it errors, see below)
kubectl -n traefik get svc traefik                             # EXTERNAL-IP 10.10.10.200
kubectl -n dns-system get svc                                  # EXTERNAL-IP 10.10.10.201

dig @10.10.10.201 anything.lab.internal +short                 # 10.10.10.200
dig anything.lab.internal +short                               # same, via Tailscale split DNS
kubectl run dnstest --rm -it --restart=Never --image=busybox:1.37 -- nslookup anything.lab.internal

curl -sk -o /dev/null -w '%{http_code}\n' https://10.10.10.200  # 404: Traefik up, no routes yet
curl -s  -o /dev/null -w '%{http_code}\n' http://10.10.10.200   # 308: HTTP -> HTTPS redirect
```

Issue a throwaway certificate to prove the CA end to end, then delete it:

```bash
kubectl apply -f - <<'EOF'
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: { name: ca-smoke-test, namespace: default }
spec:
  secretName: ca-smoke-test
  dnsNames: [smoke.lab.internal]
  issuerRef: { kind: ClusterIssuer, name: lab-ca }
EOF
kubectl -n default wait certificate/ca-smoke-test --for=condition=Ready --timeout=60s
kubectl -n default delete certificate,secret ca-smoke-test
```

If `kubectl top nodes` fails, or Prometheus later shows node-level targets down (Phase 3): the nodes
advertise their **Tailscale** address (100.x) as `InternalIP`, so metrics-server and Prometheus reach
each node's kubelet (`:10250`) and node-exporter (`:9100`) across the tailnet. A Tailscale ACL that
blocks pod-originated traffic between nodes on those ports is the likely cause.

If the `dnstest` pod fails but `dig @10.10.10.201` works, the problem is step 4 (the CoreDNS
stanza) or in-cluster access to a `Local`-policy LoadBalancer; check `kube-proxy`'s cluster CIDR
before changing anything else.

## Rollback

Every piece is independent and additive.

| Problem | Undo |
|---|---|
| Pods can't resolve names after step 4 | `kubectl apply -f coredns-cm.backup.yaml`, restart CoreDNS |
| Traefik / lab-dns misbehaving | Delete the Application (`prune: false` leaves objects, so also `kubectl delete` its namespace) |
| New MetalLB range clashes with something | Set the pool in `platform/metallb/metallb-config.yaml` to a free range, PR, sync |
| Route approval made things odd | Remove `10.10.10.200/29` from `connector.yaml`, sync. `10.10.10.100/32` is untouched |

## Still manual / deferred

- **`ingress-nginx` (v1.14.0, hand-applied, retired upstream) and its `ts-ingress-nginx-controller`
  Tailscale proxy: retire them; nothing uses them.** Checked 2026-12-11: of 14 Ingresses 9 are class
  `traefik` and 5 are `tailscale`, none `nginx`, and the controller log shows no HTTP request in two
  hours. **Order matters:** its ValidatingWebhookConfiguration `ingress-nginx-admission` has
  `failurePolicy: Fail` on every Ingress, so until it is gone every Ingress create or update in the
  cluster (Argo CD, the Tailscale operator, cert-manager, the Keycloak operator) depends on that one
  controller pod being up. Delete that webhook FIRST, then the namespace, then the cluster-scoped
  leftovers (IngressClass `nginx`, ClusterRoles and ClusterRoleBindings `ingress-nginx` and
  `ingress-nginx-admission`). Deleting the Service removes the proxy pod, but the Tailscale device
  stays in the admin console until it is removed there. The namespace manifest and the admission-policy
  exemption are gone from git; the live objects are not pruned (prune is off), so they stay until deleted
  by hand. (The old worry here, that its Service hard-coded `10.10.10.200` and would take Traefik's
  address, is over: that Service is now a plain NodePort with no `loadBalancerIP`, and Traefik holds
  `.200`.)
- **MetalLB annotation prefix:** the installed MetalLB is v0.14.5, which only understands
  `metallb.universe.tf/loadBalancerIPs`. The newer `metallb.io/` prefix is ignored by it, and the
  Service then falls into automatic allocation and fails with `no available IPs` in the controller log.
  Check the version (`kubectl -n metallb-system get deploy controller -o jsonpath='{..image}'`)
  before using a prefix.
- kubelet `serverTLSBootstrap` and etcd / scheduler / controller-manager metrics bind addresses
  (needed for full Prometheus coverage) need node-level access; planned with the hardening phase. The
  exact changes are in [phase-3-observability.md](phase-3-observability.md#control-plane-metrics-the-node-level-fix).
- Phase 2 (Keycloak, CloudNativePG, Argo CD OIDC) builds directly on this: its hostnames
  (`keycloak.lab.internal`, `argocd.lab.internal`, `grafana.lab.internal`) all land on Traefik.
