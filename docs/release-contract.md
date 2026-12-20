# Release and promotion contract

This repository records deployment intent. It does not build application images.

## Required evidence before promotion

The CI repository must provide:

1. Tests passed for the source revision.
2. An image built from the reviewed source revision.
3. Vulnerability scanning completed with the release policy.
4. An SBOM and build provenance.
5. A Cosign signature for the immutable image digest.
6. For production, a separately signed QA attestation for the exact digest.
7. A registry push that can be resolved by digest.
8. A rollback digest and release identifier.

The promotion job must verify the signature again before opening a pull request. The GitOps
repository must never promote a mutable tag or the all-zero placeholder digest.

## Promotion order

```text
build → scan/sign → dev → verify → staging → verify/security test → approval → prod
```

`scripts/promote-image.sh` enforces the ordering represented in Git:

- Dev accepts a new valid digest.
- Staging accepts only the digest already running in dev.
- Production accepts a digest with a verified QA attestation; staging may have moved on,
  but the release job must prove that this exact digest passed QA.
- Promotion opens a branch and pull request instead of writing to `main`.

## Who approves each promotion

| Environment | Who merges the promotion pull request | Other gates |
|---|---|---|
| dev | nobody: `.github/workflows/promote-dev.yaml` approves it and turns on auto-merge, and GitHub merges it when the required checks pass | the pipeline verified the signature first; Kyverno checks it again at admission |
| staging | a person | Kyverno |
| prod | a person | the QA sign-off (`mnmsw-api-spec-signoff`, group `jenkins-qa-approvers`) and the release approval (`mnmsw-api-spec-release`, group `jenkins-release-approvers`) in Jenkins, then Kyverno |

The workflow approves only a pull request that is exactly what the pipeline makes: opened and pushed by the GitHub App
`mnmsw-k8s-promoter`, from a `promote/dev-…` branch, one commit, one changed `digest:` line in the dev overlay. Anything
else waits for a person, as staging and prod always do. It needs two repository settings: "Allow auto-merge", and
"Allow GitHub Actions to create and approve pull requests".

**Rejecting a promotion.** Close the pull request without merging. The environment keeps the digest it runs, and the
delivery job waiting on that pull request stops at once and fails (`wait-for-promotion.sh --pr`, exit 5). Leaving it open
and unmerged does the same after `WAIT_MINUTES` (four hours). A newer promotion to the same environment replaces an open
one (`--supersede-open`). In Jenkins, aborting the QA or release prompt records nothing, and the release job refuses a
digest without a signed QA sign-off. To undo a dev promotion that already merged, promote the previous digest again (a
pull request that puts the old `digest:` line back), or let the next build replace it.

The CI repository remains responsible for proving the application and image are valid. This
repository is responsible for proving that the desired Kubernetes state is valid and auditable.

## Deployment completion

A merged promotion is not the same as a healthy deployment. The delivery pipeline must wait for:

- The Argo CD Application to become Synced and Healthy.
- The workload rollout to complete.
- The service health endpoint to report the promoted version.
- No new critical alerts during the observation window.

`scripts/wait-for-promotion.sh` verifies the version served by the environment and can watch the
promotion pull request while it is open.

## Rollback

The normal rollback is a pull request that restores the previous known-good digest. If an active
incident requires immediate mitigation, an operator may use an emergency cluster change, but must
record the incident and reconcile Git immediately afterward. Do not leave a manual production
change as the long-term source of truth.

## Evidence to retain

Each release should be traceable across:

```text
source commit → image digest → signature/SBOM → QA attestation → promotion PR → Argo sync → health result
```

The PR body should state the environments affected, validation commands, rollback digest and
post-deployment observation result.
