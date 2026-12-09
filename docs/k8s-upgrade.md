# Kubernetes upgrade: 1.34 to 1.36 (what this cluster needs, in what order, and what stops it)

Kubernetes 1.34 reached end of life on 2026-10-27, so this cluster is running an unsupported minor.
A kubeadm upgrade on a healthy cluster is three commands per node. On this one it is not, for four
reasons found by inspecting the live nodes: the control plane was never upgraded, a kubelet flag that
1.35 removed is on every node, the API endpoint lives outside the cluster, and a plain `kubectl drain`
will hang on Longhorn. This document is the order of work that accounts for them.

> **Status: a plan written on 2026-12-05. Nothing in it has been run.** The facts about the cluster
> (versions, volumes, PDBs, flags) were read from the live nodes that day, read-only. The upstream facts
> (dates, removals, compatibility) come from the sources at the end; [Not verified](#not-verified) says
> which of them are weaker. Every step that changes the cluster is done by hand, one node at a time, behind
> the IO gate below, and only when the person who owns the cluster says go.

## Where the cluster is

| Thing | State on 2026-12-05 |
|---|---|
| apiserver, controller-manager, scheduler, kube-proxy | **v1.34.2** on all three control planes; `kubeadm-config` says `kubernetesVersion: v1.34.2` |
| etcd, CoreDNS | 3.6.5-0, v1.12.1 |
| kubelets (running) | cp1 1.34.3, cp2 1.34.9, cp3 1.34.2, wrk1 1.34.5, wrk2 to wrk4 1.34.13 |
| kubelet/kubeadm packages (installed) | cp1 and cp3 1.34.13, cp2 1.34.9, wrk1 1.34.5, wrk2 to wrk4 1.34.13 |
| OS and runtime | Ubuntu 22.04.5, kernel 5.15, cgroup v2, containerd 2.2.1, swap off, `br_netfilter` loaded at boot |
| kube-proxy mode | default (iptables) |
| Certificates | valid until 2027-11-22 (the upgrade renews them) |

`kubeadm upgrade plan` (run on cp1, read-only) confirms the first step: the target is **v1.34.13**, and
the etcd image does not change (3.6.5-0).

## Findings that shape the plan

1. **The control plane was never upgraded.** Someone ran `apt upgrade -y` on the nodes (seen in cp1's apt
   history, 2026-12-04 08:49), which bumped kubelet and kubeadm but not the static pods, and kubelet was
   not restarted everywhere. `kubelet`, `kubeadm` and `kubectl` are not `apt-mark hold`-ed on any node,
   which is how the drift happened. Fix the hold first (Phase 0), then take the patch hop (Phase 1).
2. **A removed flag is on every node.** `/var/lib/kubelet/kubeadm-flags.env` on all seven nodes contains
   `--pod-infra-container-image=registry.k8s.io/pause:3.10.1`. Kubernetes 1.35 removed that kubelet flag,
   and a kubelet that is given it does not start. It has been a no-op with a CRI runtime for a long time
   (containerd pins its own sandbox image: `sandbox_image = "registry.k8s.io/pause:3.8"`). The plan drops
   it during the patch hop, on 1.34, where removing it is the low-risk test.
3. **The API endpoint is not on a control-plane node.** `controlPlaneEndpoint` is `10.10.10.100:6443`
   and the workers' kubelets use it, but none of the three control planes holds that address. It answers
   with the MAC address of the host at `10.10.10.18` (ssh open, 6443 closed there), so it is a load balancer
   outside the cluster. What it runs and how it health-checks the apiservers is **unknown** (see
   [Decisions](#decisions-and-things-only-you-can-do)).
4. **Drains will hang unless Longhorn is told otherwise.** `node-drain-policy` is
   `block-if-contains-last-replica`, 14 of 26 volumes have one replica (12 are detached Phase 3 volumes,
   2 are the live Alertmanager volumes), and all four instance-manager PDBs allow 0 disruptions.
   Longhorn's own upgrade guidance suggests `allow-if-replica-is-stopped`.
5. **Single replicas everywhere else.** Argo CD (every component), Keycloak's operator, sealed-secrets,
   Trilium, the Tailscale operator and subnet router, Postgres, RabbitMQ and Redis run
   one replica each. A drain means a short outage for each of them; that is expected, not a failure.
6. **Nothing here uses what 1.35 and 1.36 remove.** No pod has a `gitRepo` volume (removed in 1.36), no
   Service sets `externalIPs` (deprecated in 1.36), kube-proxy is not in ipvs mode (deprecated in 1.35),
   nodes are on cgroup v2 and containerd 2.x (1.35 drops cgroup v1 and is the last release for
   containerd 1.x). The only deprecated API the apiserver has seen is core `Endpoints`, which is not
   removed.

## Target and calendar

| Release | Latest patch (2026-11-25) | Maintenance mode | End of life |
|---|---|---|---|
| 1.34 | 1.34.13 | past | **2026-10-27** |
| 1.35 | 1.35.11 | 2026-12-28 | 2027-02-28 |
| 1.36 | 1.36.7 | 2027-04-28 | 2027-06-28 |
| 1.37 | 1.37.3 | 2027-08-28 | 2027-10-28 |

**Target 1.36.** 1.35 has about twelve weeks of support left, so it is a stepping stone, not a
destination: do not sit on it. 1.37 is left for a later window, because the add-ons do not all cover it
yet (Argo CD 3.6 does; cert-manager 1.21's docs stop at 1.36; the rest are unknown).

## The phases

| # | What | Soak before the next |
|---|---|---|
| 0 | Safety nets (below). No version changes. | n/a |
| 1 | Patch hop to **1.34.13**, and drop the removed flag on every node | 24 h |
| 2 | Move **Argo CD** to a supported line (its own change, not designed here) | until stable |
| 3 | **1.35.11** | 48 h or more, but not past mid-January |
| 4 | **1.36.7** | a week |
| 5 | Later, optional: 1.37, after the add-ons cover it | n/a |

One phase per evening. Do not batch phases: each control-plane restart on this disk is the risk, and the
soak is how a problem that only shows up under load is found before the next hop.

### Phase 0: safety nets

1. **Hold the packages** on all seven nodes so nothing moves them again by accident. Each step below does
   `unhold`, install, `hold`.

   ```bash
   sudo apt-mark hold kubelet kubeadm kubectl
   ```

2. **Back up**, once per phase, and copy the copies **off the VMs** (a snapshot on the disk that holds
   etcd is not a backup):
   - an etcd snapshot from one control plane (the way `/root/etcd-snapshot-pre-tune-*.db` was taken);
   - `/etc/kubernetes`, `/var/lib/kubelet/config.yaml` and `kubeadm-flags.env` from each node;
   - the CoreDNS ConfigMap (`kubectl -n kube-system get cm coredns -o yaml`), because it carries the
     `lab.internal` stanza that Argo CD's login to Keycloak depends on;
   - the Sealed Secrets key (the [interview guide](interview-guide.md) records that its off-cluster backup is
     a documented step, not a done one); an upgrade is when you would need it.
3. **Proxmox snapshots** of the three control-plane VMs (without RAM), taken by the owner before each
   control-plane phase. This is the rollback for OS and package state.
4. **Longhorn settings for the duration of worker maintenance**, reverted afterwards:

   ```bash
   kubectl -n longhorn-system patch settings.longhorn.io node-drain-policy --type merge -p '{"value":"allow-if-replica-is-stopped"}'
   kubectl -n longhorn-system patch settings.longhorn.io replica-replenishment-wait-interval --type merge -p '{"value":"3600"}'
   # afterwards: block-if-contains-last-replica and 600
   ```

   The first lets a drain proceed past a last replica that is stopped (a detached volume), and the second
   stops a node that is away for more than ten minutes from triggering a full replica rebuild on the
   shared HDD. The two live single-replica volumes (Alertmanager) will be unavailable while their node is
   out; that is accepted. This is Longhorn's documented behaviour and I have not seen it run here, so watch
   the first drain.
5. **Pre-pull images**, one node at a time, between gates: `kubeadm config images pull --kubernetes-version vX`.
   A cold start on this disk is what pushed IO pressure from 15% to 51% before; image pulls are smaller
   but are not free.
6. **Find out what runs on `10.10.10.18`** and how it health-checks the apiservers. If it only checks the
   TCP port, each apiserver restart sends a third of new connections to a dead backend for a few seconds.
   If you can, take each control plane out of its pool before upgrading it.

### Phase 1: patch hop to 1.34.13

This is the dress rehearsal: the same machinery as a minor upgrade, with none of the minor-version risk.
It also aligns the drifted kubelets. Control planes in the order **cp3, cp2, cp1** (cp1 last because it is
the usual kubectl path; switch to another control plane's address when its turn comes); `kubeadm upgrade
apply v1.34.13` on cp3, `kubeadm upgrade node` on the rest, then the workers.

On each node, when its kubelet is restarted anyway, remove the flag from `kubeadm-flags.env` first:

```bash
sudo sed -i 's/ *--pod-infra-container-image=[^" ]*//' /var/lib/kubelet/kubeadm-flags.env
cat /var/lib/kubelet/kubeadm-flags.env      # must still be a valid KUBELET_KUBEADM_ARGS="..." line
```

Expected result: all seven kubelets and the control plane on 1.34.13, the flag gone everywhere, and
nothing else different. If a node does not come back Ready without the flag, put it back and stop: that
would contradict finding 2 and is worth knowing now rather than on 1.35.

### Phase 2: Argo CD

Argo CD v3.2.2 is not in Argo's tested table (3.4 to 3.6) and, by Argo's release policy, 3.2 no longer
gets patches. 3.5.x is tested on Kubernetes 1.33 to 1.36, so one move covers both hops. Treat it as its own
change and its own plan: read the upgrade notes for each minor on the way (3.3, 3.4, 3.5), and back up the
live `argocd-cm` and `argocd-rbac-cm` first (the first `argocd-config` sync pruned `argocd-cm`'s install
defaults; see [phase-2-identity.md](phase-2-identity.md)).

### Phase 3: 1.35.11

- Switch the apt channel on every node: edit the file under `/etc/apt/sources.list.d/` that contains
  `pkgs.k8s.io` from `v1.34` to `v1.35`, then `apt-get update`.
- Before touching a control plane run `kubeadm config images list --kubernetes-version v1.35.11` and look at
  the etcd, CoreDNS and pause tags. If etcd would change, decide deliberately: every etcd restart on this
  disk is the single riskiest event, so `--etcd-upgrade=false` (accepted by both `upgrade apply` and
  `upgrade node`) keeps it where it is, and it can be bumped separately in a quiet hour.
- After each `kubeadm upgrade node`, check `grep pod-infra /var/lib/kubelet/kubeadm-flags.env` prints
  nothing before the kubelet is restarted. The sources disagree on whether kubeadm touches that file.
- Soak 48 hours or more, then go on. Do not stay: 1.35 enters maintenance mode on 2026-12-28.

### Phase 4: 1.36.7

- Target 1.36.7, not 1.36.0: patch 1.36.6 stops kube-proxy trying to lower `nf_conntrack_max` when it is
  already higher, which fixed a regression on hosts that cannot set sysctls.
- Re-check what 1.36 removes against the cluster: `gitRepo` volumes and `externalIPs` (none today), ipvs
  (not used), and the kubelet user-namespace subuid caveat (only for pods with `hostUsers: false`).
- **CoreDNS is bumped in 1.36** (the changelog says v1.14.x). After the first control plane, compare the
  Corefile with the backup and confirm the `lab.internal` stanza survived:

  ```bash
  kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}' | grep -A3 lab.internal
  ```

### Phase 5: later

1.37 after the add-ons cover it, with Argo CD 3.6.x. Unknown for 1.37 today: cert-manager (docs stop at
1.36), Longhorn, CloudNativePG, Traefik, the Tailscale operator.

## Runbooks

### The gate (before every node, and every few minutes inside one)

```bash
ssh root@k8s-cp1 'head -1 /proc/pressure/io'      # avg10 should be under 15% to start a node
kubectl get --raw=/readyz
```

**Stop** if `avg10` is above 30% for three samples in a row, `/readyz` fails twice, an etcd member is
unhealthy, or a Longhorn volume goes `faulted`. Idle baseline here is roughly 9 to 18%; a policy sync took
it to 22 to 27% and it settled, which is the shape to expect from an upgrade step.

Capture a baseline at the start of each evening and compare at the end:

```bash
kubectl get nodes -o wide
kubectl get pods -A --no-headers | awk '$4!="Running" && $4!="Completed"'
kubectl -n gitops-system get app -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status
```

### A control-plane node (cp3, cp2, cp1; one at a time)

```bash
# 1. snapshot etcd and check the members, then copy the snapshot off the VM
# 2. on the node: install the new kubeadm
sudo apt-mark unhold kubeadm && sudo apt-get update && sudo apt-get install -y kubeadm='1.35.11-*' && sudo apt-mark hold kubeadm
sudo kubeadm upgrade plan
sudo kubeadm upgrade apply v1.35.11 [--etcd-upgrade=false]    # first control plane only
sudo kubeadm upgrade node [--etcd-upgrade=false]               # the other two
grep pod-infra /var/lib/kubelet/kubeadm-flags.env              # must print nothing
# 3. from the Mac
kubectl drain <node> --ignore-daemonsets --delete-emptydir-data --timeout=10m
# 4. on the node
sudo apt-mark unhold kubelet kubectl && sudo apt-get install -y kubelet='1.35.11-*' kubectl='1.35.11-*' && sudo apt-mark hold kubelet kubectl
sudo systemctl daemon-reload && sudo systemctl restart kubelet
# 5. from the Mac
kubectl uncordon <node>
```

Then verify (below) and wait for the gate before the next node. While cp1 is being done, point kubectl at
another control plane.

### A worker (wrk2, wrk3, wrk4, wrk1; one at a time, never two)

| Worker | Hosts, among others | Why it is where it is in the order |
|---|---|---|
| wrk2 | homepage | fewest singletons |
| wrk3 | the Argo CD ApplicationSet/Dex/Redis, Alertmanager 1 (single replica) | (placement as of 2026-12-05; Traefik and lab-dns are now single pods with a loosened PDB (maxUnavailable 1), so check where they run before draining) |
| wrk4 | the Keycloak DB (now a SINGLE instance with no PDB, no replica to promote), Argo CD repo-server | the drain restarts the database; Keycloak sign-in is down until it is back |
| wrk1 | the **Tailscale subnet router**, the Argo CD application controller, Keycloak (1 instance), Alertmanager 0 (single replica) | most singletons, so last |

While wrk1 drains, the tailnet route to `10.10.10.200` and therefore every `*.lab.internal` name stops
working from the Mac for a few minutes. kubectl is unaffected (it goes through a control plane's own
address).

```bash
# preflight, from the Mac: which volumes have only one replica, and where it lives
kubectl -n longhorn-system get volumes.longhorn.io -o custom-columns=NAME:.metadata.name,STATE:.status.state,ROBUST:.status.robustness,REPLICAS:.spec.numberOfReplicas
kubectl -n longhorn-system get replicas.longhorn.io -o custom-columns=VOLUME:.spec.volumeName,NODE:.spec.nodeID

kubectl cordon <worker>
# wrk4 only (if the database still runs there): there is no replica to promote any more; the drain restarts the
# single keycloak-db instance and Keycloak sign-in is down until it is back
kubectl drain <worker> --ignore-daemonsets --delete-emptydir-data --timeout=20m

# on the worker
sudo apt-mark unhold kubeadm && sudo apt-get install -y kubeadm='1.35.11-*' && sudo apt-mark hold kubeadm
sudo kubeadm upgrade node
grep pod-infra /var/lib/kubelet/kubeadm-flags.env              # must print nothing
sudo apt-mark unhold kubelet kubectl && sudo apt-get install -y kubelet='1.35.11-*' kubectl='1.35.11-*' && sudo apt-mark hold kubelet kubectl
sudo systemctl daemon-reload && sudo systemctl restart kubelet

kubectl uncordon <worker>
```

Wait until the Longhorn volumes that were on that worker are `healthy` again, with no rebuild running,
and the gate is clear before the next one.

### Verify after every node

- `kubectl get nodes`: the node is Ready on the new version.
- `kubectl get --raw=/readyz` is ok and all three etcd members are healthy.
- No new non-Running pods compared with the baseline; Argo CD apps have the same sync and health as the
  baseline, and `root` is Synced.
- The CoreDNS Corefile still has the `lab.internal` stanza.
- Homepage: the same tiles answer as before (13 of 18 return 200; the five Grafana-backed ones return 503
  while Phase 3 is parked).
- Argo CD sign-in through Keycloak still works (the owner checks this one).
- Longhorn: the same volumes are attached and healthy.
- After the first control-plane phase: `kubectl logs` and `kubectl exec` through cp2 work. cp2's
  `apiserver-kubelet-client` certificate lacks the organization kubeadm now sets, and the upgrade renews
  it, so this is expected to fix itself. That is an inference to check, not a promise.

## Rollback

- **A kubelet step is reversible.** The previous kubelet is inside the version-skew window of the new
  control plane, so reinstalling the old package and restarting puts the node back.
- **A failed `kubeadm upgrade` rolls its own static-pod manifests back** and keeps a copy under
  `/etc/kubernetes/tmp/`. Look there before doing anything by hand.
- **A control-plane minor upgrade is one-way** once the first new apiserver has written to etcd.
  The safety nets are the etcd snapshot (restored on all members, a last resort that means downtime) and
  the Proxmox snapshots of the control-plane VMs.
- That is why the order is patch hop first, and why Phase 3 and Phase 4 are separate evenings with a
  soak between them.

## Decisions and things only you can do

- Confirm the target: 1.36 now, 1.37 in a later window.
- Say what runs on `10.10.10.18` and how it health-checks the apiservers.
- Take the Proxmox snapshots of the control-plane VMs before each control-plane phase.
- Pick the evenings. The steps change the cluster, so none of them starts until you say go.
- Back up the Sealed Secrets key off the cluster before Phase 1.

## Related, but not part of the upgrade

- **ingress-nginx is retired upstream** (archived on 2026-03-24, no more releases). The cluster still runs
  its controller and a Tailscale proxy for it, although no Ingress uses the `nginx` class (the classes in
  use are `traefik` and `tailscale`). Confirm nothing reaches it, then remove it.
- **Ubuntu 22.04** reaches the end of its standard support during 2027 (from memory; check the date),
  which is a node-OS upgrade for another time.
- **Longhorn 1.10.1 to 1.11.1 or later** is a separate change; do it after the Kubernetes work, not
  during. Do not use 1.11.0 (its 1.11.1 fixes a PV node-affinity regression).
- MetalLB 0.14.5 is old; 0.16.0 fixes ASN CRD validation on Kubernetes 1.36.0, which matters only if BGP
  is used.

## Not verified

- The removal of `--pod-infra-container-image` in 1.35 is confirmed by the kOps 1.35 notes and by EKS
  and AKS upgrade notes, but I did not read the final line in the Kubernetes changelog.
- The default etcd and CoreDNS versions `kubeadm` installs for 1.35 and 1.36 are not stated in anything I
  read; Phase 3 and Phase 4 have a step to look at `kubeadm config images list` for exactly this reason.
- Compatibility of CloudNativePG, Traefik and the Tailscale operator with 1.35 and 1.36 is unknown (their
  pages were unreadable or not looked up). Longhorn 1.10 states only a minimum of Kubernetes 1.25.
- Longhorn's `allow-if-replica-is-stopped` behaviour with the two live single-replica volumes is expected
  from its documentation, not observed here.
- 1.36 and 1.37 end-of-life dates are the upstream patch-releases page; the 1.37 release date is not
  stated there.

## Sources

- [Kubernetes patch releases](https://kubernetes.io/releases/patch-releases/): latest patches, maintenance and end-of-life dates.
- [Kubernetes v1.35 release](https://kubernetes.io/blog/2025/12/17/kubernetes-v1-35-release): cgroup v1, containerd 1.x, ipvs deprecation.
- [Kubernetes v1.36 release](https://kubernetes.io/blog/2026/04/22/kubernetes-v1-36-release/): `gitRepo` removal, `externalIPs` deprecation, ingress-nginx retirement.
- [kOps 1.35 notes](https://kops.sigs.k8s.io/releases/1.35-notes/): removal of `--pod-infra-container-image`.
- [Longhorn maintenance](https://longhorn.io/docs/1.11.1/maintenance/maintenance/): drain policy and Kubernetes upgrade guidance.
- [cert-manager releases](https://cert-manager.io/docs/releases/): supported Kubernetes versions.
- [Argo CD installation](https://argo-cd.readthedocs.io/en/stable/operator-manual/installation/) and its release cadence page: tested Kubernetes versions and patch support.
