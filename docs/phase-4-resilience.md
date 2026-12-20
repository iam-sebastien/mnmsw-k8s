# Phase 4: resilience (what survives what, and how to prove it)

A backup is a copy you have restored. Everything else is a hope with a cron job. This phase decides which
failure each piece of state must survive, what can be protected **today** on this hardware, what is
**blocked**, and how to prove it with one restore drill. It also states plainly where this cluster cannot be
protected by software at all: it is one host.

> **Status: a design, partly blocked, with the first pieces applied.** Applied so far: the in-cluster backup
> store, the Longhorn backup target, the nightly job, one restore of the Nexus volume into a scratch volume
> (2026-12-11, see [section 7](#7-longhorn-volume-data)), and one Velero backup and restore of `app-dev`'s
> objects into a scratch namespace (2026-12-20, objects only, see [the drill](#velero-drill-objects-only-2026-12-20)).
> Every other command here is a sketch for you to run
> (read-only unless stated). The one exception
> is the `kubeseal --recovery-unseal` flow in [Drill 1](#drill-1-restore-from-nothing-but-the-off-host-copies),
> exercised on this Mac with a throwaway key (kubeseal v0.41.2); the real key was never touched. It builds
> on [Phase 1](phase-1-foundations.md) and [Phase 2](phase-2-identity.md), and depends on
> [Phase 3](phase-3-observability.md) for one thing, the in-cluster S3 store, which was **parked**,
> then **removed on 2026-12-09** ([why](roadmap.md#parked-phase-3-observability)) and **brought back on
> 2026-12-10 in a lean form**: one master, one volume server, one filer and one gateway on `longhorn-db`
> volumes, manual sync, **synced on 2026-12-10** (`platform/seaweedfs/values.yaml`; its S3 login was tested). Where this page says "SeaweedFS" it
> means that lean store; where it says three masters or about 60 GiB it describes the old one. It is
> in-cluster, so it is a copy, not disaster recovery; a copy still has to leave the cluster to count.

## The constraint that shapes everything

The three control-plane VMs and the four workers share **one HDD on one Proxmox host**. Measured (roadmap):
etcd's mean WAL fsync is about **44 ms** (healthy is a few ms), and merely cold-starting three tiny
SeaweedFS pods took control-plane IO pressure from **15% to 51%** in about 70 seconds and failed an
apiserver `/readyz` once. Two consequences, and they sort every item below:

1. **The S3 store exists, and it is in-cluster.** SeaweedFS was synced on 2026-12-10 under a stop line, because
the older, bigger copy of it took control-plane IO from 15% to 51%; this one peaked at 311 slow-fsync lines per
30 s on one control plane for about two minutes and settled. Longhorn backups to it are declared (item 7);
CloudNativePG WAL archiving is not wired yet, and Velero runs with both schedules paused; its first backup and
restore, objects only, worked on 2026-12-20 (see "Decisions you can defend" and [the drill](#velero-drill-objects-only-2026-12-20)). It is a copy on the same host, not an off-host one.
This document does not pretend otherwise.
2. **Anything that reads a lot of disk is GATED**, even when its target is off-host. A backup reads
the same spindle etcd writes to. A backup procedure that makes the control plane flap is worse than having
none.

Three labels are used throughout:

| Label | Meaning |
|---|---|
| **NOW** | Small: a few API reads or a few MB of IO. Can start today. |
| **GATED** | Works without S3, but loads the shared HDD. One at a time, under the [stop line](#io-budget-and-the-stop-line). |
| **BLOCKED** | Needs the S3 store un-parked, or the SSD. Written down, not scheduled. |

## What can fail, and what protects against it today

| # | Failure | Likelihood here | What protects today | What does not |
|---|---|---|---|---|
| 1 | A human or a bad sync deletes something (namespace, PVC, a chart upgrade) | **Highest.** Phase 2 already pruned `argocd-cm`'s defaults by accident | Git for configuration; `Retain` on `longhorn-db` | Volumes on the default `longhorn` class are `Delete`: deleting the PVC deletes the data |
| 2 | One VM or its disk image breaks | Medium | Longhorn replicas (3 default, 2 `longhorn-db`), etcd quorum of 3. The Postgres cluster was 3 instances and is 1 since 2026-12-09, so the 2 Longhorn replicas of its volume are the only copy | A *mistake* is replicated to every copy at once |
| 3 | Control-plane quorum lost, or etcd corrupted | **Real here**: Phase 3 flapped the apiservers on this disk | A 3-member etcd tolerates losing one | No etcd snapshot exists anywhere |
| 4 | The Proxmox host or its HDD dies, is stolen, burns, loses power badly | Low, but total | Git on GitHub. Nothing else | Everything that lives in the cluster |
| 5 | A key is lost (Sealed Secrets key, CA key) | One missed export away | Phase 1 step 6 told you to export the sealing key; whether it was done is not verifiable from the repo | Every SealedSecret in a **public** repo, permanently |
| 6 | A compromised cluster or admin session deletes the backups | Low | Nothing | Any backup the cluster can write is one the cluster can delete |

The line to remember: **replication is availability, not backup.** CloudNativePG's synchronous replication
(`dataDurability: required`, removed on 2026-12-09 together with the standbys) guaranteed a `DROP TABLE` reached the standbys before it was acknowledged. Three
Longhorn replicas of a corrupted file are three corrupted files. And all of them sit on one host.

## Targets: RPO and RTO that are honest for one host

**These are commitments to measure against, not measurements.** Nothing has ever been restored on this
cluster, so every RTO below is a guess until [Drill
1](#drill-1-restore-from-nothing-but-the-off-host-copies) and the later rebuild drill replace it with a
number. They are modest on purpose: software cannot buy "zero" on a single host.

| Data class | What it is | RPO target | RTO target | Today |
|---|---|---|---|---|
| Desired state | This repo | 0 (a merge is on GitHub; any clone is a copy) | Minutes to re-apply once a cluster exists | **Met**: GitHub plus the clone on the admin Mac. Add a second mirror |
| Keys | Sealing key, CA key, kubeadm PKI, Argo CD secret, tailnet policy | Copy no older than the last change (the sealing key changes every 30 days) | 30 minutes to fetch and apply | **Unknown**: manual step, unverifiable from the repo |
| Cluster state | etcd: Longhorn's volume inventory, operator-generated Secrets, PV/PVC bindings | 24 hours | 2 to 4 hours if only the control plane is lost | **No snapshot exists** |
| Irreplaceable data | Keycloak's users (the notes in `studyapps` were backed up to the Mac and removed on 2026-12-09; the `databases` Postgres held no rows and was removed the same day) | 24 hours against mistakes; **7 days** against host loss (a weekly pull to another machine) | A few hours per volume | Replicas on the same disk only |
| The whole platform | New hardware, nodes rebuilt, repo re-applied | n/a | "One weekend" once hardware exists. **No target until the rebuild drill**: the node-level steps are not written down (see item 4 below) | Untested |
| Disposable | Metrics, logs, traces, and the buckets that hold them | None | "When convenient" | Parked anyway |

Two honest footnotes. For failure 4 the RTO is dominated by getting hardware, not by software. And the
host-loss RPO improves from 7 days to 24 hours only when an off-host copy becomes automatic ([step
8](#order-of-operations), blocked).

## The off-host copy requirement

> **Every backup that counts toward a target above has at least one copy on hardware that is not the
> Proxmox host, and the cluster cannot delete that copy.**

Why a backup on the same disk is not a backup, for this cluster specifically:

- **Correlated failure.** The seven VMs share one HDD. A Longhorn snapshot, a replica, a bucket in the
in-cluster store and an etcd snapshot file on a control-plane node all die with that disk.
- **Circular dependency.** The plan to back Longhorn up into SeaweedFS stores the backups on Longhorn
volumes. Lose Longhorn and you lose the backups of Longhorn, and you cannot restore them without a working
cluster, which is the thing you just lost. The in-cluster store protects against failures 1 and 2, never 3
or 4. (The roadmap said this already; this is what it costs.)
- **Replication copies mistakes** (see above).
- **Shared credentials.** If the cluster holds a key to the backup target, whoever owns the cluster can
erase the backups: ransomware, a script bug, a fat-fingered `kubectl delete`.
- **IO coupling.** A backup taken on the failing disk accelerates its failure. This cluster has shown
it.

| Where the copy lives | Survives | Counts? |
|---|---|---|
| Same disk (snapshot, replica, in-cluster S3, a file on a node) | Mistakes only | **No.** A convenience copy |
| Another disk in the same host | A disk failure | Partly. Not host loss, theft or fire |
| Another machine in the house (the admin Mac, a NAS) | The host | **Yes**, the minimum |
| Another site (an encrypted cloud bucket, a disk elsewhere) | Fire and theft too | **Yes** |

A copy only counts if it is: on different hardware, **pulled** (nothing in the cluster holds a credential to
it) or immutable, **encrypted** if it can contain Secrets, **restored at least once**, and **visibly fresh**
(you can see its age). The cheapest honest setup is the admin Mac (already on the tailnet, already how
`kubectl` reaches the cluster) plus the password manager for small keys. Anything larger than the password
manager takes needs a second encrypted location. This document does not pick the vendor; it asks you to name
the second location before step 3 and to write it in the [results table](#results-record-these).

## Decisions you can defend

- **Pull, not push.** The Mac fetches from the cluster; no Secret in the cluster holds a credential to
the off-host copy. A broken or compromised cluster cannot reach back and delete it. The price is that a
laptop asleep at 03:00 pulls nothing, so the first version is a weekly ritual you run by hand (and before
every risky change), automated only after it has been boring several times.
- **The Mac is the restore lab.** Validating a backup (can this snapshot be opened, does this dump
load) happens on the laptop, not on the Proxmox host. That costs the fragile disk nothing.
- **A logical dump before WAL archiving, for a small database.** Keycloak's realm configuration is in git,
so losing its database costs users, group membership and MFA enrolments, not configuration. A pulled
`pg_dump` gives RPO 24 hours, works without S3, and restores into any compatible PostgreSQL on a laptop. WAL
archiving (RPO minutes, point-in-time recovery) is the production answer and is blocked.
- **Velero, without its node agent.** An earlier version of this document said no Velero, on two grounds: this
cluster's desired state is mostly in git, and Velero's volume path, a privileged node agent that reads every file
of every volume, is exactly the heavy disk read this hardware cannot afford (and privileged plus hostPath is what
the admission policies flag). The decision to deploy it anyway keeps the first ground as a limit and removes the
second by not using that path: `deployNodeAgent` is off, and volume data moves the way Longhorn already moves
it. Velero asks for a CSI `VolumeSnapshot`; a `VolumeSnapshotClass` of type `bak` turns that into an incremental
Longhorn BACKUP in the existing `longhorn-backups` bucket; Velero records the handle. That needs the CSI snapshot
CRDs and a snapshot controller, which this cluster did not have (`platform/snapshot-controller`, Longhorn's own
sidecar version, v8.4.0, which also unblocks option B of item 8). What Velero adds over Longhorn's nightly job
and git: one backup that ties a namespace's objects to the volume state taken with them, and one `Restore` that
puts both back. Its own bucket, `velero`, holds only object JSON (megabytes).
  Limits to say out loud: **Secrets are excluded** from every schedule (a Velero backup is plain JSON, so it would
copy the Sealed Secrets private key and every credential into a bucket; Secrets come back from git as
SealedSecrets, the sealing key has item 2's procedure); the server holds **cluster-admin** (it has to be able to
restore anything) plus an S3 key, so a compromised Velero pod can read the cluster and delete its own backups
(risk 6 in the table above, unchanged); a snapshot of a running PostgreSQL is crash-consistent, not a dump; only
the four namespaces whose single volume Longhorn already backs up are in the data schedule, so no new volume gets
a first full read; and both schedules are created paused, to be unpaused after the first on-demand backup and
restore have worked. That has now worked **for objects only** ([2026-12-20](#velero-drill-objects-only-2026-12-20));
no Velero backup has moved volume data yet, and both schedules are still paused.
- **Velero UI, one local account, tailnet only.** Velero has no page of its own; the community project
`otwld/velero-ui` (Apache-2.0, third-party, pinned to 0.12.0) is the page that lists backups, schedules and restores,
shows their logs, and can create and delete them (`platform/velero-ui`). Its upstream manifests are not used as
published: they ask for the `latest` tag, have no limits, and a Role that reads Secrets in Velero's namespace, which
is the S3 key. This version has one Role in `backup-system` without Secrets and a cluster-wide read-only role for the
namespace list and CSI snapshots. The risk to say out loud: **whoever can log in can start a Restore, and a Restore
runs as Velero, which is cluster-admin.** So the page is on the tailnet only, behind a login, with one local account
whose password nobody has seen: `scripts/seal-velero-ui.sh` creates it unprinted, and you read it from the cluster
when you need it. Single sign-on through Keycloak is the better answer and is not done: the `homelab` realm was
imported once and is not managed from git, so a client for it has to be created in the Keycloak admin console (your
admin login, not mine), and then the page needs that client's secret and an RBAC policy file. That is the follow-up.
- **Local Longhorn snapshots are called snapshots, not backups.** Cheap insurance against the most
likely failure (a mistake), and honest about not being protection against the least likely and most total
one.
- **Opt-in recurring jobs, never the `default` group.** A Longhorn job that applies to every volume
unless told otherwise schedules a disk storm by default. Opt volumes in by label, a few at a time.
- **`Retain` is a seatbelt, not a backup.** It stops a deleted PVC from deleting data. It does nothing
about corruption or the host.
- **The same stop line as Phase 3.** The roadmap's measured gate is reused verbatim, not reinvented.

## Inventory: what to protect, and how

| # | Item | Without a copy you lose | NOW | GATED | BLOCKED on S3 or SSD |
|---|---|---|---|---|---|
| 1 | **Git repo** | The desired state of every Application under `clusters/homelab/` | Second mirror; confirm `main` is protected | none | none |
| 2 | **Sealing key** | Every SealedSecret in git, for good | Export, verify fingerprint, password manager | none | none |
| 3 | **CA key** (`lab-ca-root`) | Device trust, Argo CD's `rootCA` | Export encrypted | none | none |
| 4 | **Node level**: kubeadm PKI and config, etcd tuning, CoreDNS stanza; tailnet policy, DNS, DHCP exclusion | Ability to rebuild nodes the same way | Copy PKI (encrypted), export configs privately, check cert expiry | Proxmox backup of the 3 control-plane VMs | none |
| 5 | **etcd** | API objects not in git, and Longhorn's inventory | Snapshot, pull to the Mac, validate there | none | none (S3 would only add a same-host copy) |
| 6 | **Argo CD** | `argocd-secret`, the record of how it was installed | Export, write the install down | none | none |
| 7 | **Longhorn volume data** | The data | `Retain` patch, opt-in local snapshots | Backup to NFS on **another machine**, one volume at a time | Backup target in the in-cluster S3 (**running since 2026-12-10**; first backup done, Nexus restored once into a scratch volume, files only), plus copy-out still to do |
| 8 | **Keycloak database** | Users, passwords, MFA, sessions | Logical dump pulled to the Mac | CNPG volume-snapshot backups (the CSI snapshot CRDs are declared in `platform/snapshot-controller`, not synced yet; see below) | WAL archiving and base backups (point-in-time recovery) |
| 9 | **Hand-applied workloads** (homepage in `default`, ingress-nginx, the MetalLB install) | Probably the data you care most about | Adopt into git; logical dumps of their databases | as item 7 | Velero (`platform/velero`, running, both schedules paused): object backup of every namespace, daily once unpaused; one on-demand backup and restore of `app-dev`'s objects worked on 2026-12-20 |
| 10 | **Disposable** (Prometheus, Loki, Tempo) | History, not function | Nothing, by design | none | none |

### 1. The git repo

Source of truth for configuration, so protect it from the boring failures: GitHub is one provider and one
account (lockout, a bad force-push). NOW: keep the admin clone current and add a second mirror (`git clone
--mirror`, refreshed weekly, or a push mirror to another host). Everything in the repo is safe to copy
anywhere: SealedSecrets are ciphertext by design. Whether `main` is protected and the `validate` check is
required (Phase 0, item 3 on the roadmap) is a GitHub setting this repo cannot show; check it. The rebuild
test is [Drill 1, step A5](#drill-1-restore-from-nothing-but-the-off-host-copies).

### 2. The sealing key

What the repo itself tells you:

- The controller renews its key every **30 days** (`keyrenewperiod: 720h`) and keeps the old ones.
The first renewal falls around **2027-01-04**.
- Every sealing script seals against the committed `platform/sealed-secrets/pub-cert.pem`, and
`scripts/lib/seal.sh` fetches a certificate only if that file is empty. That certificate is valid from
2026-12-05, so **every SealedSecret those scripts produced belongs to the first key** (I cannot see whether
anything was ever sealed by hand against a newer one). That key is the one a rebuild cannot do without.
- This is a **public** repo. The ciphertext, including everything in git history, is permanent.
Whoever holds the private key can decrypt every secret ever committed. The key is therefore the most
sensitive file you own, and losing it is as bad as leaking it: for a leak the only fix is rotating every
secret *value*, because the ciphertext cannot be unpublished.

NOW (read-only, one API call):

```bash
kubectl -n security-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml > sealed-secrets-key-$(date +%F).yaml
```

That filename pattern is already git-ignored. It is a `v1 List` with every key, and `kubeseal` reads it
directly. Store it in the password manager, not in the repo, not in a plain cloud note. **Verify it is the
right key, not just a file**: its certificate fingerprint must equal the repo's.

```bash
# fingerprints of every key in the backup (the file base64-encodes each tls.crt)
grep 'tls.crt:' sealed-secrets-key-*.yaml | awk '{print $2}' | while read -r c; do echo "$c" | base64 -d | openssl x509 -noout -fingerprint -sha256; done
openssl x509 -in platform/sealed-secrets/pub-cert.pem -noout -fingerprint -sha256   # one line above must match this
```

Chore: **re-export after every renewal** (monthly). A quick staleness check: the number of keys in the
cluster (`kubectl -n security-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key --no-headers
| wc -l`) must equal the number of keys in your backup.

### 3. The CA key

`lab-ca-root` (namespace `cert-manager`) holds the private key of the CA behind `*.lab.internal`. Its public
certificate is already in git (`rootCA` in `platform/argocd-config/oidc.config`). It is a 10-year
certificate with `rotationPolicy: Never`, so devices trust one key for a decade. Lose the key and
cert-manager can mint a new CA, but every device must re-trust it, `scripts/export-lab-ca.sh` must rewrite
`oidc.config`, and a PR must land. Cheap for one Mac, tedious for many devices. NOW: export the Secret next
to the sealing key (same handling) and check that the key matches the public certificate in git (Drill 1,
step A2). Leaf certificates need no backup; cert-manager re-issues them.

### 4. Node level: what exists only on the nodes and in admin consoles

This is the largest gap in "rebuildable from git". The repo records what runs *on* the cluster, not how the
cluster itself was built. Outside git, by design or by history:

- `/etc/kubernetes/pki` on each control plane (cluster, etcd and front-proxy CAs, service-account key),
the `kubeadm-config` ConfigMap, and the etcd tuning (heartbeat 500 ms, election timeout 5000 ms) in
`/etc/kubernetes/manifests/etcd.yaml` and `kubeadm-config`.
- The kubelet configuration, the container runtime, Tailscale on each node (nodes advertise their
Tailscale address as `InternalIP`), and the flannel overlay (which runs on the LAN).
- The CoreDNS `lab.internal` stanza (Phase 1 step 4, deliberately not in git).
- Outside the cluster entirely: the **tailnet policy** (groups, grants, `tag:k8s` ownership; `rbac.md`
says this repo does not manage it), the Tailscale split-DNS entry, and the router's DHCP exclusion for
`10.10.10.200-220`. The tailnet policy contains identities: keep its copy out of this public repo.
- The Argo CD install itself (item 6) and the Tailscale operator with its `operator-oauth` Secret.

NOW: copy `/etc/kubernetes/pki` once (encrypted; it holds the cluster CA keys, treat it like the sealing
key), export `kubeadm-config` and the Phase 1 CoreDNS backup to **private** notes (raw output can carry
tailnet names; do not commit it; if you want it in git, commit a sanitised extract of the
`etcd.local.extraArgs` only), save the tailnet policy text, and write down the node rebuild steps while you
still remember them. Also run the read-only `sudo kubeadm certs check-expiration` on each control plane:
kubeadm's own certificates last **one year** and are renewed by `kubeadm upgrade`, the roadmap calls this a
375-day-old cluster, and the nodes are on different patch versions, so the repo cannot tell you when each
last renewed. Expiry is the quietest way to lose a control plane.

GATED, optional: a Proxmox-level backup (`vzdump` or Proxmox Backup Server) of the **three control-plane VMs
only**. It captures every node-level detail above in one go. It also reads whole disks on the shared HDD:
try one VM at night under the stop line. Leave the workers out: VM images taken at different moments give
Longhorn replicas of different ages, so treat VM backups as the way to recover control planes and node
configuration, not data.

### 5. etcd

Why it matters beyond "the API objects": etcd holds every Secret the operators generated, the PV and PVC
bindings, and (my understanding of Longhorn's design, check its disaster-recovery docs) **Longhorn's own
inventory of volumes, replicas and engines as custom resources**. Lose etcd and the replica files stay on
disk with nothing pointing at them. Unless encryption at rest is enabled (not verifiable from the repo), an
etcd snapshot also holds every Secret in plain base64: **a snapshot is as sensitive as the sealing key**.
Encrypt it before it leaves the node's secure surroundings, keep it mode 600.

NOW, with a gate. First measure (read-only), because the repo does not know the database size:

```bash
kubectl -n kube-system exec etcd-<cp-node> -- etcdctl --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key endpoint status -w table
```

If the DB is tens of MB the snapshot costs a fraction of a second of sequential IO; if it is gigabytes, stop
and find out why before doing anything. Then take one snapshot from one member, copy it off, and delete it
on the node at once (the usual landing place is the etcd data directory, the host path the pod already
mounts, and a file there is as large as the database):

```bash
# same flags as above, then:  snapshot save /var/lib/etcd/snapshot-<date>.db
# copy off (scp or sftp from the node), then delete it on the node
# validate on the Mac:        etcdutl snapshot status snapshot-<date>.db -w table
```

This is the standard kubeadm recipe; I could not run it here. Confirm that `etcdctl` exists in your etcd
image and that `etcdutl` is installed on the Mac (the etcd release ships both; on macOS `brew install
etcd`). Cadence: weekly by hand and **always before an upgrade** (see [Phase 5, upgrade
policy](phase-5-hardening.md#5-upgrade-policy)). Do **not** defragment: it is heavy IO on a member and buys
nothing at this size.

An etcd restore into the live cluster rewinds *everything* to snapshot time, including Longhorn's view of
which volumes exist. It is the last resort, after rebuilding a lost member from the surviving two (`kubeadm`
remove and re-join) fails. Do not rehearse it on the live cluster. What the drill proves instead is that the
snapshot is a valid, complete etcd database; restoring into a scratch control plane needs spare capacity and
is blocked.

### 6. Argo CD

Applications and AppProjects are in git (`root` points at `clusters/homelab/`), repository credentials do
not exist (public repo), and users come from Keycloak. What is **not** in git: `argocd-secret` (the session
signing key and the local `admin` password hash), the installer defaults in `argocd-cm` (the object
`argocd-config` once pruned, see Phase 2), and **how Argo CD was installed**: `bootstrap/` holds only the
root Application and `docs/bootstrap.md` starts at "Argo CD is already running" (v3.2.2, namespace
`gitops-system` instead of the manifest's default `argocd`). NOW: take the official export (`argocd admin
export`, check `argocd admin --help` for your build; the output contains secrets, so encrypt it), keep the
`argocd-cm.backup.yaml` habit from Phase 2 before any sync that adopts a live object, and write down the
install command so the rebuild does not start with a guess. Rebuild is then: install the same version,
`kubectl apply -f bootstrap/root-app.yaml`, repeat Phase 2's two manual steps (realm import,
`argocd-config`).

### 7. Longhorn volume data

Classes in git: `longhorn` (3 replicas, `Delete`), `longhorn-db` (2, `Retain`), `longhorn-single` (1,
`Delete`, for software that replicates itself). All of them live on the same physical storage, so the
replica count buys node and VM resilience, not host durability (I could not verify from the repo whether the
workers' disks are one drive or an array). The roadmap measured **153 GiB** scheduled before Phase 2 added
the database; if that counts every replica, the logical data is smaller. Check each volume's actual size
before sizing anything.

NOW:

- **Make the irreplaceable volumes `Retain`.** Today deleting a PVC on the default class deletes the
data. For each volume of a hand-applied workload (none left that holds data: `studyapps` and `databases` were removed on 2026-12-09), `kubectl patch pv <pv> -p
'{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'`. It is a metadata edit with no IO, reversible, and
the objects are not managed by Argo CD, so there is no drift to fight. Re-adopting a retained volume is a
procedure (clear the PV's `claimRef`, bind a new PVC by `volumeName`); step B2 of the drill rehearses it.
- **Opt-in recurring snapshots** (a RecurringJob per group, volumes labelled in, per Longhorn's
`recurring-job.longhorn.io/...` convention, check the 1.10 docs): retain 3, one job at a time, off the hour
and spaced at least 10 minutes apart, nothing hourly, no filesystem trim. A snapshot is cheap to take;
deleting old ones merges layers (IO), and each snapshot is a custom resource (an etcd write). Snapshots are
**crash-consistent only**, fine as insurance, not a substitute for dumps of databases. They protect against
mistakes, not against losing the disk.

GATED: a Longhorn **backup target on NFS on another machine**, if you own one. It is the only path that gets
volume data off-host without S3. The first backup of a volume reads every used block (a long sustained read
on the shared HDD); later ones are incremental. One volume at a time, watching the stop line, with
Longhorn's concurrent-backup limit set low (the setting name varies by version, check Settings in 1.10.1).
The nodes then hold credentials to the share, so protect it on the NAS side too.

DECLARED (2026-12-10, `platform/longhorn/extras`): the backup target is the `longhorn-backups` bucket of the
in-cluster store, and one opt-in job, `nightly-backup` (04:30 UTC, keep 7, one volume at a time), backs up the
Jenkins and Keycloak database volumes and the Nexus volume (and, since SonarQube was synced on 2026-12-11, its database volume, labelled in the same way; Nexus was synced on 2026-12-10; its StatefulSet
template carries the labels, so the volume was born opted in). Volumes opt in by PVC label, never through the `default` group, which
would also back up SeaweedFS's own volumes into itself. The first run and one restore have happened; both results follow.

RESULT, first run (2026-12-10, 04:30 UTC): all three volumes completed, one at a time: Jenkins 660 MiB in 46 s,
the Keycloak database 938 MiB in 33 s, Nexus 536 MiB in 18 s; the bucket then held 441 objects (298.8 MiB).
**It stalled the control plane for about 45 seconds** (04:30:19 to 04:31:02). etcd's leader logged late
heartbeats ("slow disk") and disk syncs of 1.2 to 1.5 s; etcd logged 752 (cp1) and 822 (cp3) slow-operation
lines in two minutes, the slowest about 15 s; all three API servers logged etcd retries; `/readyz` failed once,
at 04:30:43, and passed at the next sample; the controller-manager on cp2 and the scheduler on cp3 exited (exit
code 1) and were restarted by the kubelet, most likely after failing to renew their leader leases. Nothing was lost and nothing needed repair. Running
one volume at a time was not enough. The same two components also restarted at 00:48 and 02:40 that night,
before any backup, so this disk does this on other heavy events too. A sampler that checked every 20 to 45 s
missed the stall; the logs caught it. The job runs every night at 04:30; later runs are incremental and have
not been measured, and every volume added to the job adds to it. SonarQube's database (the fourth) joined on
2026-12-11; its first run is the 04:30 UTC run that night, not yet observed.

RESULT, restore drill (2026-12-11): the Nexus backup (the 04:31 snapshot, 536 MiB used) was restored into a
scratch one-replica volume in 59 s, and a throwaway busybox pod mounted it read-only 34 s later. The layout,
the 81 blob files and the other file counts matched the live volume, and `db/nexus.mv.db` had the snapshot's
size (3,047,424 bytes) where the live file has since grown to 9.9 MB. The drill took 137 s end to end, then
deleted every object it had made (pod, claim, PV, volume, namespace) by exact name; the original volume was
untouched throughout. The control plane stayed up: `/readyz` was ok at every sample, nothing restarted and
there were no slow disk syncs, though etcd still logged 546 (cp1), 17 (cp2) and 488 (cp3) slow-operation lines
in the 165 s window, so a restore is not free. **What it does not prove:** that Nexus starts on the restored
data (a second JVM start on the shared disk), that the database inside is consistent (a file of the right size
is not a checked H2 database), that the Jenkins or Keycloak volumes restore (the Keycloak volume is a Postgres
crash-recovery test), or anything off-cluster.

Still to do: restore the other two volumes, start Nexus from a restored volume once the disk allows it, and a
copy-out job (a read-only S3 identity for the copier) so a copy leaves the cluster. Until then it is not
disaster recovery. The store holds roughly 20 GiB, and the three volumes use about 2.1 GiB between them today,
so size is not the constraint yet.

### 8. The Keycloak database (CloudNativePG)

| Option | RPO | Needs | State |
|---|---|---|---|
| A. Base backups plus WAL archiving to object storage | Minutes, point-in-time | The S3 store. Check the CNPG docs for 1.30: native `barmanObjectStore` support is being replaced by the Barman Cloud plugin, which is more moving parts | **BLOCKED** |
| B. CNPG backups as Longhorn volume snapshots | The schedule | CSI snapshot CRDs and a snapshot controller (declared in `platform/snapshot-controller`, not synced yet; until then the cluster has only Longhorn's own `snapshots.longhorn.io`, checked 2026-12-05); becomes off-host only with a Longhorn backup target | **BLOCKED** until that is synced |
| C. `pg_dump` pulled to the Mac | 24 hours | Nothing in the cluster | **NOW** |

Recommendation: C now, A when the store exists, B only if A proves too heavy. Sketch for C (untested; run it
against a **replica**, which spares the primary, and confirm the pod name and local authentication on the
first run):

```bash
kubectl -n identity get cluster keycloak-db                 # find a replica instance
kubectl -n identity exec <replica-pod> -c postgres -- pg_dump -Fc keycloak > keycloak-$(date +%F).dump
```

The database is small, so this is a brief read. `enableSuperuserAccess: false` means no `postgres` password
exists, but a local-socket connection from inside the pod needs none. A long dump on a hot standby can be
cancelled by replay conflicts; at this size that is unlikely, and a retry is cheap. (The old Postgres in `databases` held no rows and was removed on 2026-12-09, so there is nothing else to dump.)

### 9. Hand-applied workloads

The default-namespace homepage, ingress-nginx and the MetalLB install are on the roadmap's "adopt what is
running but not in git" list; none of them holds data worth a backup. The data-holding hand-applied
workloads are gone: BookStack and its MariaDB on 2026-12-06, `studyapps` (Trilium, OnlyOffice, Redis,
RabbitMQ; Trilium's notes were backed up to the Mac first) and the `databases` Postgres (no rows) on
2026-12-09. Adoption into git is the configuration backup (never copy Secret values). Pin the exact
image digests when adopting: an unpinned image such as the `bitnami/redis:latest` that `studyapps` ran cannot be re-pulled
identically later.

### 10. Disposable

Prometheus, Loki, Tempo and the buckets they use are not backed up, on purpose: Phase 3 already says logs
and traces are acceptable to lose. Not backing them up is what keeps the 60 GiB for what matters.

## IO budget and the stop line

Reuse the roadmap's measured gate. Read control-plane IO pressure (`/proc/pressure/io`, the `avg10` figure)
on a control-plane node.

- **Before** any GATED step: control-plane `avg10` under about 15% for a few samples.
- **Abort and undo** if `avg10` stays above 30% for about 40 seconds, or `/readyz` fails twice.
- One heavy thing at a time; never two backup activities in the same window.

| Step | Cost | Kind |
|---|---|---|
| Key exports, `kubeadm-config` | A few API reads | Negligible |
| etcd snapshot | Read plus write of the DB size once, one fsync | Small if the DB is small: measure first |
| Replica `pg_dump` | A short read of a small database | Small |
| `Retain` patch | None | None |
| Local snapshots | Cheap to take, costly to delete, an etcd write each | Small, accumulating |
| Longhorn backup, first run per volume | Reads every used block | **Heavy**: one at a time. Measured on 2026-12-10: three volumes, one at a time, still stalled the control plane for about 45 s ([section 7](#7-longhorn-volume-data)) |
| Proxmox backup of a VM | Reads the whole disk | **Heavy**: one VM, at night |

A calm schedule, if you automate later: snapshots at 03:10, DB dump at 04:10, Longhorn snapshots staggered
from 04:30, the Mac pulls at 06:00. Never all at 02:00.

## Order of operations

The order is cheapest and most loss-preventing first. A lost sealing key is unrecoverable and costs one API
read to prevent, so it goes before everything else.

0. **Decide (no cluster).** Name the second location. Check `main` protection. Make the inventory table
above your private checklist. Confirm the password manager can hold the key files.
1. **Keys (NOW, reads only).** Sealing key (export, fingerprint, password manager), CA key, `kubeadm
certs check-expiration` on each control plane, `/etc/kubernetes/pki`, `kubeadm-config`, the CoreDNS backup,
the tailnet policy, `argocd admin export`. Write down the node rebuild and the Argo CD install.
2. **Seatbelts (NOW, metadata only).** List the irreplaceable PVs, patch them to `Retain`. Add the git
mirror.
3. **etcd (NOW, gated).** Measure, snapshot once, pull, validate on the Mac. Weekly by hand after that.
4. **Database dumps (NOW).** `keycloak-db`, the only database left (`databases` was removed on 2026-12-09).
5. **[Drill 1](#drill-1-restore-from-nothing-but-the-off-host-copies).** Only after steps 1 to 4. Fix
what it finds before adding anything else.
6. **Local snapshots (GATED, a PR).** RecurringJob manifests, opt-in labels, a few volumes, measured for a
week against the stop line before adding more.
7. **Volume backup to NFS on another machine (GATED, optional).** One volume, observed, then the rest.
8. **Everything still BLOCKED**, after the SSD and the Phase 3 un-park: CNPG WAL
archiving, copy-out with a freshness alert (Alertmanager has to exist first), the rebuild drill.

## Drill 1: restore from nothing but the off-host copies

One drill. It uses only what exists after steps 1 to 4. **Part A runs with no cluster access** (unset
`KUBECONFIG` or turn Tailscale off): a restore that quietly reads from the cluster proves nothing. Time
every step.

### Part A: from the off-host copies only (no load on the cluster)

| Step | "Break" (what we pretend is lost) | Restore from | Proof of success |
|---|---|---|---|
| A1 Sealing key | The controller's key, with the cluster | Seal a **dummy** value against the repo's `pub-cert.pem`, then `kubeseal --recovery-unseal --recovery-private-key <backup file> < dummy.sealed.yaml` | The dummy comes back exactly, and a backup fingerprint equals `pub-cert.pem`'s. Optionally unseal a real repo SealedSecret straight into `shasum -a 256` and compare the hash with the live Secret's later (never print the value) |
| A2 CA key | `lab-ca-root` | The exported Secret | The key's public half equals the certificate's, and that certificate's fingerprint equals the one in `oidc.config`'s `rootCA` |
| A3 etcd | The control plane's data | `etcdutl snapshot restore` into a scratch directory, then a throwaway single-member `etcd` on the Mac | `etcdctl get /registry/namespaces/ --prefix --keys-only` lists `identity`, `gitops-system`, `security-system`, `longhorn-system`; keys under `/registry/longhorn.io/` exist (this also tests the Longhorn claim above). **Delete the directory afterwards: it holds every Secret in plain base64** |
| A4 Keycloak DB | `keycloak-db` | `pg_restore` into a throwaway PostgreSQL 17 container (same major version as the cluster) | The `realm` table lists `master` and `homelab`; `user_entity` has the users you expect |
| A5 The repo | GitHub | A fresh clone of the mirror | `./scripts/validate.sh` prints ALL CHECKS PASSED on it (proves the repo is self-contained) |

### Part B: in the cluster, one small scratch volume

Run only when control-plane `avg10` is calm; watch it throughout. A throwaway pod and a 1 GiB PVC in
`app-dev` (empty, applied by hand, deleted after; not in git).

| Step | Break | Restore | Proof |
|---|---|---|---|
| B1 Snapshot | Write a payload and record its SHA-256; take a Longhorn snapshot; overwrite the payload | Revert (or clone) the volume from the snapshot | SHA-256 matches the recorded one. **Record the time: it is your first real RTO number** |
| B2 Retain | Set the scratch PV to `Retain`; delete the PVC | Clear the PV's `claimRef`; bind a new PVC with `volumeName` | The data is intact and a pod mounts it |

### Part C: close it

Delete every scratch object and file (the etcd directory first), fill in the results table, and
**overwrite the targets table with measured numbers**.

Pass means: every proof above held, Part A needed no cluster access, and you have a number for each step.
The drill does **not** prove: a restore into a running Kubernetes control plane, a rebuild on new hardware,
or anything stored in S3 (blocked). A second drill, rebuilding the platform from the repo and the off-host
copies on a scratch cluster (a kind cluster on the Mac does not load the Proxmox host, but cannot run
Longhorn), waits for the SSD.

### Results (record these)

| Item | Date | Time taken | Result | Note |
|---|---|---|---|---|
| Second location chosen | | | | |
| Sealing key backup verified (A1) | | | | |
| CA key verified (A2) | | | | |
| etcd snapshot: size, duration, peak `avg10` | | | | |
| etcd snapshot validated and restored locally (A3) | | | | |
| DB dump restored (A4) | | | | |
| Repo rebuild check (A5) | | | | |
| Snapshot revert (B1), RTO | | | | |
| Retain re-adoption (B2) | | | | |
| Longhorn nightly backup, first run, 3 volumes (extra to this drill) | 2026-12-10 | 46 s, 33 s, 18 s | Completed; control plane stalled about 45 s | 660, 938, 536 MiB used; see section 7 |
| Longhorn restore of the Nexus backup into a scratch volume (extra to this drill) | 2026-12-11 | 59 s restore; pod mounted it 34 s later | Files match the live volume | Files only; Nexus not started on it |
| Velero backup of `app-dev`'s objects, restored into the scratch namespace `restore-drill` (extra to this drill) | 2026-12-20 | 11 s backup; 16 s restore | 18/18 items backed up, 11/11 restored, the copies match the live objects; two findings | Objects only: no Secrets, no volumes, no pods started; see [the drill](#velero-drill-objects-only-2026-12-20) |

### Velero drill, objects only (2026-12-20)

The first Velero backup and restore, run with the user's approval on 2026-12-20 as an objects-only drill of
`app-dev`: copy the namespace's objects into a scratch namespace, start nothing, compare, and delete the copy.
Both are on-demand objects named `drill-app-dev-20261220` in `backup-system`. The API servers were checked
before each step and did not restart.

**Backup** (13:50:24 to 13:50:35 UTC): `includedNamespaces: [app-dev]`, `includeClusterResources: false`,
`snapshotVolumes: false`, `defaultVolumesToFsBackup: false`, and `excludedResources` of `secrets`, `events` and
`events.events.k8s.io`, the same exclusions as the schedules. `ttl: 168h`, so it expires on 2026-12-27.
Result: **18 of 18 items, 0 warnings, 0 errors.**

**Restore** (13:51:47 to 13:52:03 UTC) into a new namespace, `restore-drill`, with `namespaceMapping`
`app-dev: restore-drill` and `restorePVs: false`. Excluded: Ingresses and cert-manager Certificates and
CertificateRequests (so the copy could not claim the live host name or ask for a certificate), ReplicaSets and
Pods (their controllers own them), Endpoints and EndpointSlices (the Service controller makes them), and events.
A `resourceModifier` ConfigMap, `drill-replicas-zero`, held one merge-patch rule that set every Deployment to
`replicas: 0`. Result: **11 of 11 items, 1 warning** (`kube-root-ca.crt` already existed, because Kubernetes
puts that ConfigMap in every new namespace); the `default` ServiceAccount was skipped; **no pod started.**

**Compared with the live `app-dev` objects:**

- **Identical:** the Deployment's pod template; the Service's ports and selector (it got a new ClusterIP, as
any new Service does); the ServiceAccount; the RoleBindings `group-developers-app-dev-edit` and
`group-sre-app-dev-edit`; the LimitRange; the ResourceQuota.
- **Argo CD did not notice the copy.** `mnmsw-api-spec-dev` stayed Synced and Healthy. Argo CD tracks what it
owns by annotation, so the restored copies were not adopted into the Application.

**Findings:**

1. **A SealedSecret does not survive a move to another namespace.** `registry-pull` came back with its
encrypted data byte for byte, but the controller could not decrypt it in `restore-drill` ("no key could decrypt
secret (.dockerconfigjson)"). That is the strict scope working as designed: the namespace and name are part of
the encryption, so a copy in another namespace cannot be read by whoever controls that namespace. A restore into
a **different** namespace needs the value resealed for that namespace (`scripts/seal-registry-pull.sh` only
seals for `app-dev`, `app-staging` and `app-prod`); a restore into the original namespace should decrypt, but
this drill did not test that.
2. **The namespace came back without `app-dev`'s Pod Security labels.** The backup excluded cluster-scoped
objects, so Velero created a bare `restore-drill` namespace. In this cluster namespaces come from git (the
`platform-namespaces` Application), and `manifests-daily` sets `includeClusterResources: true`. **For a real
restore: sync the namespaces from git first, then restore with Velero**, so every object lands in a namespace
that already enforces its Pod Security level.

**Cleanup** (13:52:58 UTC): the `restore-drill` namespace and the `drill-replicas-zero` ConfigMap were deleted.
The Backup and Restore objects were kept as the record (the backup expires on 2026-12-27). **Both schedules,
`manifests-daily` and `data-nightly`, are still paused.** This drill meets the precondition in
`platform/velero/extras/schedules.yaml` ("after the first on-demand backup and restore have worked") **for
objects only**; unpausing is a separate decision.

**What it does not prove:** any volume data through Velero (no CSI snapshot, so the path `data-nightly` uses,
a snapshot turned into a Longhorn backup, has not run once); Secrets (excluded by design); cluster-scoped
objects; a restore into the original namespace, which is the real-incident case; that pods start from the
restored objects (no pod ran, and the image pull secret could not be decrypted); or a restore from a copy
outside the cluster (the `velero` bucket is in the same in-cluster store).

## Verify (ongoing)

| What | Check | Stale means |
|---|---|---|
| Sealing key backup | Key count in cluster equals key count in the backup; a fingerprint matches `pub-cert.pem` | A renewal happened and you did not re-export |
| etcd snapshot | `etcdutl snapshot status` succeeds; file age under 7 days | Last-resort restore point is old |
| DB dump | A restore test into a container each quarter | An untested dump is a hope |
| Local snapshots | `kubectl -n longhorn-system get snapshots.longhorn.io` is bounded by the retain count | A job is not pruning, space is leaking |
| Off-host copy | Its age, read on the off-host machine itself | The whole premise of the phase |
| Control-plane IO | `avg10` before and after each new job | The schedule is too heavy |

## Rollback

| Problem | Undo |
|---|---|
| A job pushes control-plane IO past the stop line | Stop it; remove the RecurringJob (revert the PR) or abort the backup. Delete accumulated snapshots gradually, since deleting is IO too |
| Snapshots fill the Longhorn disks | Lower `retain`; remember the 25% reserve per disk from the Phase 3 capacity note |
| A snapshot file left in the etcd data directory | Delete it now. A full etcd volume is an outage |
| `Retain` patch regretted | Patch the PV back to `Delete` |
| A key backup leaked (plain cloud note, wrong chat) | Treat it as a compromised key. Sealing key: new key and **rotate every secret value**, since the old ciphertext is public. CA key: re-issue and re-trust everywhere |
| A backup you cannot decrypt | You never ran Drill 1. This is why it exists |

## Limits (say these out loud in an interview)

- **Only two things have been restored on real infrastructure:** the Nexus volume, into a scratch volume, with
its files compared to the live copy (2026-12-11), and `app-dev`'s objects, through Velero into a scratch
namespace where no pod started (2026-12-20). Nexus was not started on its volume, no Velero restore has moved
volume data, and nothing else has been restored. The targets are guesses until the drill measures them. A plan that has never been run is not a
recovery capability.
- **The nightly backup can stall the control plane.** The first run did, for about 45 s. It repeats at 04:30 UTC
every night; later runs are incremental and unmeasured. Until the disk caps or an SSD, check the control-plane
restart counters after a night's run.
- **One host is one failure domain.** Replicas, replication and the in-cluster store are availability.
Only a copy on other hardware counts, and until step 7 or the SSD, **Longhorn data has no off-host copy**:
it survives a deleted volume (with a snapshot) and does **not** survive losing the host.
- **The in-cluster store is circular** for Longhorn backups (they sit on the storage they back up). It is a
convenience tier; the off-host copy is the backup.
- **No point-in-time recovery** for any database until WAL archiving, which is blocked. Snapshots are
crash-consistent, not application-consistent. Freshness is manual: a laptop that sleeps pulls nothing, and
alerting on backup age needs Phase 3.
- **Etcd snapshots and `/etc/kubernetes/pki` are crown jewels.** If [Secret encryption at rest](phase-5-hardening.md#8-audit-logging-and-the-node-level-batch)
is enabled, its key joins the backup set, or the snapshot cannot be read.
- **The node rebuild is not written down**, and the tailnet policy and Proxmox host configuration are
outside the repo. A cluster rebuilt from git alone is not yet possible.
- **Checked on 2026-12-05:** etcd on cp1 is about 84 MiB, the CSI snapshot CRDs are missing, and the
apiserver has no audit or encryption flags. **Unverified:** whether the sealing key was exported, whether
the workers' disks are one drive or an array.
