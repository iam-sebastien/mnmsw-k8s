# Shared by the scripts/seal-*.sh helpers. Source it; do not run it.
#
# Provides: ensure_cert, seal, add_resource. Secret values are passed to `seal` by the NAME of an
# exported environment variable, never as an argument, so they never appear in `ps` output, shell
# history or logs, and are never written to disk unencrypted.

CERT=platform/sealed-secrets/pub-cert.pem
CONTROLLER=(--controller-name sealed-secrets-controller --controller-namespace security-system)

require_tools() { local t; for t in "$@"; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }; done; }

# The controller's PUBLIC certificate. Not a secret: commit it, and anyone can seal offline.
ensure_cert() {
  if [ ! -s "$CERT" ]; then
    echo "fetching the controller's public certificate -> $CERT"
    kubeseal --fetch-cert "${CONTROLLER[@]}" > "$CERT"
  fi
  grep -q 'BEGIN CERTIFICATE' "$CERT" || { echo "$CERT is not a certificate" >&2; exit 1; }
}

# random_token: 48 URL-safe characters (36 random bytes).
random_token() { openssl rand -base64 36 | tr '+/' '-_' | tr -d '=\n'; }

# seal NAME NAMESPACE OUTFILE LABELS KEY=ENVVAR ...   (LABELS: "k=v,k2=v2" or "" for none)
# The value of each ENVVAR becomes the secret value under KEY. Written atomically, so a failed run
# never leaves a truncated SealedSecret behind. Scope is `strict`: the result only decrypts as
# exactly this name in exactly this namespace.
seal() {
  local name=$1 ns=$2 out=$3 labels=$4; shift 4
  mkdir -p "$(dirname "$out")"
  python3 - "$name" "$ns" "$labels" "$@" <<'PY' | kubeseal --cert "$CERT" --scope strict --format yaml > "$out.tmp"
import base64, json, os, sys
name, ns, labels = sys.argv[1], sys.argv[2], sys.argv[3]
labels = dict(l.split("=", 1) for l in labels.split(",") if l)
data = {}
for kv in sys.argv[4:]:
    key, env = kv.split("=", 1)
    data[key] = base64.b64encode(os.environ[env].encode()).decode()
print(json.dumps({"apiVersion": "v1", "kind": "Secret",
                  "metadata": {"name": name, "namespace": ns, "labels": labels},
                  "type": os.environ.get("SEAL_SECRET_TYPE", "Opaque"), "data": data}))
PY
  [ -s "$out.tmp" ] || { rm -f "$out.tmp"; echo "sealing $ns/$name failed" >&2; exit 1; }
  mv "$out.tmp" "$out"
  echo "sealed  $ns/$name -> $out"
}

# add_resource DIR FILE: list FILE in DIR/kustomization.yaml, if both exist (idempotent; matches the
# whole entry because the files' comments also mention these names).
add_resource() {
  [ -f "$1/kustomization.yaml" ] && [ -e "$1/$2" ] || return 0
  grep -qx "  - $2" "$1/kustomization.yaml" || printf '  - %s\n' "$2" >> "$1/kustomization.yaml"
}
