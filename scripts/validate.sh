#!/usr/bin/env bash
# Render every kustomization (outside archive/) and enforce a few repo policies.
# Needs only `kubectl` (it bundles kustomize). Run from anywhere:  ./scripts/validate.sh
# CI runs the same script (.github/workflows/validate.yaml).
set -uo pipefail
cd "$(dirname "$0")/.."

fail=0
note() { printf '%s\n' "$*"; }

# 1. Every kustomization must build, and what it renders must satisfy the policies.
while IFS= read -r k; do
  d=$(dirname "$k")
  if ! out=$(kubectl kustomize "$d" 2>&1); then
    note "FAIL build   $d"; sed 's/^/       /' <<<"$out"; fail=1; continue
  fi
  note "ok   build   $d"

  # No floating tags: `:latest` (or no tag at all) makes a pod restart a silent upgrade.
  if grep -Eq '^\s+image:\s+\S+:latest(\s|$)' <<<"$out"; then
    note "FAIL policy  $d renders an image tagged :latest"; fail=1
  fi
  # No Secrets in git: use SealedSecrets / an external secret store instead.
  if grep -Eq '^kind: Secret$' <<<"$out"; then
    note "FAIL policy  $d renders a Secret (commit it encrypted instead)"; fail=1
  fi
done < <(find . -name kustomization.yaml -not -path './archive/*' -not -path './.git/*' | sort)

# 2. Cheap secret-pattern scan of the whole tree (CI additionally runs gitleaks over history).
if hits=$(grep -rEn -e 'tskey-[a-z]+-[A-Za-z0-9]+' -e '-----BEGIN [A-Z ]*PRIVATE KEY-----' \
          -e 'AKIA[0-9A-Z]{16}' -e 'gh[pousr]_[A-Za-z0-9]{36}' \
          --exclude-dir=.git --exclude=validate.sh . 2>/dev/null); then
  note "FAIL secrets  credential-looking strings found:"; sed -E 's/(:[0-9]+:).*/\1 <redacted>/' <<<"$hits" | sed 's/^/       /'; fail=1
else
  note "ok   secrets  no credential patterns in tree"
fi

# 3. Every HOMEPAGE_VAR_* used by homepage's services.yaml must be defined.
used=$(grep -oh 'HOMEPAGE_VAR_[A-Z_]*' apps/homepage/base/config/*.yaml | sort -u)
defined=$(grep -oh '^HOMEPAGE_VAR_[A-Z_]*' apps/homepage/overlays/prod/homepage.env | sort -u)
if missing=$(comm -23 <(echo "$used") <(echo "$defined")) && [ -n "$missing" ]; then
  note "FAIL homepage undefined variables: $(echo $missing)"; fail=1
else
  note "ok   homepage all HOMEPAGE_VAR_* referenced are defined"
fi

[ "$fail" -eq 0 ] && note "ALL CHECKS PASSED" || note "CHECKS FAILED"
exit "$fail"
