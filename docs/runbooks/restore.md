# Recovery runbook

This runbook is a repository-level checklist. It does not claim that recovery is complete until
the commands have been exercised and the results recorded.

## 1. Recover desired state

1. Clone this repository at the last known-good commit.
2. Confirm the cluster API and storage systems are available.
3. Apply `bootstrap/root-app.yaml` once.
4. Watch the root Application and child Applications until their health is known.
5. Resolve any `OutOfSync`, `Degraded` or missing-CRD condition before restoring workloads.

```bash
kubectl apply -f bootstrap/root-app.yaml
kubectl -n gitops-system get applications
kubectl -n gitops-system get applications -o wide
```

## 2. Recover encrypted configuration

Sealed Secrets require the controller private key. Restore that key through the documented
protected-key procedure; never commit it to this repository or place it in a Velero object backup.
After the controller is healthy, confirm representative SealedSecrets decrypt successfully.

```bash
kubectl -n security-system get pods
kubectl -n app-dev get sealedsecret,secret
```

## 3. Restore objects with Velero, after Git

Velero puts back objects that Git does not hold. It comes after sections 1 and 2, never instead of them,
because the first Velero drill (2026-12-20, `docs/phase-4-resilience.md`, "Velero drill, objects only")
showed two traps:

1. **Sync the namespaces and other cluster-scoped objects from Git first.** The `platform-namespaces`
   Application creates every namespace with its Pod Security labels (`platform/namespaces/`). A Velero
   backup taken without cluster resources (`includeClusterResources: false`, as in the drill) brings a
   namespace back bare: no Pod Security labels, so the restored workloads land in a namespace that
   enforces nothing. Check the labels before you restore into it.
2. **A SealedSecret restored into a different namespace cannot be decrypted.** The strict scope ties the
   ciphertext to its namespace and name. In the drill, `registry-pull` came back with identical encrypted
   data and the controller still reported "no key could decrypt secret". Restore into the original
   namespace, or reseal the value for the new namespace from its source. Velero backups exclude Secrets,
   so every decrypted Secret comes from a SealedSecret.

```bash
kubectl -n gitops-system get application platform-namespaces
kubectl get namespace <namespace> --show-labels    # pod-security.kubernetes.io/* present
kubectl -n backup-system get backups.velero.io     # pick the backup, then create the Restore
```

## 4. Recover persistent data

Restore data in dependency order:

1. Storage and CSI components.
2. Database operators and database volumes.
3. Identity services.
4. Artifact and CI services.
5. Application workloads.

Use the platform-specific procedures in `docs/phase-4-resilience.md`. A Longhorn replica or
in-cluster object store is not an off-host disaster-recovery copy; verify the backup location and
restore the copy outside the original failure domain.

## 5. Validate the recovery

Record:

- Recovery start and end times.
- Restored commit and image digests.
- Data-loss window.
- Failed steps and manual interventions.
- Application health and alert delivery.

Do not mark a recovery drill successful because Kubernetes objects exist. A successful drill proves
that the service answers, its data is present, and operators can execute the runbook without
undocumented steps.

## 6. After-action update

Open a pull request that updates the recovery evidence, removes obsolete steps, and records the next
drill date. Recovery documentation is part of the desired operational state.
