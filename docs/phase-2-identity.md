# Phase 2: identity (Keycloak SSO for Argo CD and Grafana)

One login, one set of groups, for the tools that control the cluster. Keycloak is the identity
provider; Argo CD (now) and Grafana (observability phase) delegate authentication to it and map
**group membership** to their own roles.

> **Status:** nothing here has touched the cluster. It builds on [Phase 1](phase-1-foundations.md)
> (private CA, `lab.internal` DNS, Traefik, Sealed Secrets) and cannot work before that is live.
> Some steps can only happen against the running cluster (sealing secrets, exporting the CA), so
> this phase lands as **two PRs**, described under [Order of operations](#order-of-operations).

## What gets installed

| Application (wave) | Namespace | What it is |
|---|---|---|
| `cnpg-operator` (2) | `cnpg-system` | CloudNativePG operator, 1 replica. Runs PostgreSQL clusters |
| `keycloak-operator` (2) | `identity` | Keycloak operator 26.8.2 + CRDs, pinned to the upstream tag |
| `storage-classes` (3) | cluster | `longhorn-db`: 2 Longhorn replicas, `Retain`, for self-replicating databases |
| `identity` (4) | `identity` | `keycloak-db` (single-instance PostgreSQL 17; it was 3), `Keycloak` (1 instance), Traefik Ingress `keycloak.lab.internal` |
| `identity-realm` (5, **manual**) | `identity` | The `homelab` realm as code: groups + OIDC clients for Argo CD (UI and CLI), Grafana and Jenkins |
| `argocd-config` (6, **manual**) | `gitops-system` | Argo CD's SSO settings and RBAC, plus an Ingress at `argocd.lab.internal` |

Also: namespaces `identity` (Pod Security `baseline`) and `cnpg-system` (`restricted`); the
`platform` AppProject now allows the CloudNativePG chart repo.

## How a login works (the part interviewers ask about)

```
 1  browser  ->  https://argocd.lab.internal            Argo CD sees no session
 2  Argo CD  ->  302 to keycloak.lab.internal/realms/homelab/...auth?client_id=argocd&...
 3  browser  ->  Keycloak: you type your password (Argo CD never sees it)
 4  Keycloak ->  302 back to argocd.lab.internal/auth/callback?code=ONE-TIME-CODE
 5  argocd-server (the POD) -> Keycloak, directly: code + client secret -> ID token + access token
 6  argocd-server verifies the token's signature against Keycloak's published keys,
               reads the `groups` claim  ["argocd-admins"]
 7  argocd-rbac-cm:  g, argocd-admins, role:admin   ->  you are admin
```

Two consequences shape the whole design:
- **Step 5 is pod-to-Keycloak.** The pod must resolve `keycloak.lab.internal` and trust its
  certificate. That is why Phase 1 built private DNS and a private CA instead of using
  `*.ts.net`, and why `oidc.config` carries the CA certificate (`rootCA`).
- **Authorisation lives in the token.** Keycloak puts the user's groups in a `groups` claim; each
  application decides what a group means. Adding someone to `argocd-admins` in Keycloak is the
  entire access change; nothing is edited in Argo CD.

## Decisions you can defend

- **CloudNativePG, not a Deployment with a Postgres image.** A database is a stateful system with a
  failure mode (the primary dies). CNPG runs primary + streaming replicas, fails over
  automatically, generates credentials, and manages the PodDisruptionBudget. Keycloak's own docs say
  not to run it on the embedded dev database.
- **Synchronous replication (`method: any, number: 1, dataDurability: required`), switched off on
  2026-12-09 when the cluster went to one instance (there is no standby left to wait for).** While it
  was on, every commit waited for one standby, so a failover loses no committed change. The cost: with *both* standbys
  down, writes block. For an identity provider, refusing writes beats losing them.
  (`preferred` flips the trade towards availability.)
- **`longhorn-db` StorageClass, 2 replicas.** The default Longhorn class keeps 3 copies of every
  volume; under the original 3-instance Postgres that was 9 copies and 9x write amplification for no extra
  safety. `Retain` means deleting a PVC or the Cluster never deletes data on its own.
- **Operator for Keycloak, realm as code.** The cluster, hostname, database and realm are Kubernetes
  objects reviewed in PRs. No click-ops state that dies with the pod.
- **Groups carried by a client-level mapper, not a `groups` client scope.** A mapper on each client
  puts the claim in every token without Argo CD or Grafana *requesting* a `groups` scope; Keycloak
  rejects unknown scopes with `invalid_scope`, a common first-time SSO failure. The trade-off is
  repeating the mapper per client (a YAML anchor shares it inside the file).
- **TLS ends at Traefik; Keycloak speaks plain HTTP inside the cluster** and trusts
  `X-Forwarded-*` headers (`proxy.headers: xforwarded`, `hostname.strict: true`). One certificate
  path, one place to renew. Re-encrypting to the pod is the next step up if you need it.
- **Config is code, identities are data.** The realm has no users and no passwords. Secrets reach
  the realm import through `placeholders` from a Sealed Secret, so even encrypted ciphertext of a
  client secret is not embedded in the realm file.
- **Argo CD configures itself without adopting its install.** `argocd-config` uses Server-Side
  Apply, which tracks ownership per field: this repo owns only `url`, `oidc.config`, `policy.csv`,
  `scopes`, `policy.default` and `server.insecure`. One trap, learned the hard way: Argo CD's
  default *client-side apply migration* adopts whatever the original `kubectl apply` left behind
  and then prunes what git does not list, which wiped `argocd-cm`'s installer defaults on the
  first sync. The Application sets `DisableClientSideApplyMigration=true` to prevent that (see
  [What went wrong](#what-went-wrong-and-what-it-taught)).
- **The local `admin` account stays (break-glass).** The existing Tailscale route to Argo CD
  (`argocd-mobility`) is untouched and depends on none of DNS, the CA, Traefik, Keycloak or Postgres.
  When SSO breaks, you can still get in and fix it. Disable `admin` only if you accept that.
- **Deny by default.** `policy.default` is empty: a user who authenticates but is in no mapped group
  can do nothing.

## Order of operations

### PR A: this branch (infrastructure)
1. Merge Phase 1, bootstrap Argo CD ([bootstrap.md](bootstrap.md)), complete the Phase 1 manual
   steps. **Check `lab.internal` works from a pod and the CA is trusted before continuing.**
2. Merge this PR. Argo CD creates the six Applications; waves 2-4 are automated:
   ```bash
   kubectl -n identity get cluster keycloak-db      # "Cluster in healthy state", 1/1 instances (3/3 before 2026-12-09)
   kubectl -n identity get keycloak keycloak        # Ready=True, HasErrors=False
   kubectl -n identity get pods -o wide             # 2 keycloak pods on different nodes; 3 postgres pods, 3 nodes
   kubectl -n identity get certificate keycloak-tls # Ready=True
   curl -sS https://keycloak.lab.internal/realms/master/.well-known/openid-configuration | head -c 200
   ```
   The `curl` must work **without `-k`** (that proves DNS, Traefik, the CA and Keycloak at once).

### PR B: secrets and the CA (needs the live controller)
3. Seal the client secrets. This needs the cluster only to fetch the sealing certificate
   (`platform/sealed-secrets/pub-cert.pem`, public, commit it) and never prints a value:
   ```bash
   ./scripts/seal-oidc-secrets.sh
   ```
   It writes three SealedSecrets (realm import, Argo CD, Grafana) from one random value per client and
   registers them in their kustomizations. It is safe to re-run: existing client secrets are kept (they
   must match the imported realm). Grafana's local admin password is in the same run (its sealed files now live in `platform/kube-prometheus-stack/extras/`).
4. Export the CA into Argo CD's OIDC config (reads only the public certificate):
   ```bash
   ./scripts/export-lab-ca.sh
   ```
5. `./scripts/validate.sh`, commit the sealed files and `oidc.config`, open the PR, merge.

### Then, on the cluster
6. **Import the realm.** Sync `identity-realm` in Argo CD (manual). Check it:
   ```bash
   kubectl -n identity get keycloakrealmimport homelab -o jsonpath='{.status.conditions}'
   ```
7. **First admin login.** The operator generated a temporary admin; read it yourself:
   ```bash
   kubectl -n identity get secret keycloak-initial-admin -o jsonpath='{.data.username}' | base64 -d; echo
   kubectl -n identity get secret keycloak-initial-admin -o jsonpath='{.data.password}' | base64 -d; echo
   ```
   The username is `temp-admin` (not `admin`). Paste the password and use the eye icon to check
   it is 32 characters with nothing at either end; a bad paste shows up in Keycloak's log as
   `invalid_user_credentials`.
   Log in at `https://keycloak.lab.internal` (realm `master`). Create your own admin user
   (Users -> Add, then Role mapping -> `admin`), sign in as that user, and **delete the temporary
   one**. Turn on MFA for yourself.
8. **Create your user in the `homelab` realm** (switch realm, Users -> Add), set a password, and
   put it in groups `argocd-admins` and `grafana-admins`. Optionally make "Configure OTP" a default
   required action (Authentication -> Required actions) so every user enrols MFA.
9. **Turn on Argo CD SSO.** First back up `argocd-cm` (kept out of git), then review and sync
   `argocd-config` (manual). The diff may change only the keys listed above and must **not**
   remove `resource.exclusions` or any `resource.customizations.*`; if it does, stop and see the
   rollback table. The old `oidc.config` and `url` are replaced, so any SSO that worked through a
   previous Keycloak stops working. Then restart the server, since `server.insecure` is read at
   startup:
   ```bash
   kubectl -n gitops-system get cm argocd-cm -o yaml > argocd-cm.backup.yaml
   kubectl -n gitops-system rollout restart deploy/argocd-server
   ```
   Open `https://argocd.lab.internal` -> **Log in via Keycloak**. Check *User Info* (top right)
   shows your groups and the Settings pages open. Also try `argocd login argocd.lab.internal --sso
   --grpc-web`.
10. **Prove the break-glass path** still works (local `admin` at the Tailscale URL). Only then
    consider setting `admin.enabled: "false"`.
11. **Retire the old hand-installed operator** once the new stack has run for a while. It watches
    only its own namespace so it never interfered. Leave the CRDs alone (deleting a CRD deletes every
    custom resource of that kind, including the new Keycloak):
    ```bash
    kubectl delete namespace my-keycloak-operator
    kubectl get clusterrole,clusterrolebinding | grep 'keycloak-operator.v26'   # delete those leftovers by name
    ```

## Rollback

| Problem | Undo |
|---|---|
| SSO login broken, locked out of SSO | Use the Tailscale URL with the local `admin`; revert the `argocd-config` PR, sync |
| Argo CD UI unreachable after `server.insecure` | `kubectl -n gitops-system patch cm argocd-cmd-params-cm --type merge -p '{"data":{"server.insecure":null}}'` and restart `argocd-server` |
| Keycloak won't start | `kubectl -n identity describe keycloak keycloak`; `kubectl -n identity logs -l app=keycloak` (JSON logs). Argo CD still works through the Tailscale path |
| Wrong client secret after import | Regenerate it in Keycloak (Clients -> argocd -> Credentials) and reseal the consumer; the realm file is **not** re-read |
| Start over | Delete the `KeycloakRealmImport` *and* the realm in the console, re-sync `identity-realm` (users are lost) |
| `argocd-cm` lost its installer defaults (`resource.exclusions`, `resource.customizations.*`) | Restore from the backup taken in step 9, or re-apply the defaults from the upstream manifest of **your** Argo CD version: take the `data:` of `argocd-cm` from `https://raw.githubusercontent.com/argoproj/argo-cd/v<version>/manifests/install.yaml` into a ConfigMap named `argocd-cm` and run `kubectl apply --server-side --field-manager=argocd-install-defaults -f <file>`. The separate field manager means `argocd-config` can never prune them |

## What went wrong (and what it taught)

Kept here on purpose: it is the part of the build worth talking about.

- **Argo CD pruned its own defaults.** The comment in `platform/argocd-config/kustomization.yaml`
  claimed Server-Side Apply leaves everything outside git alone. It does not, for objects that
  were first created with `kubectl apply`: Argo CD's client-side apply migration adopts those
  fields and then deletes the ones git omits. The signal was there: a client-side `kubectl diff`
  of the same manifests showed the `resource.exclusions` lines being removed, and it was
  dismissed because the comment said otherwise. Lesson: **trust the diff over the comment, and
  back up a live object before the first sync that adopts it.** Nothing was lost for good:
  the lost keys matched the installer's defaults, restored from the upstream manifest.
- **A hand-edited Service held `10.10.10.200`.** The old `ingress-nginx` Service had been switched
  to `LoadBalancer` by hand (its manifest says `NodePort`), so MetalLB gave it the address
  Traefik was configured to take and Traefik sat at `<pending>`. Lesson: before Phase 1, run
  `kubectl get svc -A | grep LoadBalancer`. The fix was to set it back to what its manifest
  declares.

## Proxmox login through Keycloak (added by hand, 2026-12-20)

Proxmox VE's login page has a realm picker. Besides `pam` and `pve` there is now a `keycloak` realm
(type OpenID) that sends people to the `homelab` realm's `proxmox` client. `root@pam` stays as the
way back in. Nothing here is applied by Argo CD: it is Keycloak's admin console plus `pveum` on the
host, and the client is only recorded in `platform/identity-realm/realm-homelab.yaml`.

1. In the admin console, create the `proxmox` client (confidential, standard flow only, redirect
   `https://proxmox.lab.internal` with **no trailing slash**, "Require PKCE" on; Proxmox sends the
   challenge itself) and copy its secret.
2. The host must trust the lab CA, or the login fails with a 500 and a TLS error in the journal.
   Take the root from `scripts/export-lab-ca.sh` and run
   `install -m 0644 lab-ca.crt /usr/local/share/ca-certificates/lab-internal-root-ca.crt && update-ca-certificates`.
   The host also has to resolve `keycloak.lab.internal` (it already did).
3. Add the realm, the user and a role. `--autocreate 0` means only accounts you add can sign in. Read
   the secret at a hidden prompt, so it is not in shell history or in git:
   ```bash
   read -rs KEY
   pveum realm add keycloak --type openid --issuer-url https://keycloak.lab.internal/realms/homelab \
     --client-id proxmox --client-key "$KEY" --username-claim username --autocreate 0 \
     --comment "Keycloak (homelab realm)"; unset KEY
   pveum user add <keycloak-username>@keycloak
   pveum acl modify / --users <keycloak-username>@keycloak --roles Administrator
   ```

What cost time:

- **Keycloak sessions are realm-wide.** A browser that already holds a session for another account
  (here the CI account, from signing in to Jenkins) is signed in as that account silently, without a
  login form. Proxmox then answers "OpenID login failed ... authentication failure (401)" and
  `journalctl -u pvedaemon` says `no such user ('<account>@keycloak')`. End the session in the admin
  console (Sessions) or sign out at `/realms/homelab/account` first. Never give the CI account a role.
- **The realm picker defaults to `pam`.** `root@pve: no such user` in the same journal means the
  Proxmox VE realm was picked instead.

Before this is reachable from outside: it needs a public name and a public certificate (the issuer URL
and the redirect URI both change with them), port 8006 must not be forwarded directly, anyone given
access gets a narrow role on a pool instead of `Administrator`, and the realm should require MFA.
Trusting the lab CA on the host also means whoever holds that CA's key could impersonate Keycloak to it.

## Homepage login through Keycloak (prepared, 2026-12-20)

`apps/homepage/overlays/prod/auth/` puts oauth2-proxy in front of the lab hostname,
requiring the `platform-lab-ops-readonly` group. The confidential `homepage` client,
exact callback, PKCE and group mapper are recorded in `realm-homelab.yaml` for fresh
imports. The already-existing realm still needs day-2 setup and matching credentials.

The account owner chose to keep `homepage.taila775f0.ts.net` as a **direct bypass**
controlled only by tailnet ACLs. It works independently of Keycloak. Activation,
credential alignment, verification and the local test evidence are in the
[Homepage runbook](runbooks/homepage-keycloak.md).

## Limits (say these out loud in an interview)

- **`KeycloakRealmImport` only creates.** It will not apply later edits to an existing realm.
  Production answer: `keycloak-config-cli` or the Terraform `keycloak` provider, run from CI.
  (Keycloak 26.8's `KeycloakOIDCClient` CRD is `v2alpha1`, so it is not used for production here.)
- **The stock Keycloak image builds at startup** (slow start). Production: a custom image with
  `kc.sh build` baked in and `startOptimized: true`.
- **No outbound email**, so password reset is off. No SMTP server is configured.
- **PostgreSQL is not backed up yet** (WAL archiving to object storage comes with the resilience
  phase). Metrics are scraped from Phase 3 on (a PodMonitor for the cluster, a ServiceMonitor for Keycloak).
- **NetworkPolicies are not enforced** by Flannel; the operator's own policy for Keycloak is inert
  until the CNI changes.
- **The DB connection is unencrypted inside the cluster.** Enforcing `sslmode=verify-full` uses
  CNPG's own CA; a possible hardening step.

## Next: Grafana (observability phase)

Done in [Phase 3](phase-3-observability.md): the `grafana` client in this realm is used by Grafana's
`auth.generic_oauth` against `https://keycloak.lab.internal/realms/homelab`, `groups` become roles
(`grafana-admins` -> Admin, `grafana-editors` -> Editor, `grafana-viewers` -> Viewer, strict, so an
unmapped user gets nothing), and the CA is trusted through trust-manager rather than pasted.
