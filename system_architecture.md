# Architecture entry point

The canonical repository architecture is [docs/architecture.md](docs/architecture.md).
Operational details belong in `docs/runbooks/`.

## Homepage authorization (prepared 2026-12-20)

- The lab hostname routes through a separate oauth2-proxy Deployment to the existing
  Homepage Service. Authorization requires the `platform-lab-ops-readonly` group.
- The Tailscale hostname is an explicitly approved direct break-glass route governed
  by tailnet ACLs. It bypasses Keycloak by design.
- Credentials are sealed separately for the proxy and fresh realm import. A live
  realm is configured through day-2 setup; the import does not reconcile it.
- See [the runbook](docs/runbooks/homepage-keycloak.md) for the fixed callback,
  private-CA trust, secret rotation, activation sequence and verification evidence.
