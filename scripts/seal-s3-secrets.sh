#!/usr/bin/env bash
# Generate one S3 access key per consumer of the in-cluster backup store and seal them.
#
# SeaweedFS reads its identities from ONE Secret (`seaweedfs-s3-config`, JSON); each consumer needs its own
# copy of ITS key as a Secret in ITS namespace. They must agree, so this script creates every key once, in
# memory, and seals all of them together. Nothing is printed or written unencrypted.
#
#   storage-system/seaweedfs-s3-config      -> platform/seaweedfs/extras/seaweedfs-s3-config.sealed.yaml
#   longhorn-system/longhorn-backup-credentials -> platform/seaweedfs/extras/longhorn-backup-credentials.sealed.yaml
#   backup-system/velero-credentials        -> platform/velero/extras/velero-credentials.sealed.yaml
#
# The first two are deployed by the `seaweedfs` Application, so the store owns its credentials and Longhorn finds
# its Secret already there; Velero's is deployed by the `velero` Application, next to the thing that reads it.
# Each identity can read and write ONLY its own bucket. S3 keys are safe to rotate by re-running: pass
# --rotate, commit, merge, then sync `seaweedfs` (and `velero`); consumers pick up the new Secret on restart.
# The identities live in ONE file, so adding a consumer means re-sealing it with EVERY identity in it, and the
# only way to do that without reading a live Secret is to issue new keys for all of them: adding Velero to an
# existing install therefore needs --rotate, and rotates Longhorn's key with it.
# Consumers added later (Postgres WAL archive) extend the lists below.
#
# Velero wants one key, `cloud`: an AWS credentials file ([default] with the key pair), which is what the AWS
# plugin's client reads from /credentials/cloud.
#
# Longhorn wants three keys in its credential Secret: AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY and
# AWS_ENDPOINTS (the endpoint is not secret, but Longhorn reads it from the same Secret).
#
# Needs: kubeseal, openssl, python3, and a way to get the sealing certificate (see lib/seal.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/seal.sh
require_tools kubeseal openssl python3

OUT_CONFIG=platform/seaweedfs/extras/seaweedfs-s3-config.sealed.yaml
OUT_LONGHORN=platform/seaweedfs/extras/longhorn-backup-credentials.sealed.yaml
OUT_VELERO=platform/velero/extras/velero-credentials.sealed.yaml

ROTATE=0; [ "${1:-}" = "--rotate" ] && ROTATE=1
if [ "$ROTATE" -eq 0 ] && { [ -e "$OUT_CONFIG" ] || [ -e "$OUT_LONGHORN" ] || [ -e "$OUT_VELERO" ]; }; then
  echo "S3 secrets already exist. Re-run with --rotate to issue NEW keys for every consumer." >&2
  exit 1
fi

ensure_cert

export LONGHORN_AK LONGHORN_SK LONGHORN_ENDPOINT VELERO_AK VELERO_SK VELERO_CLOUD S3_CONFIG_JSON
access_key() { random_token | tr -d '_-' | tr 'a-z' 'A-Z' | cut -c1-20; }
LONGHORN_AK=$(access_key); LONGHORN_SK=$(random_token)
LONGHORN_ENDPOINT=http://seaweedfs-s3.storage-system.svc:8333
VELERO_AK=$(access_key); VELERO_SK=$(random_token)
VELERO_CLOUD=$(printf '[default]\naws_access_key_id=%s\naws_secret_access_key=%s\n' "$VELERO_AK" "$VELERO_SK")

# The SeaweedFS identities file: least privilege, one bucket per identity.
S3_CONFIG_JSON=$(python3 - <<'PY'
import json, os
def ident(name, bucket, ak, sk):
    return {"name": name,
            "credentials": [{"accessKey": os.environ[ak], "secretKey": os.environ[sk]}],
            "actions": [f"{a}:{bucket}" for a in ("Read", "Write", "List", "Tagging")]}
print(json.dumps({"identities": [ident("longhorn", "longhorn-backups", "LONGHORN_AK", "LONGHORN_SK"),
                                  ident("velero", "velero", "VELERO_AK", "VELERO_SK")]}))
PY
)

seal seaweedfs-s3-config storage-system "$OUT_CONFIG" "" seaweedfs_s3_config=S3_CONFIG_JSON
seal longhorn-backup-credentials longhorn-system "$OUT_LONGHORN" "" \
  AWS_ACCESS_KEY_ID=LONGHORN_AK AWS_SECRET_ACCESS_KEY=LONGHORN_SK AWS_ENDPOINTS=LONGHORN_ENDPOINT
seal velero-credentials backup-system "$OUT_VELERO" "" cloud=VELERO_CLOUD
unset LONGHORN_AK LONGHORN_SK LONGHORN_ENDPOINT VELERO_AK VELERO_SK VELERO_CLOUD S3_CONFIG_JSON

add_resource platform/seaweedfs/extras seaweedfs-s3-config.sealed.yaml
add_resource platform/seaweedfs/extras longhorn-backup-credentials.sealed.yaml
add_resource platform/velero/extras velero-credentials.sealed.yaml

echo
echo "done. Review with: git status && git diff, run ./scripts/validate.sh, then commit the sealed files."
