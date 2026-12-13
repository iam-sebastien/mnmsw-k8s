#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

command -v kubectl >/dev/null 2>&1 || {
  echo "kubectl is required for policy tests" >&2
  exit 2
}

namespace=${POLICY_TEST_NAMESPACE:-default}
compliant=$(mktemp)
violating=$(mktemp)
trap 'rm -f "$compliant" "$violating"' EXIT
kubectl apply --dry-run=server -n "$namespace" -f platform/admission-policies/tests/compliant.yaml >"$compliant" 2>&1
if grep -q 'Validation failed for ValidatingAdmissionPolicy' "$compliant"; then
  echo "compliant policy fixture produced admission warnings" >&2
  exit 1
fi

output="$violating"
kubectl apply --dry-run=server -n "$namespace" -f platform/admission-policies/tests/violating.yaml >"$output" 2>&1
if grep -q 'Validation failed for ValidatingAdmissionPolicy' "$output"; then
  echo "violating policy fixture produced admission warnings"
else
  echo "violating policy fixture did not produce the expected admission warnings" >&2
  exit 1
fi
