#!/usr/bin/env bash
# Point one environment of the sample app at one image DIGEST, and (with --open-pr) propose that as a pull request.
#
# The delivery pipeline of mnmsw-api-spec (its Jenkinsfile.deliver) runs this on an agent pod, in a fresh clone of this
# repository. Promotion is a one-line change in git: the `digest:` under `images:` in
# apps/mnmsw-api-spec/overlays/<env>/kustomization.yaml. Argo CD applies it once the pull request is merged, so the
# merge is the approval and git keeps the history (and the rollback: put the previous digest back).
#
#   scripts/promote-image.sh --env dev|staging|prod --digest sha256:<64 hex> [--version TAG]   edit the file, print the diff
#   scripts/promote-image.sh ... --open-pr --token-file FILE [--build-url URL] [--note TEXT] [--supersede-open]
#                                   also: branch promote/<env>-<digest>-<time>, commit, push, open the pull request
#   scripts/promote-image.sh --env prod ... --qa-passed
#                                   the caller has verified a SIGNED attestation that this digest passed QA (see below)
#
# Rules it enforces, so the pipeline cannot be talked out of them:
#   * the digest is exactly sha256: and 64 lowercase hex characters, and not the all-zero placeholder;
#   * a build travels dev, then staging, then prod: `staging` only accepts the digest `dev` already runs, and `prod` only the
#     digest `staging` already runs, so nothing reaches an environment without having run in the one before it (the
#     pipeline's order is dev, staging, OWASP ZAP, a person's approval, then prod; this is the part git can check);
#   * the one exception is `prod --qa-passed`. QA and production are separate promotions, days apart, and staging may have
#     moved on to a newer build in between. What matters is that THIS digest passed QA, and that is a signed attestation in
#     the registry, not something git can see. The script cannot check a signature, so it trusts the flag: the pipeline
#     (Jenkinsfile.deliver in mnmsw-api-spec) passes it only after `cosign verify-attestation` succeeded, and the pull request
#     still needs a person's review. Without the flag, prod keeps the strict rule above;
#   * a branch named promote/*, never main: the token this is given may be able to write to the repository, so the script
#     only ever pushes its own new branch (no force, no existing branch).
#
# The token is a credential. It is read from a FILE (--token-file), handed to git through an askpass helper and to curl
# through a header file in a private temp directory: it is on no command line, in no URL and in no log. Run without `set -x`.
#
# Exit codes: 0 done, 10 the environment is ALREADY at this digest (nothing to do), 2 bad usage, 4 refused by a rule above,
# 1 anything else (push or API failure; the message says which).
# Environment (for tests): GITHUB_API (default https://api.github.com), GITHUB_REPO (default iam-sebastien/mnmsw-k8s),
# PROMOTE_BASE (the branch the PR targets, default main).
#
# Needs: bash, awk, git, and for --open-pr curl and ruby (provided by mnmsw-api-spec's CI tools image).
set -euo pipefail
cd "$(dirname "$0")/.."

ENVN= DIGEST= VERSION= OPEN_PR=0 SUPERSEDE_OPEN=0 TOKEN_FILE= BUILD_URL= NOTE= QA_PASSED=0
API=${GITHUB_API:-https://api.github.com}
REPO=${GITHUB_REPO:-iam-sebastien/mnmsw-k8s}
BASE=${PROMOTE_BASE:-main}

die() { echo "$1" >&2; exit "${2:-1}"; }
need() { [ $# -ge 2 ] || die "$1 needs a value" 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --env)        need "$@"; ENVN=$2; shift 2 ;;
    --digest)     need "$@"; DIGEST=$2; shift 2 ;;
    --version)    need "$@"; VERSION=$2; shift 2 ;;
    --token-file) need "$@"; TOKEN_FILE=$2; shift 2 ;;
    --build-url)  need "$@"; BUILD_URL=$2; shift 2 ;;
    --note)       need "$@"; NOTE=$2; shift 2 ;;
    --open-pr)    OPEN_PR=1; shift ;;
    --supersede-open) SUPERSEDE_OPEN=1; shift ;;
    --qa-passed)  QA_PASSED=1; shift ;;
    *) die "unknown argument: $1" 2 ;;
  esac
done

case "$ENVN" in dev|staging|prod) ;; *) die "--env must be dev, staging or prod" 2 ;; esac
[ "$QA_PASSED" -eq 0 ] || [ "$ENVN" = prod ] || die "--qa-passed only applies to --env prod" 2
printf '%s' "$DIGEST" | grep -Eq '^sha256:[0-9a-f]{64}$' || die "--digest must be sha256:<64 lowercase hex characters>" 2
[ "$DIGEST" != "sha256:$(printf '0%.0s' $(seq 64))" ] || die "refusing the all-zero placeholder digest" 4
if [ -n "$VERSION" ]; then printf '%s' "$VERSION" | grep -Eq '^[A-Za-z0-9._-]{1,64}$' || die "--version may hold only letters, digits, . _ -" 2; fi
if [ "$OPEN_PR" -eq 1 ]; then
  [ -r "$TOKEN_FILE" ] && [ -s "$TOKEN_FILE" ] || die "--open-pr needs a readable, non-empty --token-file" 2
  printf '%s' "$REPO" | grep -Eq '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$' || die "GITHUB_REPO must be owner/name" 2
elif [ "$SUPERSEDE_OPEN" -eq 1 ]; then
  die "--supersede-open requires --open-pr" 2
fi

overlay() { echo "apps/mnmsw-api-spec/overlays/$1/kustomization.yaml"; }
# The digest an overlay holds now: the only `digest:` line, which must exist exactly once.
current() {
  [ -f "$(overlay "$1")" ] || die "no overlay $(overlay "$1")" 1
  local n; n=$(grep -Ec '^[[:space:]]+digest:[[:space:]]+sha256:' "$(overlay "$1")" || true)
  [ "$n" -eq 1 ] || die "$(overlay "$1") must have exactly one digest line (found $n)" 1
  awk '/^[[:space:]]+digest:[[:space:]]+sha256:/ { print $2; exit }' "$(overlay "$1")"
}

FILE=$(overlay "$ENVN")
NOW=$(current "$ENVN")
if [ "$NOW" = "$DIGEST" ]; then echo "$ENVN already runs $DIGEST: nothing to promote"; exit 10; fi
# Each environment only takes what the one before it runs (dev has no environment before it).
case "$ENVN" in staging) BEFORE=dev ;; prod) BEFORE=staging ;; *) BEFORE= ;; esac
VIA_QA=0
if [ -n "$BEFORE" ]; then
  HELD=$(current "$BEFORE")
  if [ "$HELD" != "$DIGEST" ]; then
    # Only production can skip the look at the environment before it, and only with the caller's word that a signed QA
    # attestation for this very digest was verified (see the header).
    [ "$ENVN" = prod ] && [ "$QA_PASSED" -eq 1 ] \
      || die "refused: $ENVN only gets the digest $BEFORE runs. $BEFORE has $HELD, asked for $DIGEST" 4
    VIA_QA=1
    echo "note: $BEFORE runs $HELD, not $DIGEST; accepted because a signed QA attestation for this digest was verified"
  fi
fi

# Rewrite the one line, keeping its indentation. The version goes after it as a comment, for the people reading the diff.
SUFFIX=; [ -z "$VERSION" ] || SUFFIX=" # $VERSION"
awk -v d="$DIGEST" -v s="$SUFFIX" '
  /^[[:space:]]+digest:[[:space:]]+sha256:/ { match($0, /^[[:space:]]+/); print substr($0, 1, RLENGTH) "digest: " d s; next }
  { print }' "$FILE" > "$FILE.tmp"
mv "$FILE.tmp" "$FILE"
echo "$ENVN: $NOW -> $DIGEST${VERSION:+ ($VERSION)}"
git --no-pager diff --stat -- "$FILE" || true
[ "$OPEN_PR" -eq 1 ] || exit 0

# --- the pull request ---------------------------------------------------------------------------------------------------
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
chmod 700 "$TMP"
# git asks for a user name and a password; the answers come from here, the password from the token file.
cat > "$TMP/askpass.sh" <<'EOS'
#!/bin/sh
case "$1" in
  Username*) echo x-access-token ;;
  *) cat "$PROMOTE_TOKEN_FILE" ;;
esac
EOS
chmod 700 "$TMP/askpass.sh"
printf 'Authorization: Bearer %s\nAccept: application/vnd.github+json\nX-GitHub-Api-Version: 2022-11-28\n' "$(cat "$TOKEN_FILE")" > "$TMP/headers"
chmod 600 "$TMP/headers"

if [ "$SUPERSEDE_OPEN" -eq 1 ]; then
  # A newer delivery aborts an older one, but Jenkins cannot clean up a PR from a post block after its agent pod is gone.
  # Close only open promotion PRs for this environment, whose branch prefix is owned by this script. Never touch a human
  # branch or a PR in another environment. The API response is parsed without jq because ruby is part of ci-tools.
  prefix="promote/$ENVN-"
  old_prs=$(curl -fsS -H "@$TMP/headers" "$API/repos/$REPO/pulls?state=open&per_page=100" \
    | ruby -rjson -e 'j = JSON.parse(STDIN.read); prefix = ARGV.fetch(0); j.each { |p| puts "#{p["number"]}\t#{p.dig("head", "ref")}" if p.dig("head", "ref").to_s.start_with?(prefix) }' "$prefix") \
    || die "could not list open promotion pull requests" 1
  while IFS=$'\t' read -r number ref; do
    [ -n "$number" ] || continue
    curl -fsS -X PATCH -H "@$TMP/headers" -H 'Content-Type: application/json' \
      --data '{"state":"closed"}' "$API/repos/$REPO/pulls/$number" >/dev/null \
      || die "could not close superseded pull request #$number" 1
    # Branches are disposable pipeline output. Delete only the exact branch returned by the filtered API response.
    GIT_ASKPASS="$TMP/askpass.sh" GIT_TERMINAL_PROMPT=0 PROMOTE_TOKEN_FILE="$TOKEN_FILE" \
      git push -q origin --delete "$ref" 2>/dev/null || true
    echo "closed superseded promotion pull request #$number ($ref)"
  done <<EOF
$old_prs
EOF
fi

SHORT=${DIGEST#sha256:}; SHORT=${SHORT:0:12}
BRANCH="promote/$ENVN-$SHORT-$(date -u +%Y%m%dT%H%M%SZ)"
git checkout -q -b "$BRANCH"
git add "$FILE"
git -c user.name=mnmsw-ci -c user.email=ci@lab.internal commit -q \
  -m "chore(sample-app): promote ${VERSION:-$DIGEST} to $ENVN" \
  -m "Digest $DIGEST. Opened by the delivery pipeline${BUILD_URL:+: $BUILD_URL}"
# A plain push of a NEW branch: no --force, and git refuses to overwrite one that exists.
PROMOTE_TOKEN_FILE=$TOKEN_FILE GIT_ASKPASS=$TMP/askpass.sh GIT_TERMINAL_PROMPT=0 git push -q origin "$BRANCH" \
  || die "push of $BRANCH failed (token without write access to the repository? token expired?)" 1

export P_TITLE="Promote the sample app to $ENVN${VERSION:+: $VERSION}" P_HEAD=$BRANCH P_BASE=$BASE
case "$ENVN" in
  prod)
    if [ "$VIA_QA" -eq 1 ]; then
      WHY="A person signed this digest off in QA, which is recorded as a signed attestation in the registry that the pipeline has just verified, and a person approved the promotion in Jenkins. Staging may already run a newer build; merging this PR applies THIS digest to production."
    else
      WHY="Staging already runs this digest. The pipeline scanned it there with OWASP ZAP and a person approved it in Jenkins; merging this PR applies it to production."
    fi ;;
  staging) WHY="Dev already runs this digest. Merging this PR deploys it to staging, where the pipeline then scans it with OWASP ZAP." ;;
  *) WHY="The image was built, scanned and signed by the pipeline, and its signature has just been checked again. Merging this PR deploys it to dev, the first environment; staging comes next." ;;
esac
export P_BODY="Image digest: \`$DIGEST\`${VERSION:+
Version (the image tag): \`$VERSION\`}

$WHY
${BUILD_URL:+
Pipeline run: $BUILD_URL
}${NOTE:+
$NOTE
}
To roll back, put the previous digest back in a pull request.

Opened by the delivery pipeline of mnmsw-api-spec."
ruby -rjson -e 'puts JSON.generate(title: ENV["P_TITLE"], head: ENV["P_HEAD"], base: ENV["P_BASE"], body: ENV["P_BODY"])' > "$TMP/pr.json"

code=$(curl -sS -o "$TMP/resp.json" -w '%{http_code}' -H "@$TMP/headers" -H 'Content-Type: application/json' \
  --data-binary "@$TMP/pr.json" "$API/repos/$REPO/pulls") || die "could not reach $API" 1
if [ "$code" != 201 ]; then
  msg=$(ruby -rjson -e 'puts (JSON.parse(File.read(ARGV[0])) rescue {})["message"].to_s[0, 200]' "$TMP/resp.json")
  # Do not leave the branch behind: it is the one this run just created, so deleting it is safe (best effort).
  PROMOTE_TOKEN_FILE=$TOKEN_FILE GIT_ASKPASS=$TMP/askpass.sh GIT_TERMINAL_PROMPT=0 git push -q origin --delete "$BRANCH" 2>/dev/null || true
  die "GitHub answered $code when opening the pull request: $msg" 1
fi
ruby -rjson -e 'r = JSON.parse(File.read(ARGV[0])); puts "PR_NUMBER=#{r["number"]}"; puts "PR_URL=#{r["html_url"]}"' "$TMP/resp.json"
