#!/usr/bin/env bash
# Seal the credentials of the GitHub App the delivery pipeline uses to open promotion pull requests in this repository:
#
#   ci/github-app -> platform/jenkins/extras/github-app.sealed.yaml
#       keys app-id, installation-id (numbers) and private-key.pem (the App's RSA private key). The delivery pipeline's agent
#       pod mounts them at /run/github-app and trades them for a one-hour installation token
#       (mnmsw-api-spec/scripts/github-app-token.sh):
#       the private key is never on a command line, in a URL or in a log, and no long-lived token exists anywhere. Mounted
#       into that one pod only. Without the Secret the delivery job stops at its first GitHub step and says so.
#
# Why an App: see mnmsw-api-spec/scripts/github-app-token.sh. Short version: it is a separate, non-administrator identity,
# so branch protection can require a person's approval of what the pipeline proposes.
#
# First, on GitHub, by hand (the pull request that added this script lists the exact clicks and a prefilled link):
#   1. Create the App (Settings, Developer settings, GitHub Apps, New): repository permissions Contents: Read and write and
#      Pull requests: Read and write, webhook OFF, "Only on this account".
#   2. Install it, "Only select repositories": iam-sebastien/mnmsw-k8s and nothing else.
#   3. App ID: on the App's settings page. Installation ID: the number at the end of the URL of the installation's settings
#      page (github.com/settings/installations/<number>).
#   4. "Generate a private key" on the App's page: GitHub downloads a .pem file. That file is the only copy there will ever be.
# Then:  scripts/seal-github-app.sh --pem ~/Downloads/<the file>.pem     (it asks for the two numbers)
# and DELETE the .pem afterwards (`rm -P file`): the sealed copy is the one that matters, and a lost key is replaced by
# generating another on GitHub and running this script with --rotate.
#
# Non-interactive (for testing): GITHUB_APP_ID and GITHUB_APP_INSTALLATION_ID in the environment.
# Safe to re-run: an existing file is kept; `--rotate` replaces it (commit, merge, then sync ONLY that object of the jenkins
# Application: pods read the Secret when they start, no restart).
#
# Needs: kubeseal, python3, openssl, and a way to get the sealing certificate (see lib/seal.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/seal.sh
require_tools kubeseal python3 openssl

OUT=platform/jenkins/extras/github-app.sealed.yaml

ROTATE=0 PEM=
while [ $# -gt 0 ]; do
  case "$1" in
    --rotate) ROTATE=1; shift ;;
    --pem)
      [ $# -ge 2 ] || { echo "--pem needs the path of the downloaded .pem file" >&2; exit 2; }
      PEM=$2; shift 2 ;;
    *) echo "unknown argument: $1 (use --pem FILE, --rotate)" >&2; exit 2 ;;
  esac
done
if [ -e "$OUT" ] && [ "$ROTATE" -eq 0 ]; then
  echo "keeping $OUT (--rotate replaces it)"; exit 0
fi
[ -n "$PEM" ] || { echo "give the private key: --pem ~/Downloads/<app name>.<date>.private-key.pem" >&2; exit 2; }
[ -r "$PEM" ] && [ -s "$PEM" ] || { echo "$PEM is missing or empty" >&2; exit 1; }
# It must be a private key, and one OpenSSL can read: a certificate, a public key or a wrong file is refused here, not by
# the pipeline hours later.
grep -q 'PRIVATE KEY-----' "$PEM" || { echo "$PEM is not a private key (no 'PRIVATE KEY' header)" >&2; exit 1; }
openssl pkey -in "$PEM" -noout 2>/dev/null || { echo "$PEM is not a readable private key" >&2; exit 1; }

app_id=${GITHUB_APP_ID:-}
if [ -z "$app_id" ]; then read -r -p "App ID (a number, on the App's settings page): " app_id </dev/tty; fi
inst_id=${GITHUB_APP_INSTALLATION_ID:-}
if [ -z "$inst_id" ]; then read -r -p "Installation ID (the number at the end of the installation's settings URL): " inst_id </dev/tty; fi
printf '%s' "$app_id" | grep -Eq '^[0-9]{1,12}$' || { echo "the App ID must be a number" >&2; exit 1; }
printf '%s' "$inst_id" | grep -Eq '^[0-9]{1,12}$' || { echo "the installation ID must be a number" >&2; exit 1; }

ensure_cert
export GITHUB_APP_ID_VALUE="$app_id" GITHUB_APP_INSTALLATION_VALUE="$inst_id"
GITHUB_APP_PEM_VALUE=$(cat "$PEM"); export GITHUB_APP_PEM_VALUE
unset app_id inst_id
seal github-app ci "$OUT" "app.kubernetes.io/part-of=kubernetes-platform" \
  app-id=GITHUB_APP_ID_VALUE installation-id=GITHUB_APP_INSTALLATION_VALUE private-key.pem=GITHUB_APP_PEM_VALUE
unset GITHUB_APP_ID_VALUE GITHUB_APP_INSTALLATION_VALUE GITHUB_APP_PEM_VALUE

add_resource platform/jenkins/extras github-app.sealed.yaml
echo "done. Commit the sealed file, merge, then sync ONLY that object of the jenkins Application."
echo "Now delete the downloaded key:  rm -P '$PEM'"
echo "The credentials are readable only from the cluster Secret ci/github-app."
