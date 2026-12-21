# Homepage Keycloak lock

Status: implementation and subsequent Homepage-only live activation authorized by
the account owner, 2026-12-20.

## Agreed behavior

- `https://homepage.lab.internal/` requires Keycloak (`homelab`) and membership in
  `platform-lab-ops-readonly`, enforced by oauth2-proxy before any Homepage page or API.
- `https://homepage.taila775f0.ts.net/` remains the direct, tailnet-ACL-controlled
  break-glass path. This hostname deliberately bypasses Keycloak.
- The confidential `homepage` client uses an exact HTTPS callback, authorization
  code + PKCE S256, verified email, and a client-level `groups` mapper.
- The proxy verifies the private CA and uses host-only Secure/HttpOnly cookies.
  A fixed callback and relative return paths avoid trusting forwarded host/proto headers.
- The initial task prepared local GitOps changes. The owner subsequently authorized
  live client/group setup and Homepage deployment for the click-to-login test.
  User assignment and tailnet-policy changes remain outside this activation.

## Files

- [NEW] `apps/homepage/overlays/prod/auth/kustomization.yaml` and
  `oauth2-proxy.yaml`: isolated proxy Deployment/Service/ServiceAccount, mandatory
  secret and CA mounts, pinned image, health checks and resource/security limits.
- [MODIFY] `apps/homepage/overlays/prod/{kustomization.yaml,ingress-lab.yaml,homepage.env}`:
  route only the Traefik hostname through the proxy; document the bypass.
- [MODIFY] `platform/namespaces/ns-platform.yaml`: opt in to trust-manager's public CA.
- [MODIFY] `platform/identity-realm/realm-homelab.yaml`: record the client, secret
  placeholder and reviewer group for fresh imports; existing realms need day-2 setup.
- [NEW] `scripts/seal-homepage-oidc.sh`: idempotent, offline sealing for the proxy
  and realm placeholder, with a 32-byte cookie key and explicit rotation.
- [NEW, generated offline] proxy and realm SealedSecrets; register them in their
  kustomizations. No plaintext secret files or live Secret writes.
- [NEW] Homepage authorization/secret-helper regression tests under `tests/`;
  [MODIFY] `tests/test.sh` to run the repository-level checks and
  `.github/workflows/validate.yaml` to run the pinned proxy against the local TLS issuer.
- [NEW] `docs/runbooks/homepage-keycloak.md`: activation, verification, revocation,
  rotation, bypass boundary and local evidence.
- [MODIFY] `docs/architecture.md`, `docs/phase-2-identity.md` and `docs/security.md`:
  link the auth design and activation procedure.
- [NEW] `task.md` and `system_architecture.md`: execution status and a pointer to
  the repository's canonical architecture documentation.

## Verification

1. Write and run regression tests first: protected route, direct bypass, required
   group/mapper, mandatory secrets, CA verification and safe sealing/rotation.
2. Exercise the pinned oauth2-proxy binary locally against a mock OIDC provider:
   anonymous requests never reach Homepage, wrong/missing groups fail, the approved
   group succeeds, and forged redirect headers cannot alter the fixed callback.
3. Run `./tests/test.sh`, `./scripts/validate.sh`, targeted Kustomize renders and
   `git diff --check`. Record observed results and remaining live checks.
