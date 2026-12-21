# Security notes

## 1. Act on this first: a Tailscale auth key was committed

`resources/tailscale-subnet-router/base/tailscale-subnet-router-auth.yaml` held a live-looking
`tskey-auth-...` value in plaintext. It was added in a local commit (`d65c5c1 Base config`).
The file has been removed from the working tree in this restructure, but **removing it does not
remove it from git history**.

**Verified 2026-12-05: it was never pushed.** The GitHub remote (`origin`, which is **public**)
holds only the one-line `Initial commit`; `d65c5c1` exists only on this machine. So the key was
not exposed through GitHub, but **pushing `main` as it stands would publish it** (dead, but still
a secret in a public history). See step 1 below.

**Status (checked in the Tailscale console on 2026-12-05):** this key's ID no longer appears on
Settings -> Keys, so it has expired or been revoked and there is nothing left to revoke. The
Machines list (24 devices) contained nothing unrecognised. What remains is history hygiene:

1. **Before the first push, rewrite the local-only history.** Because nothing containing the key
   has left this machine, this is cheap and needs **no force-push**: squash the local commits
   into one new commit on top of `origin/main` (`git reset --soft origin/main`, then commit), so
   the key blob is unreachable and never uploaded. If the key *had* been pushed, you would need
   `git filter-repo --invert-paths --path <file>` plus a force-push, and any earlier clone or
   fork would still hold it.
2. **A public repo is a decision, not a default.** Everything committed is world-readable:
   hostnames, LAN addressing, the tailnet name, and `archive/homepage-recovery/` (raw dumps from
   the live cluster). Either scrub those before pushing, or make the repo private (Argo CD then
   needs a read-only deploy key). Encrypted `SealedSecret`s are safe to publish *by design*, as
   long as the controller key stays private.

### A different, live key: the subnet router (resolved 2026-12-05)

**Finding.** A hand-applied `tailscale-subnet-router` Deployment ran in `kube-system`. It
advertised `10.10.10.100/32` (the cluster's control-plane endpoint) and authenticated with a
**reusable, ephemeral, pre-approved** auth key set as a **plain-text `TS_AUTHKEY` env var in the
Deployment spec** (not a Secret). Anyone who could `get deployments` could read it, including
`group:readonly`, which has cluster-wide `view` (see [rbac.md](rbac.md)). Old ReplicaSets kept
copies of it too.

**Fix.** Replaced by an operator-managed `Connector`
([`platform/tailscale-subnet-router/`](../platform/tailscale-subnet-router)), which needs **no auth
key**: the operator mints a short-lived key per pod from its own OAuth client, so there is nothing
to store, rotate or leak. (A Secret-based Deployment was prepared first and dropped: it would only
have moved a reusable credential from an env var into a Secret you must rotate every 90 days.)

**Cutover, in the order that keeps you connected:** Connector applied beside the old router ->
route approved -> old router scaled to 0 and the route proven with the Connector as the only
router (`kubectl` itself travels this route) -> old Deployment, ServiceAccount, Role, RoleBinding
and its node-state Secret deleted -> **then** the old auth key revoked (revoking first would have
stopped a restarted old pod from re-authenticating). The old key is revoked and the old
ReplicaSets that held it are deleted.

**Left for you:** adding `autoApprovers` for `tag:k8s` to the tailnet policy so a recreated
Connector needs no approval click (the repo does not manage the policy file), and enabling
`automated` sync on the Argo CD Application once its first diff is empty. An older copy that sat
under `archive/` (removed on 2026-12-12, still in git history) was never what is deployed.

### Other credential-looking material

- The old tutorial material that sat under `archive/` (removed on 2026-12-12, still in git history)
  contained demo credentials (`admin`/`admin`, `SomeSecurePassword`, `password1`, a docker-compose
  `POSTGRES_PASSWORD`). They are tutorial values, not live secrets, but never reuse them, and
  note that base64 in a Kubernetes Secret is encoding, not encryption.

## 2. Secrets policy for this repo

**No Secret with real values is ever committed in plaintext.** `scripts/validate.sh` fails if a
kustomization renders `kind: Secret`, or if known credential patterns appear anywhere in the
tree; CI additionally runs gitleaks over history.

Pick one mechanism and use it everywhere:

| Option | How it works | Fits when |
|---|---|---|
| **Sealed Secrets** (recommended to start) | `kubeseal` encrypts a Secret against the cluster's public key; the encrypted `SealedSecret` is safe in git; a controller decrypts it in-cluster | Single cluster, you want the least moving parts |
| SOPS + age | Encrypt values in the YAML with an age key; Argo CD decrypts with a plugin (ksops / helm-secrets) | You want to read/diff encrypted files and don't mind plugin setup |
| External Secrets Operator | Secrets live in Vault / 1Password / Bitwarden / a cloud store; the operator syncs them into the cluster | You already run, or want to learn, a secret store. **Vault is declared (section 5); the operator is not**, so nothing reads from it yet |

Whatever you choose, **back up the decryption key** (Sealed Secrets controller key, or the age
key) somewhere that is not this cluster. Losing it means every committed secret is unrecoverable.

Template for new secrets: `apps/homepage/overlays/prod/homepage-secret.example.yaml`.

### Homepage authentication secrets and bypass

`scripts/seal-homepage-oidc.sh` seals one confidential client secret for Homepage's
auth proxy and the fresh-realm placeholder, plus a 32-byte cookie key. It operates
offline using the public certificate, keeps existing files unless rotation is
explicit, and supports hidden-stdin input for a live Keycloak client's generated
secret. Both files must be reviewed and deployed together.

The prepared gate covers `homepage.lab.internal`. The direct Tailscale hostname is
the owner's approved break-glass exception: access there depends solely on tailnet
ACLs, and must be restricted separately from reviewer access. See the
[Homepage Keycloak runbook](runbooks/homepage-keycloak.md) for activation and evidence.

## 3. Repository hygiene

- Protect `main`: require a PR and the `validate` check, and block force-pushes. Argo CD deploys
  whatever lands on `main`, so merge rights are deploy rights.
- Don't enable auto-merge for anything that touches `platform/` or `clusters/`.
- Add a local pre-commit hook for gitleaks so a key never gets as far as a commit
  (`brew install gitleaks pre-commit`).
- `.gitignore` blocks `*.secret.yaml`, `.env`, kubeconfigs and key files.

## 4. Cluster-side findings (from read-only inspection, 2026-12-05)

These aren't repo problems, but they affect how safe the cluster is:

- **NetworkPolicies are probably not enforced.** The CNI is vanilla Flannel (`kube-flannel`
  namespace), which doesn't implement NetworkPolicy. The policies that exist in `gitops-system`
  are inert until you add an enforcing CNI or policy engine. Don't rely on
  them as a control.
- **No resource quotas or limit ranges** anywhere, so one runaway pod can starve a node.
- **Unpinned images** in use: `tailscale/k8s-proxy:latest`. (`bitnami/redis:latest` and the unmaintained
  `bitnamilegacy/rabbitmq` left with `studyapps` on 2026-12-09.)
- **Default StorageClass reclaim policy is `Delete`**: deleting a PVC deletes the data.
- **Node versions are skewed** (v1.34.2 to v1.34.13 across the 7 nodes), so an upgrade rollout
  looks half-finished.

## 5. Vault

**Status: synced on 2026-12-12 (`platform/vault`, Application `vault`, manual): one pod, `Initialized false`, `Sealed true`, version 2.2.2.
Nobody has run `init` (that is yours, below), and nothing consumes it.** Asked for by name. Until it is initialised and unsealed the app
shows `Progressing`, the tailnet UI answers **502** (the Ingress goes to `vault-active`, and a sealed Vault has no active pod), and
`VaultNotUnsealed` fires after 10 minutes; do the first start with `kubectl exec`, below, not the UI.
It does not replace Sealed Secrets: Sealed Secrets is how a secret gets *into git*; Vault is where a secret lives once
something wants it fetched, rotated or audited. **Nothing consumes it yet**; the first consumer (External Secrets Operator or
the Vault Secrets Operator) is a separate decision, and each brings a controller and CRDs of its own.

**Shape:** one server pod, integrated Raft storage on a 2 Gi `longhorn-single` volume (opted in to the nightly Longhorn
backup), **no injector and no CSI provider** (webhooks in front of every pod that wants a secret), UI over the **tailnet
only** (`https://vault.<tailnet>.ts.net/ui/`, tile in the `Application & Identity Plane` group; the tile polls Vault's health endpoint and is
red with the HTTP code until Vault answers 200: 501 = never initialised, 503 = sealed). The listener has no TLS: the hop from the Tailscale
proxy pod to Vault is plain HTTP in the pod network, which a mesh (phase-5 section 10a) would close. Not done.

**What this means in practice, said plainly.**
- **Vault is sealed after every restart**, including every host restart (which cold-boots everything here). Sealed, it serves
  nothing. There is **no auto-unseal**: that needs a cloud KMS or a second Vault. A human unseals it. The alert
  `VaultNotUnsealed` fires after 10 minutes. The day something depends on Vault, a host restart is an outage until someone
  unseals it. That is the cost of not having a KMS.
- **The unseal keys and the root token cannot live in this cluster, and not in git.** They exist once, at `init`. If they are
  lost, so is everything in Vault. If they are stolen, so is everything in Vault.
- A restore of the Longhorn backup is **crash-consistent and has never been rehearsed**. Vault's own `raft snapshot` is the
  proper backup; it needs a token with a policy, so it comes with the first consumer.
- Vault's licence is source-available (BUSL), not OSI open source. OpenBao is the MPL fork, API-compatible, with a chart of
  its own; the swap is a values change.

**First start, once, by you (I do not run `init`: its output is the keys to everything):**

```bash
kubectl -n vault exec vault-0 -- vault operator init -key-shares=5 -key-threshold=3
```

Write the five unseal keys and the initial root token somewhere that is not this cluster, not git, not a chat (a password
manager; ideally the five keys held in different places). Then unseal with any three of the keys, one command each, you are
prompted for the key and it is not echoed:

```bash
kubectl -n vault exec -it vault-0 -- vault operator unseal
```

After that: sign in with the root token, create a named admin policy and a named login for yourself, and **revoke the root
token** (`vault token revoke`); generate a new one only for a break-glass need. Turn on an audit device (`vault audit enable file
file_path=stdout` writes the audit log to the pod's log stream, which Alloy ships to Loki). Every one of these is a manual step
that the repo cannot do for you, and that is the point of a secrets store.


## 6. The only public endpoint: the GitHub webhook (added 2026-12-20)

GitHub has to reach Jenkins to tell it about a push, so one path of Jenkins is on the internet:
`https://jenkins-webhook.<tailnet>.ts.net/github-webhook/`, published by Tailscale Funnel
([`platform/jenkins/extras/github-webhook-funnel.yaml`](../platform/jenkins/extras/github-webhook-funnel.yaml)). Three layers
keep it to that:

- **One path.** The Funnel proxy forwards `/github-webhook/` and answers 404 for anything else, so the login page, the script
  console and the API stay on the LAN and the tailnet.
- **A signature.** The GitHub plugin refuses every delivery that is not signed (HMAC SHA-256) with the shared secret in
  `ci/github-webhook`. `scripts/seal-github-webhook.sh` makes that secret, seals it and gives it to GitHub in one run, so it is
  never printed or stored unencrypted. A delivery can only ask Jenkins to check `main` for new commits; it carries no code.
- **No SYSTEM builds.** A build started by a push has no person behind it. Before this change such a build would have run as
  SYSTEM (full control of Jenkins). It now runs as the `mnmsw-ci` account, which may read, start builds and use an agent,
  nothing else (`platform/jenkins/values.yaml`, `authorize-project` and the `jenkins-ci` group).

**Left for you, in this order:**

1. **Tailnet policy** (Tailscale admin console, Access controls). Add, beside what is there:

   ```jsonc
   "tagOwners": {
     "tag:k8s-funnel": ["tag:k8s-operator"],   // the operator may tag the webhook proxy
   },
   "nodeAttrs": [
     { "target": ["tag:k8s-funnel"], "attr": ["funnel"] },   // only that tag may use Funnel
   ],
   ```

   Funnel goes to its own tag and not to `tag:k8s`: every proxy the operator makes has `tag:k8s` (the API server proxy, the
   subnet router, each UI), and with Funnel on that tag a single annotation would put any of them on the internet.
2. **Keycloak** (realm `homelab`): create the group `jenkins-ci`, a user `mnmsw-ci` in it with a long random password, then
   sign in to Jenkins once as `mnmsw-ci` and sign out. Jenkins learns an account's groups at sign-in and keeps them, which is
   how a build can run as that account later. Until then a push build runs as `anonymous` and waits in the queue: it fails
   closed. The password is not needed again; keep it in Vault or reset it when you need to sign in.
3. After this is synced and the Funnel address answers: `scripts/seal-github-webhook.sh --activate`.
