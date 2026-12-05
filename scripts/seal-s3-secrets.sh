#!/usr/bin/env bash
# Generate one S3 access key per consumer of the in-cluster object store and seal them.
#
# SeaweedFS reads its identities from ONE Secret (`seaweedfs-s3-config`, JSON); each consumer needs
# its own copy of ITS key as a Secret in ITS namespace. They must agree, so this script creates
# every key once, in memory, and seals all of them together. Nothing is printed or written
# unencrypted.
#
#   storage-system/seaweedfs-s3-config -> platform/seaweedfs/extras/seaweedfs-s3-config.sealed.yaml
#   logging/loki-s3                    -> platform/seaweedfs/extras/loki-s3.sealed.yaml
#   tracing/tempo-s3                   -> platform/seaweedfs/extras/tempo-s3.sealed.yaml
#
# All three are deployed by the `seaweedfs` Application (wave 4), i.e. before Loki and Tempo
# (wave 5): the object store owns its credentials, and consumers find their Secret already there.
#
# Each identity can read and write ONLY its own bucket. Unlike the OIDC client secrets, S3 keys are
# safe to rotate by re-running: pass --rotate, commit, merge; the consumers pick up the new Secret
# on their next restart. (Consumers added in later phases extend the list below.)
#
# Needs: kubeseal, openssl, python3, and a way to get the sealing certificate (see lib/seal.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/seal.sh
require_tools kubeseal openssl python3

OUT_CONFIG=platform/seaweedfs/extras/seaweedfs-s3-config.sealed.yaml
OUT_LOKI=platform/seaweedfs/extras/loki-s3.sealed.yaml
OUT_TEMPO=platform/seaweedfs/extras/tempo-s3.sealed.yaml

ROTATE=0; [ "${1:-}" = "--rotate" ] && ROTATE=1
if [ "$ROTATE" -eq 0 ] && { [ -e "$OUT_CONFIG" ] || [ -e "$OUT_LOKI" ] || [ -e "$OUT_TEMPO" ]; }; then
  echo "S3 secrets already exist. Re-run with --rotate to issue NEW keys for every consumer." >&2
  exit 1
fi

ensure_cert

export LOKI_AK LOKI_SK TEMPO_AK TEMPO_SK S3_CONFIG_JSON
access_key() { random_token | tr -d '_-' | tr 'a-z' 'A-Z' | cut -c1-20; }
LOKI_AK=$(access_key);  LOKI_SK=$(random_token)
TEMPO_AK=$(access_key); TEMPO_SK=$(random_token)

# The SeaweedFS identities file: least privilege, one bucket per identity.
S3_CONFIG_JSON=$(python3 - <<'PY'
import json, os
def ident(name, bucket, ak, sk):
    return {"name": name,
            "credentials": [{"accessKey": os.environ[ak], "secretKey": os.environ[sk]}],
            "actions": [f"{a}:{bucket}" for a in ("Read", "Write", "List", "Tagging")]}
print(json.dumps({"identities": [ident("loki", "loki", "LOKI_AK", "LOKI_SK"),
                                 ident("tempo", "tempo", "TEMPO_AK", "TEMPO_SK")]}))
PY
)

seal seaweedfs-s3-config storage-system "$OUT_CONFIG" "" seaweedfs_s3_config=S3_CONFIG_JSON
seal loki-s3  logging "$OUT_LOKI"  "" AWS_ACCESS_KEY_ID=LOKI_AK  AWS_SECRET_ACCESS_KEY=LOKI_SK
seal tempo-s3 tracing "$OUT_TEMPO" "" AWS_ACCESS_KEY_ID=TEMPO_AK AWS_SECRET_ACCESS_KEY=TEMPO_SK
unset LOKI_AK LOKI_SK TEMPO_AK TEMPO_SK S3_CONFIG_JSON

add_resource platform/seaweedfs/extras seaweedfs-s3-config.sealed.yaml
add_resource platform/seaweedfs/extras loki-s3.sealed.yaml
add_resource platform/seaweedfs/extras tempo-s3.sealed.yaml

echo
echo "done. Review with: git status && git diff, run ./scripts/validate.sh, then commit the sealed files."
