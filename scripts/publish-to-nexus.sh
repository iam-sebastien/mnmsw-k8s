#!/usr/bin/env bash
# Upload a bundle made by scripts/package-manifests.sh to Nexus, then download it again and compare, so
# "published" means "the bytes in Nexus are the bytes that were built".
#
#   ./scripts/publish-to-nexus.sh dist/mnmsw-k8s-manifests-<12-char commit>.tar.gz
#
# Where it goes: the raw hosted repository NEXUS_REPO (default `manifests`) at NEXUS_URL (default the
# in-cluster Service, http://nexus.artifacts.svc.cluster.local:8081), under mnmsw-k8s/. Create the
# repository once in Nexus: Repository -> Create -> raw (hosted), "Allow redeploy" = Disable, so a
# published bundle can never be replaced. The URL is plain http on purpose: inside the cluster it needs no
# DNS name or CA trust, at the price of a Basic-auth password crossing the pod network unencrypted.
#
# The credential is a netrc file (default /run/nexus-deployer/netrc, mounted from the Secret
# ci/nexus-deployer, made by scripts/seal-nexus-deployer.sh). curl reads the file itself: the password is
# never an argument, never in the environment and never in the build log. Jenkins decides whether to run
# this at all (the Jenkinsfile skips the stage when the file is absent); run by hand it stops with a message.
#
# Safe to re-run: a bundle that is already there and identical is left alone. Exit codes: 0 published or
# already there, 1 failure, 2 usage or missing credential.
set -euo pipefail

NEXUS_URL=${NEXUS_URL:-http://nexus.artifacts.svc.cluster.local:8081}
NEXUS_REPO=${NEXUS_REPO:-manifests}
NETRC=${NEXUS_NETRC:-/run/nexus-deployer/netrc}

die() { echo "publish-to-nexus: $*" >&2; exit 1; }

[ $# -eq 1 ] || { echo "usage: $0 dist/mnmsw-k8s-manifests-<commit>.tar.gz" >&2; exit 2; }
file=$1
base=$(basename "$file")
[ -f "$file" ] || { echo "no such file: $file" >&2; exit 2; }
[[ $base =~ ^mnmsw-k8s-manifests-[0-9a-f]{12}\.tar\.gz$ ]] \
  || { echo "refusing $base: only a bundle named after one commit is published (a -dirty bundle is not)" >&2; exit 2; }
[ -r "$NETRC" ] || { echo "no credential at $NETRC (Secret ci/nexus-deployer, see scripts/seal-nexus-deployer.sh)" >&2; exit 2; }

url="$NEXUS_URL/repository/$NEXUS_REPO/mnmsw-k8s/$base"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

# curl_code ARGS...: print the HTTP status; the body goes to $tmp/body (also on errors, to show Nexus's reason).
curl_code() { curl -sS --netrc-file "$NETRC" -o "$tmp/body" -w '%{http_code}' "$@"; }

echo "bundle  $base ($(wc -c < "$file" | tr -d ' ') bytes)"
echo "target  $url"

# 1. Already there? Then compare, and leave it alone either way: the repository is write-once.
code=$(curl_code "$url") || die "cannot reach $NEXUS_URL"
case $code in
  200)
    if cmp -s "$file" "$tmp/body"; then echo "already published and identical: nothing to do"; exit 0; fi
    echo "NOTE: a bundle with this name is already published and its bytes differ from this build's."
    echo "      It is not replaced (write-once). A different tool version can render slightly different YAML."
    exit 0 ;;
  404) ;;
  401|403) die "Nexus refused the credential for reading ($code): is the account's role allowed to browse $NEXUS_REPO?" ;;
  *) die "unexpected HTTP $code asking whether the bundle exists: $(head -c 200 "$tmp/body")" ;;
esac

# 2. Upload.
code=$(curl_code --upload-file "$file" "$url") || die "upload to $NEXUS_URL failed"
case $code in
  200|201|204) ;;
  400) die "Nexus answered 400: the repository $NEXUS_REPO is probably not a raw hosted repository, or refuses this path: $(head -c 200 "$tmp/body")" ;;
  401|403) die "Nexus refused the credential ($code): the account needs add and edit rights on $NEXUS_REPO" ;;
  404) die "repository $NEXUS_REPO does not exist on $NEXUS_URL (create the raw hosted repository first)" ;;
  *) die "unexpected HTTP $code on upload: $(head -c 200 "$tmp/body")" ;;
esac

# 3. Download it again and compare.
code=$(curl_code "$url") || die "cannot download the bundle again"
[ "$code" = 200 ] || die "uploaded, but downloading it again answered HTTP $code"
cmp -s "$file" "$tmp/body" || die "uploaded, but what Nexus serves differs from what was built"
echo "published and verified: the bytes in Nexus equal the bytes built"
