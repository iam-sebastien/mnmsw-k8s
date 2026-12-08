#!/usr/bin/env bash
# Print the image tag for images/jenkins-controller: <jenkins version>-<first 12 hex of sha256 over Dockerfile + plugins.txt>.
#
# Why a content hash: Argo CD deploys what git says, so the tag has to be written into
# platform/jenkins/values.yaml BEFORE the image exists. A tag derived from the build inputs is known
# ahead of time, can never point at two different images, and changes exactly when the plugins or the
# base image change. The CI workflow computes it with this same script; scripts/validate.sh checks that
# values.yaml carries it.
#
# Usage:  scripts/jenkins-image-tag.sh        (prints e.g. 2.580.3-1a2b3c4d5e6f)
set -euo pipefail
dir="$(cd "$(dirname "$0")/../images/jenkins-controller" && pwd)"
sha() { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi; }
version=$(sed -nE 's|^# jenkins/jenkins:([0-9][0-9.]*)-.*|\1|p' "$dir/Dockerfile" | head -1)
[ -n "$version" ] || { echo "no '# jenkins/jenkins:<version>-<jdk>' comment in the Dockerfile" >&2; exit 1; }
hash=$(cat "$dir/Dockerfile" "$dir/plugins.txt" | sha | cut -c1-12)
echo "$version-$hash"
