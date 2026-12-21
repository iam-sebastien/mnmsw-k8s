# Homepage: Keycloak gate and tailnet break-glass

**Status (2026-12-20): activation authorized and in progress.** The live `homepage`
client and `platform-lab-ops-readonly` group have been created. Its generated client
secret has been sealed for both consumers. The proxy/CA/ingress rollout and final
click-to-login verification are still pending.

## Access paths

| Address | Request path | Authorization |
| --- | --- | --- |
| `https://homepage.lab.internal/` | Traefik → `homepage-auth:4180` → `homepage:3000` | Keycloak `homelab`, verified email, `platform-lab-ops-readonly` group |
| `https://homepage.taila775f0.ts.net/` | Tailscale operator → `homepage:3000` | Tailnet ACLs only; intentional Keycloak bypass |

The second path is the account owner's selected break-glass policy. Anyone allowed
to reach it can view Homepage without Keycloak, including when Keycloak, private DNS,
the lab CA or Traefik is unavailable. Restrict that destination to operators in the
tailnet policy; reviewer invitations must not implicitly include it through broad
tailnet grants. This repository does not manage or verify the live ACLs.

Both addresses are private. There is no Funnel, public DNS or public ingress added.
The Homepage catalog remains the operator directory: this gate does not assign roles
in linked services or make their write/admin actions read-only. Each destination
needs its own access policy. The reviewer portal continues to link to the lab hostname.

## Design

- oauth2-proxy **v7.15.6**, pinned to the multi-architecture image digest, is a
  separate Deployment with no Kubernetes token or RBAC. Homepage keeps its existing
  read-only Kubernetes integration.
- Every Traefik path goes through the proxy, including `/api/*` and static assets.
  `/ping` and `/ready` are proxy health endpoints and return no Homepage content.
  Failure of the proxy or its required credentials produces an unavailable protected
  route, never a direct-backend fallback.
- The confidential Keycloak client is `homepage`. Its only callback is
  `https://homepage.lab.internal/oauth2/callback`. Authorization code + PKCE S256,
  nonce, issuer, audience, signature and verified-email checks are enabled.
- `groups` is a **claim**, supplied by the existing client-level mapper pattern with
  `full.path: "false"`; the requested scopes are only `openid profile email`.
  An authenticated account in no allowed group gets 403. Admin groups alone do not
  satisfy the gate.
- The callback is fixed and `reverse-proxy=false`. Forwarded host/protocol/URI
  headers are not trusted for authentication redirects. Relative return paths work;
  the redirect allowlist names only `homepage.lab.internal`. Traefik preserves the
  Host header, which the upstream Homepage allowlist already accepts.
- `__Host-homepage` cookies are host-only, Secure, HttpOnly, Path `/`, SameSite Lax.
  Their lifetime is one hour, renewed through token refresh on requests after two
  minutes, subject to Keycloak's session limits. Concurrent logins use per-request
  CSRF cookies, capped at five. No Keycloak tokens or identity headers are added to
  upstream requests. Ordinary proxy request logs are disabled to avoid logging
  callback codes; authentication events remain enabled.
- trust-manager publishes the public lab CA as `platform/lab-ca` after
  `platform` gets `trust.lab.internal/inject: "true"`. The proxy mounts this CA and
  verifies Keycloak TLS; insecure verification is not enabled.
- `platform/homepage-oidc` supplies `client-secret` and `cookie-secret` through
  mandatory read-only files. `identity/keycloak-homepage-client-secret` supplies
  the same client secret to fresh realm imports. The cookie key is 32 decoded bytes.

## Activate after approval

### 1. Configure the existing Keycloak realm

`KeycloakRealmImport` only creates a missing realm. Editing or syncing
`platform/identity-realm/realm-homelab.yaml` does **not** add a client or group to
the running `homelab` realm. Use the owner/admin console for these day-2 settings;
do not delete/reimport the realm.

Create group `platform-lab-ops-readonly` if absent and confidential OIDC client
`homepage` with these settings:

| Setting | Value |
| --- | --- |
| Client authentication | On (`client-secret`) |
| Standard flow | On |
| Implicit flow / direct access grants / service accounts | Off |
| Valid redirect URI | `https://homepage.lab.internal/oauth2/callback` (exact, no wildcard) |
| Web origin | `https://homepage.lab.internal` |
| PKCE challenge method | `S256` required |
| Default scopes | `web-origins`, `acr`, `profile`, `roles`, `basic`, `email` |
| Group membership mapper | Claim `groups`, full group path off, ID/access/userinfo claims on |

Give approved accounts a verified email and membership in `platform-lab-ops-readonly`.
An operator using the protected hostname also needs this group. Keep self-registration
disabled. Assign Argo CD, Jenkins and Grafana viewer groups separately when needed.

### 2. Match the consumer secret to the live client

The SealedSecrets were aligned with the generated secret of the live `homepage`
client during the authorized activation. They do not set credentials in an existing
realm. When recreating or rotating the client, take its generated secret from
Keycloak's Credentials tab and reseal both files with the helper.
The following commands are for **Bash**; the prompt is hidden and the secret is not
passed as a process argument or literal in shell history:

```bash
set +x
IFS= read -r -s -p 'Homepage client secret: ' HOMEPAGE_CLIENT_SECRET
printf '\n'
printf '%s' "$HOMEPAGE_CLIENT_SECRET" | ./scripts/seal-homepage-oidc.sh --rotate --client-secret-stdin
unset HOMEPAGE_CLIENT_SECRET
```

This updates only:

- `apps/homepage/overlays/prod/auth/homepage-oidc.sealed.yaml`
- `platform/identity-realm/homepage-client-secret.sealed.yaml`

The helper uses `platform/sealed-secrets/pub-cert.pem` offline with strict name and
namespace binding. It completes both encryptions before replacing either file.
A normal rerun keeps existing files; a partial pair is refused. `--rotate` without
stdin generates a new client secret too, so use that only for fresh-import work or
when coordinating the matching Keycloak client change. No plaintext is written by
the helper, and it never contacts Keycloak or Kubernetes.

### 3. Deploy the reviewed desired state

1. Review the tailnet break-glass restriction and the actual Argo sync policy first.
   `clusters/homelab/apps/homepage.yaml` declares manual sync; historical live
   configuration has differed, so a merge may deploy automatically if live auto-sync
   is enabled. Treat the merge as a deployment decision.
2. Run `./tests/test.sh` and `./scripts/validate.sh`, review both sealed files together,
   then merge only with deployment authorization.
3. Synchronize `platform-namespaces` before Homepage. Verify the CA exists:

   ```bash
   kubectl -n platform get configmap lab-ca
   ```

4. Synchronize the approved Homepage changes after the live client and secrets match.
   For a fresh installation, import the realm/client with its matching sealed secret
   first. For the existing realm, its import remains a record, not the provisioning step.
5. Verify both workloads and the Service/Ingress routing:

   ```bash
   kubectl -n platform rollout status deployment/homepage-auth
   kubectl -n platform get deployment homepage homepage-auth
   kubectl -n platform get ingress homepage homepage-lab
   ```

### 4. Verify real access

Use separate private-browser sessions for the authorized and unauthorized accounts.

- An anonymous request to the lab hostname redirects to the `homepage` client in
  Keycloak. Request `/api/services` as well: it must not reveal the catalog.
- A verified user **without** the reviewer group gets 403 after sign-in.
- A verified member of `platform-lab-ops-readonly` reaches Homepage, including its
  API-driven content, and receives a host-only Secure/HttpOnly session cookie.
- Verify the Tailscale URL still works for an operator during a Keycloak outage and
  is denied by tailnet policy for a reviewer who should use only the protected route.
- Verify service roles at each link destination; this proxy grants directory access.

## Revocation, rotation and recovery

Remove group membership and revoke the user's Keycloak sessions for revocation.
An existing proxy session can remain usable until its next token refresh/expiry;
refresh is request-driven after two minutes. Verify this with the live realm before
promising a revocation SLA. It does not revoke the separate tailnet bypass.

For rotation, regenerate the client secret in Keycloak, run the hidden-stdin sealing
command above, deploy the pair, then restart `homepage-auth` under the approved
rollout process. The cookie encryption key also changes, logging existing proxy
sessions out. Secret and CA files are mounted without `subPath`, but restart the
proxy after rotating the cookie key or trust bundle so startup-loaded state changes.

If SSO is unavailable, operators use the agreed Tailscale URL and fix the client,
secret or CA. Keep `homepage-lab` pointing at `homepage-auth` during repair. Reverting
the ingress to the old direct backend would deliberately reopen the lab hostname.

## Local verification evidence

Journeys derive from the approved [implementation plan](../../implementation_plan.md).

| Guarantee | Check | Observed result |
| --- | --- | --- |
| Traefik routes through the group gate; Tailscale stays direct; client/cookie/CA/secret contracts agree | `ruby tests/homepage_auth_test.rb` | RED: 6 failures / 7 tests before implementation (missing proxy/client and direct Traefik backend). GREEN: 8 tests, 175 assertions passed, including the encrypted-secret contract. |
| Matching client secrets, 32-byte cookie key, idempotency, rotation, invalid-input rejection and preservation on encryption failure | `python3 -m unittest discover -s tests -p test_homepage_sealing.py -v` | RED: all 6 failed for the missing helper. GREEN: all 6 passed on disposable fixtures. |
| Real proxy authenticates only the approved group; rejects anonymous APIs, wrong groups, invalid claims/CSRF/cookies and forged redirects | `OAUTH2_PROXY_BINARY=<verified v7.15.6 executable> python3 -m unittest discover -s tests -p test_homepage_oidc_runtime.py -v` | All 7 passed with a local TLS issuer, RS256-signed test tokens and an upstream request spy. |
| Existing repository checks still pass | `./tests/test.sh` | Passed, including existing promotion and node-trust tests. |
| All Kustomizations render; no plaintext Secrets/credential patterns; AppProjects and Homepage variables remain valid | `./scripts/validate.sh` | Passed across 44 Kustomizations. |
| Homepage resources satisfy Kubernetes schemas | `kubectl kustomize apps/homepage/overlays/prod \| kubeconform -strict -summary -ignore-missing-schemas` | 12 valid, 0 invalid/errors; 1 SealedSecret CRD skipped by the schema tool and checked by the rendered-contract suite. |
| No secrets are exposed in the working tree | `gitleaks dir . --config .gitleaks.toml --redact --no-banner` | No leaks found. |
| Workflow and shell syntax / diff hygiene | Workflow YAML parse, `bash -n` through `tests/test.sh`, `git diff --check` | Passed. No typed application code changed, so application type-check/build/coverage gates do not apply to this change. |

The runtime tests keep the rendered authentication/cookie policy and fixed callback;
they replace only infrastructure URLs, CA and credentials with isolated fixtures.
The macOS v7.15.6 archive was checked against its published SHA-256 before running.
CI now downloads the Linux v7.15.6 archive with an explicit SHA-256 pin and runs the
same suite. These tests do not prove live Keycloak configuration, tailnet ACLs,
real-browser cookie handling, Kubernetes rollout or live revocation. Those are the
activation checks above. Declarative manifests have no line-coverage metric; the
tests check rendered authorization contracts and actual proxy behavior. RED/GREEN
evidence is recorded here for the Homepage-only activation pull request.

### Read-only live check (2026-12-20)

The requested click-to-login experience is **not active**:

- An anonymous GET to `https://homepage.lab.internal/` returned HTTP 200 without a
  redirect. A browser opened the operator catalog directly (`Seb Homepage`).
- `platform/homepage-lab` still routes to `homepage`; no `homepage-auth` Deployment
  or Service exists in the live namespace.
- A normal authorization request for the `homepage` client reached Keycloak but
  returned HTTP 400 with `Client not found.`
- The frontend Homepage-link/client-parser tests passed (8 tests across 2 files).
  The component targets `https://homepage.lab.internal/` in a new tab.
- The live Homepage Application has automatic sync enabled, despite the manual-sync
  declaration in Git. Merging a Homepage change can therefore activate it.

These checks made no live configuration changes. A passing end-to-end result still
requires creating the live client/group, aligning the secret and deploying the
Homepage gate. A signed-in Keycloak user may be admitted through SSO without a
second password prompt; a signed-out user must see the Keycloak login screen.

### Authorized activation progress

- The account owner explicitly authorized creating the live Homepage client/group
  and deploying the Homepage-only protection, preserving the Tailscale bypass.
- Created `platform-lab-ops-readonly` without assigning any users.
- Created client `homepage` from the reviewed realm representation; read back and
  verified code-only flow, exact redirect/origin, PKCE S256 and the groups mapper.
- Retrieved its generated secret only in memory and resealed both consumers.
- A real browser authorization request now shows Keycloak's **Sign in to your
  account** form, replacing the earlier `Client not found` error.
