# Argo CD upgrade: 3.2.2 to 3.5 (what this cluster needs, in what order, and what stops it)

Argo CD here runs v3.2.2. Upstream only patches the three most recent minors, so 3.2 no longer gets fixes,
and it is not in upstream's table of tested Kubernetes versions at all (3.4 to 3.6 are). The upgrade itself
is one `kubectl apply`. What makes it worth a written plan is what that apply overwrites and what the new
version does on its first reconcile: the seven findings below come from inspecting the live cluster and
reading the upstream notes.

> **Status: a plan written on 2026-12-05. Nothing in it has been run.** The facts about the cluster
> were read from the live cluster that day, read-only. The upstream facts come from the sources at the end;
> [Not verified](#not-verified) says which are weaker. Every step that changes the cluster is done by
> hand, behind the IO gate below, and only when the person who owns the cluster says go.

## Where Argo CD is

| Thing | State on 2026-12-05 |
|---|---|
| Components | the `argocd` image at v3.2.2 for server, repo-server, application-controller (a StatefulSet), applicationset-controller and notifications-controller; Dex v2.43.0 (unused, SSO goes straight to Keycloak); Redis 8.2.2-alpine |
| How it was installed | one `kubectl apply` of upstream's `install.yaml` into `gitops-system`; **not self-managed** (see the comment in `platform/argocd-config/kustomization.yaml` for why) |
| What Argo CD manages of itself | only `argocd-config`: keys in three ConfigMaps (SSO, RBAC, `server.insecure`), the Ingress and a sealed OIDC secret. **Manual sync** |
| Applications | 29: 28 tracked by the `root` app-of-apps (so they are in git), plus `root` itself, applied by hand. 24 use Server-Side Apply, 20 sync automatically, 5 are parked (`skip-reconcile`, Phase 3) |
| Helm-based Applications | 13: cert-manager, cnpg-operator, longhorn, metrics-server, prometheus-operator-crds, sealed-secrets, traefik, trust-manager (live) and alloy, kube-prometheus-stack, loki, seaweedfs, tempo (parked). All from plain HTTPS Helm repositories; none sets `helm.version` |
| Other objects | no ApplicationSets; three AppProjects (`default`, `platform`, `workloads`) with no signature keys and no `destinationServiceAccounts`; no repository Secrets (the repo is public, HTTPS) |
| Replicas | one of everything |
| Break-glass | the local `admin` user and the Tailscale Ingress, both unchanged by SSO |

## Findings that shape the plan

1. **The apply has to be server-side, and it overwrites hand edits.** From 3.3 the ApplicationSet CRD is too
   big for client-side apply (the `last-applied` annotation would exceed 262144 bytes), so upstream requires
   `kubectl apply --server-side --force-conflicts`. `--force-conflicts` takes ownership of fields that other
   managers set, which means any hand change to a field the manifests define (upstream names `affinity`,
   `env`, probes) is reset; fields the manifests do not define (resources, tolerations) are kept.
2. **Two ClusterRoleBindings point at a namespace that does not exist.** Upstream's `install.yaml` hardcodes
   the namespace `argocd` in its ClusterRoleBinding subjects, and a `kubectl apply -n gitops-system` does not
   rewrite them. On the cluster, the bindings for `argocd-server` and `argocd-applicationset-controller`
   name ServiceAccounts in `argocd`, which does not exist. `kubectl auth can-i ... --as=system:serviceaccount:gitops-system:<sa>`
   answers **no** for both (list pods, get secrets, list applications). Only the application controller works,
   through a separate binding, `argocd-application-controller-cluster-admin`, that names `gitops-system`.
   Rendering the new manifests with kustomize `namespace: gitops-system` fixes the subjects. That is the
   intended state, but it is a change in what the accounts may do: `argocd-server` gets `delete,get,patch`
   on all resources plus pod logs, and the applicationset-controller gets its Application and Secret access.
   The effect today is probably that pod logs and resource actions in the Argo CD UI do not work; that is
   inferred from the `can-i` result, not seen in the UI.
3. **`argocd-server` has a hand patch.** Its container has `command: [argocd-server, --insecure]` and
   `args: [--insecure]`, so the flag is there twice. The supported way is already in place:
   `argocd-cmd-params-cm` has `server.insecure: "true"`. The forced apply resets `command` and `args` to
   upstream, and the ConfigMap value takes over. If it did not, the server would start speaking TLS to
   Traefik and the Tailscale Ingress, which expect plain HTTP, so the check after the rollout is that
   `https://argocd.lab.internal` answers 200.
4. **A sync option was renamed, and nothing says the old name still works.** `argocd-config` sets
   `DisableClientSideApplyMigration=true`. The 3.2 documentation lists only that spelling. The 3.3, 3.4,
   3.5 and `stable` pages list only `ClientSideApplyMigration=false`. None of the pages says one replaced
   the other or that the old one is ignored. The reason the option exists is the 2026-12-05 incident
   (`docs/phase-2-identity.md`): the client-side-apply migration adopted fields that `kubectl apply` had set
   and then the Server-Side Apply pruned the ones git does not list, which wiped `argocd-cm`'s defaults. If
   3.5 ignores the old name, the first `argocd-config` sync after the upgrade would run the migration again.
   The repo already says to fix this (the comment in `clusters/homelab/platform/argocd-config.yaml`). The
   risk today is small: `argocd-cm` and `argocd-cmd-params-cm` have no `Update`-operation manager left,
   and on `argocd-rbac-cm` the only one, `kubectl-edit`, owns `data.` and `scopes`, which git declares. Still,
   list both names on the Application before the upgrade; an option string that a version does not know is
   a plain string in a list, which I expect it to ignore (see [Not verified](#not-verified)).
5. **3.5 renders every Helm chart with Helm 4.** The bundled Helm goes from 3.x to 4.2 in 3.5, and
   `spec.source.helm.version: v3` is ignored from then on (nothing here sets it). Helm 4's stricter OCI
   handling does not apply: every chart here comes from an HTTPS Helm repository. What can change is the
   rendered output. Eight live Helm Applications sync automatically, so a rendering difference would be
   applied on the first reconcile, to Longhorn, Traefik and cert-manager among others, on a control plane
   whose disks cannot take a burst. This is the main risk of the whole upgrade, and the policy's rule that
   Argo CD and charts never share a day (`docs/phase-5-hardening.md`, item 2) is what the pre-flight diff
   below protects.
6. **3.6 changes how diffs are computed.** From 3.6 an Application with `ServerSideApply=true` computes
   its diff with Server-Side Diff, a dry-run against the kube-apiserver, and upstream says to expect more
   apiserver load in proportion to the number of resources. Here that is 24 Applications on control planes
   with HDD-backed etcd. It can be opted out per Application with
   `argocd.argoproj.io/compare-options: ServerSideDiff=false`. This is why the plan targets 3.5, not 3.6
   (see [Decisions](#decisions-and-things-only-you-can-do) for the support-runway cost of that).
7. **The repo's own cadence rule says one minor at a time, never skipping.** (`docs/phase-5-hardening.md`,
   item 8.) A single hop from 3.2 to 3.5 departs from it. This was decided on 2026-12-05: the single hop
   stays, as a deliberate exception (see the first decision).

Items in the 3.3 to 3.6 upgrade notes that do not apply here: the Source Hydrator changes (no Application
uses it), the cluster-version format change in 3.4 (it only affects ApplicationSet cluster generators; there
are no ApplicationSets), GnuPG verification replaced by Source Integrity (no signature keys), impersonation
reaching server operations (not enabled: no `destinationServiceAccounts`, no impersonation key in `argocd-cm`),
SSH `known_hosts` handling (HTTPS only, no credentials), the React 19 UI extension change (no extensions are
configured), the deprecated `--self-heal-backoff-cooldown-seconds` flag (not set), and the OpenTelemetry
changes in 3.6 (no tracing keys in `argocd-cmd-params-cm`).

## Target and calendar

| Release | Latest patch (2026-12-05) | Tested on Kubernetes | Patches stop when |
|---|---|---|---|
| 3.4 | 3.4.16 (2026-12-01) | 1.32 to 1.35 | 3.7 ships (scheduled 2027-02-02) |
| **3.5** | **3.5.10 (2026-12-01)** | **1.33 to 1.36** | 3.8 ships (scheduled 2027-05-04) |
| 3.6 | 3.6.4 (2026-12-02) | 1.34 to 1.37 | 3.9 ships (scheduled 2027-08-03) |

**Target 3.5.10.** It is tested on the cluster's current 1.34 and on the 1.36 target, it is not on the
Server-Side Diff default of 3.6, and it has had ten patch releases. Re-check the latest 3.5 patch on the
day. The cost is a runway of about five months before 3.5 itself is out of support.

## The phases

The Kubernetes plan (`docs/k8s-upgrade.md`, open as a pull request when this was written) has this as its
Phase 2, after the patch hop to 1.34.13 and before 1.35. Nothing here needs that hop first, since 3.5 is
tested on 1.34, so it can also go first.

### Phase A: prepare (read-only, no cluster change)

1. **Render the charts with both Helms and diff.** For each live Helm Application, run `helm template` with a
   Helm 3 binary and with a Helm 4 binary, using the same chart, pinned version, namespace, values file and
   flags that `scripts/render-charts.sh` uses, and `diff -u` the two. The Mac already has Helm 4.3.2 (so
   `render-charts.sh` already validates schemas under Helm 4), but that proves the output is valid, not that it is
   the same as Helm 3's. Argo CD 3.5 bundles Helm 4.2.x, close to but not the same as 4.3.2, and 3.2.2 bundles an earlier Helm 3 than
   3.19 (3.3 moved to 3.19.2; I did not look up the exact one). Helm 3 is not installed on the Mac; fetching it
   is a download, so it needs a yes when the time comes. **The go signal is an empty
   diff for the eight live charts.** A non-empty one is handled before the upgrade (a values or chart PR),
   not on the day.
2. **Render the manifests.** A scratch kustomization with upstream's `install.yaml` pinned to `v3.5.10`,
   `namespace: gitops-system` and a `replicas` entry that sets `argocd-application-controller` to 0 (without it,
   the apply sets the StatefulSet back to upstream's 1 replica and the controller starts before anything is
   checked). Make the same for `v3.2.2` without the hold: that is the rollback copy, and diffing it against
   the live objects lists every hand edit that the forced apply will overwrite.
3. **Review the diff of the new render against the cluster:**
   `kubectl diff --server-side --force-conflicts -f render-v3.5.10-held.yaml` (or `kubectl apply ... --dry-run=server`).
   Expected: image tags, the three ClusterRoleBinding subjects, `argocd-server`'s `command` and `args`, CRD
   schemas, and `argocd-cm`'s shipped defaults if 3.5 changed them. Anything else is read until it is
   understood. Note which field manager owns what: the `argocd-cm` defaults are owned by
   `argocd-install-defaults` (the 2026-12-05 restore); the other objects were applied client-side by the
   install, so I expect `kubectl-client-side-apply` there (not checked). A forced apply under a new manager
   takes over the fields it sets, but I expect a key that 3.5 drops and 3.2.2 had to stay behind under the old
   manager; a second `kubectl diff` after the upgrade shows any.
4. **Open a small PR** that lists both `DisableClientSideApplyMigration=true` and `ClientSideApplyMigration=false`
   on `argocd-config`, and updates the comment. The `root` app syncs the Application object itself.
5. **Pick the field manager name** for the apply (for example `argocd-install`) and use that same one for
   every future upgrade, so a later upgrade can remove what upstream drops.

### Phase B: back up (private, outside the repo)

Into a mode 0700 folder next to the Kubernetes backups (the Secrets are plaintext):

- `applications`, `appprojects` (and `applicationsets`, none today) from `gitops-system`, as YAML;
- every ConfigMap and Secret in `gitops-system` (`argocd-secret` holds the server signing key and the local
  admin hash);
- the Deployments, the StatefulSet, the Services, the NetworkPolicies and the Roles of the namespace;
- `clusterrole` and `clusterrolebinding` for `argocd-application-controller`, `argocd-applicationset-controller`,
  `argocd-server` and `argocd-application-controller-cluster-admin`;
- the three Argo CD CRDs (`applications`, `applicationsets`, `appprojects`);
- the rendered v3.2.2 and v3.5.10 manifests of Phase A;
- a baseline of every Application:
  `kubectl -n gitops-system get applications -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status`.

The Applications are in git (the `root` app), so losing them is recoverable; the backup is for the pieces that
are not, such as the Secrets and the hand-applied `root`.

### Phase C: upgrade (one evening, IO-gated)

The stop line is the roadmap's: stop if a control plane's IO `avg10` stays above 30% for three samples, or
`/readyz` fails twice. Start only when `avg10` is below 15% on all three
(`cat /proc/pressure/io` on each control plane).

1. **Hold the controller.** `kubectl -n gitops-system scale statefulset argocd-application-controller --replicas=0`.
   Nothing reverts it, because Argo CD does not manage itself. Running workloads are not affected; the
   Applications simply stop being compared until it is back.
2. **Apply the reviewed render.**
   `kubectl apply --server-side --force-conflicts --field-manager=<chosen name> -f render-v3.5.10-held.yaml`.
3. **Wait for each Deployment**, one at a time:
   `for d in argocd-server argocd-repo-server argocd-redis argocd-dex-server argocd-applicationset-controller argocd-notifications-controller; do kubectl -n gitops-system rollout status deploy/$d --timeout=300s; done`.
4. **Check what Phase A predicted:**
   - every image is 3.5.10, and the controller StatefulSet is at 0 replicas;
   - `argocd-server`'s `command` is `["argocd-server"]` with no `--insecure`;
   - `https://argocd.lab.internal` answers 200 (not a TLS error), and so does the Tailscale Ingress;
   - `kubectl auth can-i list pods -A --as=system:serviceaccount:gitops-system:argocd-server` now says yes, and
     the same for the applicationset-controller;
   - the user logs in through Keycloak and through the local `admin`.
5. **Bring the controller back, last.** Only with an empty Helm diff from Phase A:
   `kubectl -n gitops-system scale statefulset argocd-application-controller --replicas=1`. Watch the first
   reconcile of all 29 Applications for ten minutes: IO, then `kubectl -n gitops-system get applications`
   against the baseline. If Redis was restarted by the rollout it starts empty, so the repo-server renders
   every Application once.
6. **Canary the config.** `argocd-config` is manual-sync: hard-refresh it, read the diff, sync it, and compare
   `argocd-cm`, `argocd-rbac-cm` and `argocd-cmd-params-cm` with the backup. Their `url`, `oidc.config`,
   `policy.csv`, `policy.default`, `scopes` and `server.insecure` must be unchanged, and so must the
   `argocd-cm` defaults (`resource.exclusions` and the `ignoreResourceUpdates` keys).

### Phase D: afterwards

Update the version references in the docs, take the new baseline, and decide whether to keep the
migration option at all: once the three ConfigMaps have no client-side manager left, the migration has nothing
to adopt, and upstream warns that disabling it risks field-manager conflicts later.

## Rollback

Upstream's upgrade notes say nothing about downgrading, so this is my reasoning, untested.

1. Scale the controller to 0 again.
2. Re-apply the saved v3.2.2 render with `--server-side --force-conflicts` and the same field manager. The
   corrected ClusterRoleBindings stay corrected, and `server.insecure` in the ConfigMap keeps the server on
   plain HTTP.
3. Restart Redis (it is only a cache).
4. Restore any single object that looks wrong from the Phase B backup with `kubectl apply -f` of that object,
   not the whole file; check the three ConfigMaps first.
5. Scale the controller up and compare with the baseline.

I have not checked whether the CRDs change incompatibly between these releases. I expect a rollback to work
because the Application objects are in git and the backup holds the rest, and if Argo CD cannot be brought
back at all, the cluster keeps running: Argo CD is not in the data path of anything.

## Decisions and things only you can do

1. **One hop or three. Decided 2026-12-05: one hop, 3.2.2 straight to 3.5.10.** This departs from this repo's own
   rule (one minor at a time, never skipping) and is not a path upstream documents (its notes are
   adjacent-minor), so it is a deliberate exception to that rule and not a change to it. Reasons: the forced
   server-side apply is the same procedure at each step; the known changes that touch this cluster (the CRD
   size, the option rename, Helm 4) do not interact; Phase A's diffs cover them whatever the route; and each
   hop costs a controller restart and a full reconcile on a control plane that cannot take many. The price is
   that a failure cannot be pinned on one minor, so Phase C keeps its stop line and the rollback below stays
   the answer. The stepwise route, if the single hop is ever reconsidered, is 3.2.2 to 3.3.19 (where the
   option rename lands), then 3.4.16, then 3.5.10 (where only Helm 4 lands), on separate evenings, each with
   the same Phase C (3.3 is already outside the three supported minors, so it is a stepping stone only).
2. **3.5 or 3.6. Decided 2026-12-05: 3.5.** 3.6.0 is a month old (3.6.4 is the latest patch) and would add a
   longer runway (patches to about 2027-08) and tested support for Kubernetes 1.37, at the price of setting
   `ServerSideDiff=false` on the Server-Side Apply Applications (or accepting the load on control planes with
   HDD-backed etcd). 3.5 means a second upgrade within about five months, before 3.8 ships on 2027-05-04 and
   3.5 loses patches. That cost is accepted, and it is why decision 3 (keeping the render in git) matters.
3. **Keep the render in git?** A small kustomization pinned to a release tag, applied by hand, would make the next
   upgrade a pull request plus a diff. It would not be synced by Argo CD, on purpose.
4. **When, and who watches.** An evening, with the IO gate; my estimate is a few hours of preparation and
   about an hour of cluster work with the waits.
5. **A Helm 3 binary** for Phase A is a download; say yes to it when the time comes.

## Related, but not part of the upgrade

- `argocd-initial-admin-secret` still exists; it is only needed for the first login.
- `temp-admin` in Keycloak should be replaced by a permanent admin with MFA (Phase 2 follow-up).
- The extra `argocd-application-controller-cluster-admin` binding becomes redundant once the corrected
  ClusterRoleBinding is in place, because the controller's ClusterRole already grants every verb on every resource.
  It is left alone here.
- The sealing key of Sealed Secrets is not backed up off the cluster.

## Not verified

- **Whether 3.5 honors `DisableClientSideApplyMigration=true`.** The documentation is silent either way,
  which is why both names go on the Application. That an unknown option is ignored and not rejected is my
  expectation from how the list is used, not something I tested.
- **The three-minor jump.** I read the 3.2 to 3.3, 3.3 to 3.4, 3.4 to 3.5 and 3.5 to 3.6 notes and listed what
  touches this cluster. Nothing was run, and upstream does not document skipping minors.
- **The expected diff of the new manifests** is a prediction; I did not fetch or render them. That kustomize
  rewrites the three ClusterRoleBinding subjects is its normal behavior, to be seen in the render.
- **What the new version does to the Helm outputs** is unknown until Phase A is run. The notes name 4.2.0 in one
  place and 4.2.1 in another.
- **Downgrade behavior**, as above: none of the upgrade pages I read mentions downgrading.
- **What the missing cluster permissions break in the UI** is inferred from `kubectl auth can-i`.
- Release dates and patch numbers are as of 2026-12-05; the future ones (3.7 to 3.9) are upstream's schedule.

## Sources

- Argo CD upgrade notes: `operator-manual/upgrading/3.2-3.3`, `3.3-3.4`, `3.4-3.5`, `3.5-3.6`, at
  <https://argo-cd.readthedocs.io/en/stable/operator-manual/upgrading/3.2-3.3/> (and the sibling pages).
- Tested Kubernetes versions: <https://argo-cd.readthedocs.io/en/stable/operator-manual/installation/>.
- Support policy and release schedule:
  <https://argo-cd.readthedocs.io/en/stable/developer-guide/release-process-and-cadence/>.
- Sync options (the two spellings): the `release-3.2` page names `DisableClientSideApplyMigration=true`; the `release-3.3`,
  `release-3.4`, `release-3.5` and `stable` pages name `ClientSideApplyMigration=false`:
  <https://argo-cd.readthedocs.io/en/stable/user-guide/sync-options/>.
- Release list: <https://github.com/argoproj/argo-cd/releases>.
- In this repo: `clusters/homelab/platform/argocd-config.yaml`, `platform/argocd-config/kustomization.yaml`,
  `docs/phase-2-identity.md`, `docs/phase-5-hardening.md` (items 2, 7 and 8), `scripts/render-charts.sh`.
