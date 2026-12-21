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

if ruby tests/homepage_auth_test.rb; then
  pass "Homepage rendered authentication boundary"
else
  fail "Homepage rendered authentication boundary"
fi

if python3 -m unittest discover -s tests -p test_homepage_sealing.py; then
  pass "Homepage offline secret sealing"
else
  fail "Homepage offline secret sealing"
fi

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

# Promotion rules, on a copy of the three overlays so nothing in the working tree changes. Dev and staging run
# digest A, production runs B; the build to promote is C (staging has moved on from it) or A.
fx="$tmp/promote"
digest_a="sha256:$(printf 'a%.0s' {1..64})"
digest_b="sha256:$(printf 'b%.0s' {1..64})"
digest_c="sha256:$(printf 'c%.0s' {1..64})"
make_fixture() {
  rm -rf "$fx"; mkdir -p "$fx/scripts"
  cp scripts/promote-image.sh "$fx/scripts/"
  for e in dev staging prod; do
    mkdir -p "$fx/apps/mnmsw-api-spec/overlays/$e"
    printf 'images:\n  - name: registry.lab.internal/mnmsw-api-spec\n    digest: %s\n' "$([ "$e" = prod ] && echo "$digest_b" || echo "$digest_a")" \
      > "$fx/apps/mnmsw-api-spec/overlays/$e/kustomization.yaml"
  done
}
promote() { (cd "$fx" && scripts/promote-image.sh "$@" >"$tmp/promote.out" 2>&1); }
held() { awk '/digest:/ { print $2; exit }' "$fx/apps/mnmsw-api-spec/overlays/$1/kustomization.yaml"; }

make_fixture
rc=0; promote --env prod --digest "$digest_c" || rc=$?
if [ "$rc" -eq 4 ] && [ "$(held prod)" = "$digest_b" ]; then
  pass "promote-image: prod refuses a digest staging does not run"
else
  fail "promote-image: prod refuses a digest staging does not run (exit $rc)"
fi

rc=0; promote --env prod --digest "$digest_c" --qa-passed || rc=$?
if [ "$rc" -eq 0 ] && [ "$(held prod)" = "$digest_c" ] && [ "$(held staging)" = "$digest_a" ] && [ "$(held dev)" = "$digest_a" ]; then
  pass "promote-image: prod --qa-passed takes the QA-verified digest and changes nothing else"
else
  fail "promote-image: prod --qa-passed takes the QA-verified digest and changes nothing else (exit $rc)"
fi

make_fixture
rc=0; promote --env prod --digest "$digest_a" || rc=$?
if [ "$rc" -eq 0 ] && [ "$(held prod)" = "$digest_a" ]; then
  pass "promote-image: prod still takes the digest staging runs, without the flag"
else
  fail "promote-image: prod still takes the digest staging runs, without the flag (exit $rc)"
fi

make_fixture
rc=0; promote --env staging --digest "$digest_c" --qa-passed || rc=$?
if [ "$rc" -eq 2 ] && [ "$(held staging)" = "$digest_a" ]; then
  pass "promote-image: --qa-passed is refused for staging"
else
  fail "promote-image: --qa-passed is refused for staging (exit $rc)"
fi

rc=0; promote --env staging --digest "$digest_c" || rc=$?
if [ "$rc" -eq 4 ] && [ "$(held staging)" = "$digest_a" ]; then
  pass "promote-image: staging refuses a digest dev does not run"
else
  fail "promote-image: staging refuses a digest dev does not run (exit $rc)"
fi

if [ "$failures" -eq 0 ]; then
  printf 'ALL LOCAL TESTS PASSED\n'
else
  printf '%s local test(s) failed\n' "$failures" >&2
  exit 1
fi
