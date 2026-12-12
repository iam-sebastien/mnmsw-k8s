#!/usr/bin/env bash
# Print the image tag for images/ci-tools: <kubectl version>-<first 12 hex of sha256 over the Dockerfile>.
#
# Same idea as scripts/jenkins-image-tag.sh in mnmsw-api-spec: the Jenkinsfile names the image BEFORE it
# exists, so the tag is derived from the build input. It is known ahead of time, can never point at two different images, and
# changes exactly when the Dockerfile (a tool version, a checksum, the base digest) changes. The CI
# workflow computes it with this same script; scripts/validate.sh checks that the Jenkinsfile carries it.
#
# Usage:  scripts/ci-tools-image-tag.sh        (prints e.g. 1.34.13-1a2b3c4d5e6f)
set -euo pipefail
f="$(cd "$(dirname "$0")/../images/ci-tools" && pwd)/Dockerfile"
sha() { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi; }
version=$(sed -nE 's/^ARG KUBECTL_VERSION=v([0-9][0-9.]*)$/\1/p' "$f" | head -1)
[ -n "$version" ] || { echo "no 'ARG KUBECTL_VERSION=v<version>' line in the Dockerfile" >&2; exit 1; }
echo "$version-$(sha < "$f" | cut -c1-12)"
