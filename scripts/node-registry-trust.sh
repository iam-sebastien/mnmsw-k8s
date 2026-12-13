#!/usr/bin/env bash
# Prepare ONE node so its kubelet can pull images from the Nexus registry, registry.lab.internal.
#
# Why this is needed: the kubelet pulls through the node's own container runtime (containerd), which uses the NODE's
# name resolution and trust store, not the cluster's. Pods resolve lab.internal through lab-dns and trust the private CA
# through trust-manager; the host does neither. Without the three things below a pull fails with "no such host" or
# "x509: certificate signed by unknown authority".
#
#   1. /etc/hosts:  10.10.10.200  registry.lab.internal         (Traefik's address, where lab-dns points every name)
#   2. /etc/containerd/certs.d/registry.lab.internal/ca.crt      (the private CA's public certificate: lab-ca.crt)
#   3. /etc/containerd/certs.d/registry.lab.internal/hosts.toml  (tells containerd to use that CA for this one host)
#
# containerd reads hosts.toml on every pull, so nothing is restarted. It does need `config_path` to point at
# /etc/containerd/certs.d in its main config; this script CHECKS that and tells you if it is not so, but never edits
# that file or restarts containerd (a restart on a node with running pods is your call).
#
# Run it ON the node, as root. Default is a CHECK that changes nothing; --apply writes what is missing.
#   scp scripts/node-registry-trust.sh lab-ca.crt <node>:/tmp/
#   ssh <node> 'sudo bash /tmp/node-registry-trust.sh --ca /tmp/lab-ca.crt'            # check
#   ssh <node> 'sudo bash /tmp/node-registry-trust.sh --ca /tmp/lab-ca.crt --apply'    # write
# Then, from the laptop, mark the node as ready (only labelled nodes may run the sample app):
#   kubectl label node <node> lab.internal/registry-ready=true
# And prove it from the node with a real pull once an image exists (credentials are the read-only Nexus user's):
#   sudo crictl pull --creds '<user>:<password>' registry.lab.internal/mnmsw-api-spec@sha256:<digest>
#
# Safe to re-run. Exit 0 = ready, 1 = something is missing (check mode) or refused, 3 = containerd needs its config_path.
# NODE_ROOT=<dir> prefixes every path, so the script can be tried on a copy of /etc without touching a real node.
set -euo pipefail

HOST=registry.lab.internal
ADDR=${REGISTRY_ADDR:-10.10.10.200}
ROOT=${NODE_ROOT:-}
CERTS_DIR=$ROOT/etc/containerd/certs.d/$HOST
HOSTS_FILE=$ROOT/etc/hosts
CA_SRC=
APPLY=0

while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1; shift ;;
    --ca)
      [ $# -ge 2 ] || { echo "--ca needs a file" >&2; exit 2; }
      CA_SRC=$2; shift 2 ;;
    *) echo "unknown argument: $1 (use --ca FILE, --apply)" >&2; exit 2 ;;
  esac
done
[ -n "$CA_SRC" ] || { echo "give the CA certificate: --ca lab-ca.crt (in the repo root; scripts/export-lab-ca.sh makes it)" >&2; exit 2; }
[ -s "$CA_SRC" ] || { echo "$CA_SRC is missing or empty" >&2; exit 2; }
grep -q 'BEGIN CERTIFICATE' "$CA_SRC" || { echo "$CA_SRC is not a PEM certificate" >&2; exit 2; }
# A private KEY must never be copied onto a node by mistake.
if grep -q 'PRIVATE KEY' "$CA_SRC"; then echo "$CA_SRC contains a private key: refusing" >&2; exit 2; fi

missing=0
ok()   { printf 'ok       %s\n' "$1"; }
todo() { printf 'MISSING  %s\n' "$1"; missing=1; }

# The file content containerd needs for this host. "pull" and "resolve" only: a node never pushes.
want_hosts_toml=$(cat <<EOF
server = "https://$HOST"

[host."https://$HOST"]
  capabilities = ["pull", "resolve"]
  ca = "/etc/containerd/certs.d/$HOST/ca.crt"
EOF
)

# Write a file only when its content differs (atomic: temp file, then rename).
put() {
  local dest=$1 content=$2
  mkdir -p "$(dirname "$dest")"
  printf '%s\n' "$content" > "$dest.tmp"
  chmod 0644 "$dest.tmp"
  mv "$dest.tmp" "$dest"
}

# 1. The name. Another entry for the same name is somebody's decision: do not rewrite it.
entry="$ADDR $HOST"
if [ -f "$HOSTS_FILE" ] && grep -Eq "^[[:space:]]*$ADDR[[:space:]]+([^#]*[[:space:]])?$HOST([[:space:]]|\$)" "$HOSTS_FILE"; then
  ok "$HOSTS_FILE has $entry"
elif [ -f "$HOSTS_FILE" ] && grep -Eq "^[[:space:]]*[0-9a-fA-F:.]+[[:space:]]+([^#]*[[:space:]])?$HOST([[:space:]]|\$)" "$HOSTS_FILE"; then
  echo "REFUSED  $HOSTS_FILE already maps $HOST to another address; fix that line by hand (it should be $ADDR)" >&2
  exit 1
elif [ "$APPLY" -eq 1 ]; then
  printf '%s\n' "$entry" >> "$HOSTS_FILE"; ok "$HOSTS_FILE: added $entry"
else
  todo "$HOSTS_FILE has no entry for $HOST"
fi

# 2. The CA, byte for byte.
if [ -f "$CERTS_DIR/ca.crt" ] && cmp -s "$CA_SRC" "$CERTS_DIR/ca.crt"; then
  ok "$CERTS_DIR/ca.crt matches $CA_SRC"
elif [ "$APPLY" -eq 1 ]; then
  mkdir -p "$CERTS_DIR"; cp "$CA_SRC" "$CERTS_DIR/ca.crt.tmp"; chmod 0644 "$CERTS_DIR/ca.crt.tmp"
  mv "$CERTS_DIR/ca.crt.tmp" "$CERTS_DIR/ca.crt"; ok "$CERTS_DIR/ca.crt written"
else
  todo "$CERTS_DIR/ca.crt is absent or different"
fi

# 3. hosts.toml.
if [ -f "$CERTS_DIR/hosts.toml" ] && [ "$(cat "$CERTS_DIR/hosts.toml")" = "$want_hosts_toml" ]; then
  ok "$CERTS_DIR/hosts.toml"
elif [ "$APPLY" -eq 1 ]; then
  put "$CERTS_DIR/hosts.toml" "$want_hosts_toml"; ok "$CERTS_DIR/hosts.toml written"
else
  todo "$CERTS_DIR/hosts.toml is absent or different"
fi

# 4. containerd must be told to read certs.d. Checked, never edited.
rc=0
if [ -n "$ROOT" ]; then
  echo "skipped  containerd config_path check (NODE_ROOT is set)"
elif ! command -v containerd >/dev/null 2>&1; then
  echo "skipped  containerd config_path check (no containerd binary here: is this a node?)"
elif containerd config dump 2>/dev/null | grep -Eq "config_path *= *['\"]/etc/containerd/certs\.d['\"]([[:space:]]|$)"; then
  ok "containerd reads /etc/containerd/certs.d"
else
  rc=3
  cat >&2 <<'EOF'
ACTION   containerd's `config_path` does not point at /etc/containerd/certs.d, so hosts.toml would be ignored.
         In /etc/containerd/config.toml, set (the section name depends on the version: `containerd config dump | grep -n registry`):
             [plugins."io.containerd.grpc.v1.cri".registry]          # containerd 1.x
               config_path = "/etc/containerd/certs.d"
             [plugins.'io.containerd.cri.v1.images'.registry]        # containerd 2.x
               config_path = '/etc/containerd/certs.d'
         then `systemctl restart containerd` (running pods keep running; do it one node at a time, after a drain if you prefer).
EOF
fi

if [ "$missing" -ne 0 ]; then echo "not ready: re-run with --apply"; exit 1; fi
[ "$rc" -eq 0 ] && echo "ready: label the node with lab.internal/registry-ready=true"
exit "$rc"
