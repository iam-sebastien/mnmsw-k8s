#!/usr/bin/env bash
# Seal the GitHub token the sample app's DELIVERY pipeline uses to open promotion pull requests in this repository:
#
#   ci/github-promote -> platform/jenkins/extras/github-promote.sealed.yaml
#       key token: a GitHub fine-grained personal access token. The delivery pipeline's agent pod mounts it as a FILE at
#       /run/github-promote/token (scripts/promote-image.sh reads it from there: it is on no command line, in no URL and
#       in no log). It is mounted into that one pod only. Without the Secret the delivery job stops at its first stage
#       and says so; the build pipeline (Jenkinsfile) never needs it.
#
# First, on GitHub (Settings, Developer settings, Personal access tokens, Fine-grained tokens), by hand:
#   * Resource owner: you. Repository access: ONLY `iam-sebastien/mnmsw-k8s` (not "all repositories").
#   * Repository permissions: Contents: Read and write, Pull requests: Read and write. Nothing else (Metadata: read is added).
#   * Expiration: 90 days or less. Put the date in your calendar: an expired token makes the pipeline fail with a clear
#     "push failed" message, not silently.
#   Copy it to the clipboard and run this script (it asks for it without echoing).
#
# WHAT THIS TOKEN CAN DO, honestly: Contents write means it can push to ANY branch of that repository. `main` is protected
# (a pull request is required, administrators included, with the `manifests` and `secrets` checks passing, and no force
# pushes), so it cannot push there directly. But the token acts as its OWNER: it can still open a pull request and merge it
# itself through the API once those two checks pass, because nothing requires a second person's review (a sole owner cannot
# approve their own pull requests). The pipeline only pushes new `promote/*` branches (the script it runs refuses anything
# else) and never merges. A token that could not merge its own pull request needs its own identity, such as a GitHub App
# whose pull requests you approve; that is not set up. Expire the token (90 days) and revoke it on GitHub if it leaks.
#
# Non-interactive (for testing): GITHUB_PROMOTE_TOKEN in the environment.
# Safe to re-run: an existing file is kept; `--rotate` replaces it (new token on GitHub first, then here, commit, merge,
# sync ONLY that object of the jenkins Application: pods read the Secret when they start, no restart).
#
# Needs: kubeseal, python3, and a way to get the sealing certificate (see lib/seal.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/seal.sh
require_tools kubeseal python3

OUT=platform/jenkins/extras/github-promote.sealed.yaml

ROTATE=0
for arg in "$@"; do
  case "$arg" in
    --rotate) ROTATE=1 ;;
    *) echo "unknown argument: $arg (use --rotate)" >&2; exit 2 ;;
  esac
done
if [ -e "$OUT" ] && [ "$ROTATE" -eq 0 ]; then
  echo "keeping $OUT (--rotate replaces it)"; exit 0
fi

token=${GITHUB_PROMOTE_TOKEN:-}
if [ -z "$token" ]; then read -r -s -p "GitHub token (not shown): " token </dev/tty; echo; fi
[ -n "$token" ] || { echo "a token is required" >&2; exit 1; }
case "$token" in *[[:space:]]*) echo "the token must not contain whitespace (copied with a newline?)" >&2; exit 1 ;; esac
# A fine-grained token starts with github_pat_, a classic one with ghp_. A classic token cannot be limited to one
# repository, so it is refused: it would reach every repository you own.
case "$token" in
  github_pat_*) ;;
  ghp_*) echo "refusing a classic token: it cannot be limited to one repository. Make a fine-grained one (see the top of this script)." >&2; exit 1 ;;
  *) echo "that does not look like a GitHub token (expected it to start with github_pat_)" >&2; exit 1 ;;
esac

ensure_cert
export GITHUB_PROMOTE_VALUE="$token"
unset token
seal github-promote ci "$OUT" "app.kubernetes.io/part-of=kubernetes-platform" token=GITHUB_PROMOTE_VALUE
unset GITHUB_PROMOTE_VALUE

add_resource platform/jenkins/extras github-promote.sealed.yaml
echo "done. Commit the sealed file, merge, then sync ONLY that object of the jenkins Application."
echo "The token is readable only from the cluster Secret ci/github-promote."
