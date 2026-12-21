# Homepage Keycloak execution

Plan: [implementation_plan.md](implementation_plan.md)

- [x] Confirm protected hostname, reviewer group and direct Tailscale break-glass policy.
- [x] Inspect Homepage, identity, CA trust and secret-sealing conventions.
- [x] Add regression tests and record the intended RED result (6/7 manifest checks failed; all 6 helper tests failed).
- [x] Implement proxy, ingress routing, CA trust and realm client/group.
- [x] Add and verify offline sealing; generate only encrypted secret artifacts.
- [x] Exercise the pinned proxy locally with a mock OIDC provider (7 runtime tests passed).
- [x] Complete repository tests, validation and diff review (21 new checks, 44 renders, schema checks and Gitleaks passed).
- [x] Document activation and the observed evidence.

## Delivery assessment

Local implementation passed review checks; the owner has now authorized live activation.

| Axis | Score | Evidence / improvement |
| --- | --- | --- |
| Accuracy | 4/5 | Pinned proxy exercised against TLS/RS256 fixtures; real-browser and live-Keycloak behavior remains an activation check. |
| Completeness | 4/5 | All agreed local deliverables implemented; shell behavior is covered by scenario tests without a line-coverage percentage. |
| Clarity | 4/5 | Runbook distinguishes the protected address and bypass; a short activation summary helps navigate the longer procedure. |
| Actionability | 4/5 | Exact client settings, sealing commands and deployment sequence supplied; live credentials still require owner alignment. |
| Conciseness | 4/5 | Summary links to one operational runbook; plan/status/architecture pointers add some documentation overhead. |

Overall: **4.0/5**. Highest-value follow-ups: execute the documented browser/ACL
activation checks after authorization, then record the observed revocation timing.
Self-check: the assessment should match the delivered scope because it explicitly
distinguishes tested local configuration from a live lock. No deployment is claimed.

## Authorized activation

- [x] Create/verify the live Homepage client and reviewer group; assign no users.
- [x] Align the encrypted credentials with the live client.
- [x] Verify the client opens the real Keycloak sign-in form.
- [ ] Merge the Homepage-only pull request after CI passes.
- [ ] Verify CA injection, proxy rollout and protected ingress.
- [ ] Click the website's Homepage link and verify Keycloak login; verify the direct tailnet fallback.
