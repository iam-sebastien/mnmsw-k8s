#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

failures=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1" >&2; failures=$((failures + 1)); }

for script in scripts/*.sh scripts/lib/*.sh; do
  if bash -n "$script"; then
    pass "syntax $script"
  else
    fail "syntax $script"
  fi
done

valid_digest=$(printf 'a%.0s' {1..64})
if scripts/promote-image.sh --env invalid --digest "sha256:$valid_digest" >/dev/null 2>&1; then
  fail "promote-image rejects invalid environments"
else
  pass "promote-image rejects invalid environments"
fi

if scripts/promote-image.sh --env dev --digest "sha256:$(printf '0%.0s' {1..64})" >/dev/null 2>&1; then
  fail "promote-image rejects the zero digest"
else
  pass "promote-image rejects the zero digest"
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
root="$tmp/node"
ca="$tmp/lab-ca.crt"
mkdir -p "$root/etc"
cat > "$ca" <<'EOF'
-----BEGIN CERTIFICATE-----
test-fixture
-----END CERTIFICATE-----
EOF

if NODE_ROOT="$root" scripts/node-registry-trust.sh --ca "$ca" >/dev/null 2>&1; then
  fail "node-registry-trust check detects missing files"
else
  pass "node-registry-trust check detects missing files"
fi

if NODE_ROOT="$root" scripts/node-registry-trust.sh --ca "$ca" --apply >/dev/null 2>&1 &&
   NODE_ROOT="$root" scripts/node-registry-trust.sh --ca "$ca" >/dev/null 2>&1 &&
   grep -Fqx '10.10.10.200 registry.lab.internal' "$root/etc/hosts" &&
   cmp -s "$ca" "$root/etc/containerd/certs.d/registry.lab.internal/ca.crt" &&
   grep -Fq 'ca = "/etc/containerd/certs.d/registry.lab.internal/ca.crt"' \
     "$root/etc/containerd/certs.d/registry.lab.internal/hosts.toml"; then
  pass "node-registry-trust applies and rechecks a node fixture"
else
  fail "node-registry-trust applies and rechecks a node fixture"
fi

if [ "$failures" -eq 0 ]; then
  printf 'ALL LOCAL TESTS PASSED\n'
else
  printf '%s local test(s) failed\n' "$failures" >&2
  exit 1
fi
