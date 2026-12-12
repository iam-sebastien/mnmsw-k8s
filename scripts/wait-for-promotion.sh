#!/usr/bin/env bash
# Wait until an environment of the sample app runs a given VERSION, which means: the promotion pull request was merged,
# Argo CD synced it, and the new pod is serving. The delivery pipeline (mnmsw-api-spec's Jenkinsfile.deliver) runs this
# after scripts/promote-image.sh opened the pull request, then goes on to the next stage.
#
#   scripts/wait-for-promotion.sh --url http://mnmsw-sample-app.app-staging.svc.cluster.local:8080/ --version <tag> \
#       --timeout-min 240 [--pr NUMBER (--token-file FILE | --app-dir DIR [--token-helper FILE])]
#
# The service's `/` answers {"service": ..., "version": ...}, and the version IS the image tag (set at image build time),
# so a matching version is proof that the new image is the one answering. With --pr the pull request is watched too, so
# a PR that is CLOSED without being merged ends the wait at once instead of after the timeout.
# It prints a line only when the situation changes, so a four-hour wait is a handful of lines in the build log.
#
# GitHub credentials for --pr: either --token-file (a fixed token, for tests), or --app-dir with an optional --token-helper.
# In Jenkins, the helper defaults to the API repo checkout at $WORKSPACE/scripts/github-app-token.sh. Outside Jenkins, pass
# --token-helper explicitly. It mints a fresh installation token every 45 minutes; a token lives one hour and this can wait
# for four.
#
# Exit codes: 0 the environment runs the version, 5 the pull request was closed without merging, 6 timed out,
# 2 bad usage, 1 no GitHub token could be obtained at the start. The token is sent in a header FILE, never on a command line.
# Environment: WAIT_INTERVAL seconds between looks (default 20), TOKEN_REFRESH_SECONDS (default 2700), GITHUB_API, GITHUB_REPO
# (as in promote-image.sh).
set -uo pipefail

URL= VERSION= TIMEOUT_MIN= PR= TOKEN_FILE= APP_DIR= TOKEN_HELPER=
API=${GITHUB_API:-https://api.github.com}
REPO=${GITHUB_REPO:-iam-sebastien/mnmsw-k8s}
INTERVAL=${WAIT_INTERVAL:-20}
REFRESH=${TOKEN_REFRESH_SECONDS:-2700}

die() { echo "$1" >&2; exit "${2:-1}"; }
need() { [ $# -ge 2 ] || die "$1 needs a value" 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --url)         need "$@"; URL=$2; shift 2 ;;
    --version)     need "$@"; VERSION=$2; shift 2 ;;
    --timeout-min) need "$@"; TIMEOUT_MIN=$2; shift 2 ;;
    --pr)          need "$@"; PR=$2; shift 2 ;;
    --token-file)  need "$@"; TOKEN_FILE=$2; shift 2 ;;
    --app-dir)     need "$@"; APP_DIR=$2; shift 2 ;;
    --token-helper) need "$@"; TOKEN_HELPER=$2; shift 2 ;;
    *) die "unknown argument: $1" 2 ;;
  esac
done
case "$URL" in http://*|https://*) ;; *) die "--url must be http(s)://..." 2 ;; esac
printf '%s' "$VERSION" | grep -Eq '^[A-Za-z0-9._-]{1,64}$' || die "--version may hold only letters, digits, . _ -" 2
printf '%s' "$TIMEOUT_MIN" | grep -Eq '^[0-9]{1,5}$' || die "--timeout-min must be a number" 2
if [ -n "$PR" ]; then
  printf '%s' "$PR" | grep -Eq '^[0-9]{1,9}$' || die "--pr must be a pull request number" 2
  if [ -n "$APP_DIR" ] || [ -n "$TOKEN_HELPER" ]; then
    [ -n "$APP_DIR" ] || die "--token-helper needs --app-dir" 2
    [ -z "$TOKEN_FILE" ] || die "give --app-dir/--token-helper or --token-file, not both" 2
    if [ -z "$TOKEN_HELPER" ]; then
      [ -n "${WORKSPACE:-}" ] || die "--app-dir needs --token-helper outside Jenkins" 2
      TOKEN_HELPER="$WORKSPACE/scripts/github-app-token.sh"
    fi
    [ -x "$TOKEN_HELPER" ] || die "--token-helper must be an executable file: $TOKEN_HELPER" 2
  else
    [ -r "$TOKEN_FILE" ] && [ -s "$TOKEN_FILE" ] || die "--pr needs --token-file or --app-dir with --token-helper" 2
  fi
elif [ -n "$APP_DIR" ] || [ -n "$TOKEN_HELPER" ]; then
  die "--app-dir and --token-helper require --pr" 2
fi

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT; chmod 700 "$TMP"
last=; deadline=$(( $(date +%s) + TIMEOUT_MIN * 60 ))
say() { [ "$1" = "$last" ] || { echo "$(date -u +%H:%M:%SZ) $1"; last=$1; }; }

# The request headers carry the token; they are rebuilt whenever there is a new token.
make_headers() {
  printf 'Authorization: Bearer %s\nAccept: application/vnd.github+json\n' "$(cat "$1")" > "$TMP/headers"
  chmod 600 "$TMP/headers"
}
# A fresh installation token from the App (the old one is kept if GitHub cannot be reached just now).
mint() {
  if "$TOKEN_HELPER" --app-dir "$APP_DIR" --out "$TMP/app-token" > /dev/null 2> "$TMP/mint.err"; then
    make_headers "$TMP/app-token"; return 0
  fi
  say "could not get a GitHub token: $(head -c 200 "$TMP/mint.err")"; return 1
}
next_refresh=0
if [ -n "$PR" ] && [ -n "$APP_DIR" ]; then
  mint || exit 1
  next_refresh=$(( $(date +%s) + REFRESH ))
elif [ -n "$PR" ]; then
  make_headers "$TOKEN_FILE"
fi

while :; do
  if [ -n "$PR" ] && [ -n "$APP_DIR" ] && [ "$(date +%s)" -ge "$next_refresh" ]; then
    if mint; then next_refresh=$(( $(date +%s) + REFRESH )); else next_refresh=$(( $(date +%s) + 60 )); fi
  fi
  reported=
  body=$(curl -sS -m 8 "$URL" 2>/dev/null) && reported=$(printf '%s' "$body" | ruby -rjson -e 'puts((JSON.parse(STDIN.read)["version"] rescue "").to_s[0, 80])' 2>/dev/null)
  if [ "$reported" = "$VERSION" ]; then say "running version $VERSION: done"; exit 0; fi

  merged=unknown
  if [ -n "$PR" ]; then
    resp=$(curl -sS -m 15 -H "@$TMP/headers" "$API/repos/$REPO/pulls/$PR" 2>/dev/null || true)
    state=$(printf '%s' "$resp" | ruby -rjson -e 'j = JSON.parse(STDIN.read) rescue {}; puts "#{j["state"]} #{j["merged"]}"' 2>/dev/null || true)
    case "$state" in
      "open "*)       merged=no ;;
      "closed true")  merged=yes ;;
      "closed false") say "pull request #$PR was closed WITHOUT merging"; exit 5 ;;
    esac
  fi

  prefix=; [ "$merged" != yes ] || prefix="pull request #$PR merged; "
  if [ "$merged" = no ]; then say "waiting for pull request #$PR to be merged"
  elif [ -n "$reported" ]; then say "${prefix}the service reports version $reported, waiting for $VERSION"
  else say "${prefix}the service does not answer yet at $URL"
  fi

  [ "$(date +%s)" -lt "$deadline" ] || { say "timed out after $TIMEOUT_MIN minutes"; exit 6; }
  sleep "$INTERVAL"
done
