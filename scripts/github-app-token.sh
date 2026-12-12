#!/usr/bin/env bash
# Turn the delivery pipeline's GitHub App credentials into a GitHub INSTALLATION TOKEN, valid for one hour, and write it to a file.
#
# Why an App and not a personal access token: a personal token acts as its owner, who is the repository's administrator, so
# nothing in branch protection can tell the pipeline from the owner (the pipeline could merge its own pull request). An App is
# a separate identity, `<app name>[bot]`, that is NOT an administrator: it cannot bypass the protection of `main`, and it
# cannot approve a pull request it opened. With "one approving review" required, a person must approve what the pipeline
# proposes. The installation token is also short-lived (one hour) and only exists in the pod, not in git or in Jenkins.
#
#   scripts/github-app-token.sh --app-dir /run/github-app --out /path/to/token-file
#
# --app-dir is the mounted Secret ci/github-app (scripts/seal-github-app.sh): three files, app-id, installation-id and
# private-key.pem. The App signs a short JWT with its private key (RS256, nine minutes), GitHub trades it for the installation
# token. Nothing secret is printed or put on a command line: the JWT goes to curl through a header FILE, and the result is
# written with mode 0600. Run without `set -x`.
#
# Exit codes: 0 done, 2 bad usage or unreadable credentials, 1 GitHub refused (the message GitHub gave is printed, not the JWT).
# Environment (for tests): GITHUB_API (default https://api.github.com).
# Needs: bash, ruby (with its bundled openssl and json), curl: provided by mnmsw-api-spec's CI tools image.
set -euo pipefail

APP_DIR= OUT=
API=${GITHUB_API:-https://api.github.com}

die() { echo "$1" >&2; exit "${2:-1}"; }
need() { [ $# -ge 2 ] || die "$1 needs a value" 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --app-dir) need "$@"; APP_DIR=$2; shift 2 ;;
    --out)     need "$@"; OUT=$2; shift 2 ;;
    *) die "unknown argument: $1" 2 ;;
  esac
done
[ -n "$APP_DIR" ] && [ -n "$OUT" ] || die "usage: github-app-token.sh --app-dir DIR --out FILE" 2
for f in app-id installation-id private-key.pem; do
  [ -r "$APP_DIR/$f" ] && [ -s "$APP_DIR/$f" ] || die "$APP_DIR/$f is missing or empty (Secret ci/github-app: see scripts/seal-github-app.sh)" 2
done
APP_ID=$(tr -d '[:space:]' < "$APP_DIR/app-id"); INSTALLATION_ID=$(tr -d '[:space:]' < "$APP_DIR/installation-id")
printf '%s' "$APP_ID" | grep -Eq '^[0-9]{1,12}$' || die "app-id must be a number" 2
printf '%s' "$INSTALLATION_ID" | grep -Eq '^[0-9]{1,12}$' || die "installation-id must be a number" 2

umask 077
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# The JWT: header.payload.signature, each base64url. iat is a minute in the past to forgive clock skew; GitHub allows at most
# ten minutes in total.
export APP_ID PEM_FILE="$APP_DIR/private-key.pem"
ruby -ropenssl -rjson -e '
  b64 = ->(s) { [s].pack("m0").tr("+/", "-_").delete("=") }   # base64url without padding; no `base64` gem needed
  key = begin
    OpenSSL::PKey::RSA.new(File.read(ENV["PEM_FILE"]).strip + "\n")
  rescue StandardError
    abort "private-key.pem is not a readable RSA private key"
  end
  abort "private-key.pem holds only a public key" unless key.private?
  now = Time.now.to_i
  input = b64.(JSON.generate(alg: "RS256", typ: "JWT")) + "." + b64.(JSON.generate(iat: now - 60, exp: now + 540, iss: ENV["APP_ID"].to_i))
  jwt = input + "." + b64.(key.sign(OpenSSL::Digest::SHA256.new, input))
  File.write(ARGV[0], "Authorization: Bearer #{jwt}\nAccept: application/vnd.github+json\nX-GitHub-Api-Version: 2022-11-28\n")
' "$TMP/headers" || die "could not sign the JWT" 2
unset APP_ID PEM_FILE

code=$(curl -sS -o "$TMP/resp.json" -w '%{http_code}' -m 30 -X POST -H "@$TMP/headers" --data-binary '' \
  "$API/app/installations/$INSTALLATION_ID/access_tokens") || die "could not reach $API" 1
if [ "$code" != 201 ]; then
  msg=$(ruby -rjson -e 'puts (JSON.parse(File.read(ARGV[0])) rescue {})["message"].to_s[0, 200]' "$TMP/resp.json")
  die "GitHub answered $code when trading the JWT for an installation token: $msg" 1
fi
ruby -rjson -e '
  r = JSON.parse(File.read(ARGV[0]))
  abort "GitHub sent no token" if r["token"].to_s.empty?
  File.write(ARGV[1], r["token"])
  puts "installation token written to #{ARGV[1]} (expires #{r["expires_at"]})"
' "$TMP/resp.json" "$OUT"
chmod 600 "$OUT"
