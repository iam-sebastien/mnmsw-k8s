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

## 3. Recover persistent data

Restore data in dependency order:

1. Storage and CSI components.
2. Database operators and database volumes.
3. Identity services.
4. Artifact and CI services.
5. Application workloads.

Use the platform-specific procedures in `docs/phase-4-resilience.md`. A Longhorn replica or
in-cluster object store is not an off-host disaster-recovery copy; verify the backup location and
restore the copy outside the original failure domain.

## 4. Validate the recovery

Record:

- Recovery start and end times.
- Restored commit and image digests.
- Data-loss window.
- Failed steps and manual interventions.
- Application health and alert delivery.

Do not mark a recovery drill successful because Kubernetes objects exist. A successful drill proves
that the service answers, its data is present, and operators can execute the runbook without
undocumented steps.

## 5. After-action update

Open a pull request that updates the recovery evidence, removes obsolete steps, and records the next
drill date. Recovery documentation is part of the desired operational state.
