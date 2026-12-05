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
| `cnpg-operator` (2) | `cnpg-system` | CloudNativePG operator, 2 replicas. Runs PostgreSQL clusters |
| `keycloak-operator` (2) | `identity` | Keycloak operator 26.8.2 + CRDs, pinned to the upstream tag |
| `storage-classes` (3) | cluster | `longhorn-db`: 2 Longhorn replicas, `Retain`, for self-replicating databases |
| `identity` (4) | `identity` | `keycloak-db` (3-instance PostgreSQL 17), `Keycloak` (2 replicas), Traefik Ingress `keycloak.lab.internal` |
| `identity-realm` (5, **manual**) | `identity` | The `homelab` realm as code: groups + OIDC clients for Argo CD (UI and CLI) and Grafana |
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
- **Synchronous replication (`method: any, number: 1, dataDurability: required`).** Every commit
  waits for one standby, so a failover loses no committed change. The cost: with *both* standbys
  down, writes block. For an identity provider, refusing writes beats losing them.
  (`preferred` flips the trade towards availability.)
- **`longhorn-db` StorageClass, 2 replicas.** The default Longhorn class keeps 3 copies of every
  volume; under a 3-instance Postgres that is 9 copies and 9x write amplification for no extra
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
  `scopes`, `policy.default` and `server.insecure`; the rest of those ConfigMaps stays as the
  installer left it.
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
   kubectl -n identity get cluster keycloak-db      # "Cluster in healthy state", 3/3 instances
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
   must match the imported realm). Phase 3 adds Grafana's local admin password to the same run.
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
   Log in at `https://keycloak.lab.internal` (realm `master`). Create your own admin user
   (Users -> Add, then Role mapping -> `admin`), sign in as that user, and **delete the temporary
   one**. Turn on MFA for yourself.
8. **Create your user in the `homelab` realm** (switch realm, Users -> Add), set a password, and
   put it in groups `argocd-admins` and `grafana-admins`. Optionally make "Configure OTP" a default
   required action (Authentication -> Required actions) so every user enrols MFA.
9. **Turn on Argo CD SSO.** Review and sync `argocd-config` (manual; the diff should show only the
   keys listed above), then restart the server, since `server.insecure` is read at startup:
   ```bash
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
