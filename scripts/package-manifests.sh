#!/usr/bin/env bash
# Bundle what this repository deploys, as one file named after the commit it was built from:
#   dist/mnmsw-k8s-manifests-<12-char commit>.tar.gz   (+ a .sha256 next to it)
#
# The bundle is the rendered output (`kubectl kustomize`) of every kustomization that scripts/validate.sh
# checks, so it is exactly what was proven to build, plus MANIFEST.txt (commit, repository, one sha256 per
# file). Jenkins builds it on every run of the CI job; scripts/publish-to-nexus.sh uploads it when the
# credential is configured. Needs only `kubectl`, `git`, `tar` and `gzip`; no network, no cluster access.
#
# Same commit, same bytes: names, order, owners and timestamps are fixed (GNU tar, which the CI tools image
# has; bsdtar on macOS lacks --sort, so a local bundle is a check of the script, not a byte-identical copy).
#
# Usage:  ./scripts/package-manifests.sh [OUTDIR]      (default OUTDIR: dist)
set -euo pipefail
cd "$(dirname "$0")/.."

out=${1:-dist}
commit=$(git rev-parse HEAD)
short=${commit:0:12}
name="mnmsw-k8s-manifests-$short.tar.gz"
# Tracked files changed since the commit (untracked build output such as dist/ does not count): a bundle
# from such a tree is not "the bundle of $short", so say so in its name.
if ! git diff --quiet HEAD --; then
  name="mnmsw-k8s-manifests-$short-dirty.tar.gz"
  echo "warning: tracked files differ from $short; the bundle is named -dirty and must not be published" >&2
fi

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bundle" "$out"

# The same set of directories validate.sh renders, in a fixed order. A directory's path becomes its file
# name: clusters/homelab/platform -> clusters_homelab_platform.yaml
n=0
while IFS= read -r dir; do
  dir=${dir#./}
  if ! kubectl kustomize "$dir" > "$tmp/bundle/${dir//\//_}.yaml" 2> "$tmp/err"; then
    echo "kubectl kustomize $dir failed:" >&2; sed 's/^/  /' "$tmp/err" >&2; exit 1
  fi
  n=$((n + 1))
done < <(find . -name kustomization.yaml -not -path './archive/*' -not -path './.git/*' -not -path './.claude/*' \
           -not -path './dist/*' -exec dirname {} \; | LC_ALL=C sort)
[ "$n" -gt 0 ] || { echo "no kustomization found" >&2; exit 1; }

{
  echo "repository  https://github.com/iam-sebastien/mnmsw-k8s"
  echo "commit      $commit"
  echo "files       $n rendered kustomizations (sha256 below)"
  echo
  for f in "$tmp"/bundle/*.yaml; do echo "$(sha256 "$f")  $(basename "$f")"; done
} > "$tmp/bundle/MANIFEST.txt"

tar_opts=()
if tar --version 2>/dev/null | grep -q 'GNU tar'; then
  tar_opts=(--sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner)
else
  echo "note: not GNU tar; this bundle is not byte-reproducible" >&2
fi
tar ${tar_opts[@]+"${tar_opts[@]}"} -cf - -C "$tmp/bundle" . | gzip -n > "$out/$name"
echo "$(sha256 "$out/$name")  $name" > "$out/$name.sha256"

echo "packaged $out/$name"
echo "  commit  $commit"
echo "  files   $n rendered kustomizations + MANIFEST.txt"
echo "  size    $(wc -c < "$out/$name" | tr -d ' ') bytes"
echo "  sha256  $(cut -d' ' -f1 "$out/$name.sha256")"
