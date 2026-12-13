## What changes in the cluster

<!-- Which objects, in which namespaces. Write "nothing" for a docs-only change. -->

## How it reaches the cluster

<!-- Keep the line that applies. -->
- [ ] Nothing to sync (docs, scripts, CI)
- [ ] Auto-sync: `root` applies it when this merges
- [ ] Manual sync after the merge: Application `...`, objects `...` (only on a go-ahead)

## Checked

- [ ] `./scripts/validate.sh` passes
- [ ] `./tests/test.sh` passes
- [ ] No secret values: sealed, or referenced only
- [ ] Images pinned by digest or exact version, never `:latest`
- [ ] Anything with a web UI has a Homepage tile
- [ ] Rollback: revert this PR (say here if that is not enough)
- [ ] Release evidence and post-sync observation are recorded when this changes a workload

## Risk

<!-- What could break, and what to watch afterwards (`/readyz`, the Application's health). -->
