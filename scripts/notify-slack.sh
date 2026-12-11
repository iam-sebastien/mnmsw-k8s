#!/usr/bin/env bash
# Post the result of a Jenkins build to Slack (the CI channel). Called from the `post` section of the
# Jenkinsfile on the agent pod; it NEVER fails the build: no webhook, no network or a Slack error only prints a line.
#
# The webhook URL is a credential. It is not in git, not in an environment variable and not on any command line:
# the Secret ci/slack-ci (scripts/seal-slack-webhooks.sh) is mounted as a file holding one curl config line,
# `url = "https://hooks.slack.com/services/..."`, and curl reads it with -K. Without the Secret the pod still
# starts and this script says it posted nothing (same pattern as the optional ci/nexus-deployer).
#
# Input, all from the environment (Jenkins sets most of it itself):
#   SLACK_RESULT    SUCCESS | FIXED | FAILURE | UNSTABLE | ABORTED   (FIXED = green again after a red build)
#   SLACK_DURATION  e.g. "2 min 41 sec"                              (optional)
#   JOB_NAME BUILD_NUMBER BUILD_URL STAGE_NAME                      (set by Jenkins; STAGE_NAME is the stage the
#                                                                    build was in, which for a failure is the one that failed)
#   SLACK_CURLRC    path of the curl config (default /run/slack-ci/curlrc)
#   SLACK_DRY_RUN=1 print the JSON instead of posting it (for testing; contains no secret)
# The commit shown is the one checked out in the current directory, if there is one. A build that fails before the
# checkout finishes (GitHub unreachable) has no repository and therefore no copy of this script: it posts nothing.
set -uo pipefail

CURLRC=${SLACK_CURLRC:-/run/slack-ci/curlrc}
if [ -z "${SLACK_DRY_RUN:-}" ] && [ ! -r "$CURLRC" ]; then
  echo "Slack: no webhook Secret (ci/slack-ci), nothing posted. See scripts/seal-slack-webhooks.sh."
  exit 0
fi

if git rev-parse --git-dir >/dev/null 2>&1; then
  export SLACK_COMMIT; SLACK_COMMIT=$(git log -1 --format='%h%x09%an%x09%s' 2>/dev/null || true)
fi

payload=$(ruby -rjson -e '
  esc = ->(s) { s.to_s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;") }   # a commit message must not ping @channel
  result = ENV.fetch("SLACK_RESULT", "UNKNOWN")
  look = {
    "SUCCESS"  => ["#2eb886", ":white_check_mark:", "passed"],
    "FIXED"    => ["#2eb886", ":white_check_mark:", "back to normal"],
    "FAILURE"  => ["#e01e5a", ":x:",                "FAILED"],
    "UNSTABLE" => ["#ecb22e", ":warning:",          "unstable"],
    "ABORTED"  => ["#808080", ":no_entry_sign:",    "aborted"],
  }.fetch(result, ["#808080", ":grey_question:", result.downcase])
  sha, author, subject = ENV.fetch("SLACK_COMMIT", "").split("\t", 3)
  text = sha ? "`#{sha}` #{esc.(subject)} (#{esc.(author)})" : "no commit information (the checkout did not finish)"
  fields = []
  fields << { title: "Stage", value: esc.(ENV["STAGE_NAME"]), short: true } if %w[FAILURE UNSTABLE ABORTED].include?(result) && ENV["STAGE_NAME"].to_s != ""
  fields << { title: "Duration", value: esc.(ENV["SLACK_DURATION"]), short: true } if ENV["SLACK_DURATION"].to_s != ""
  puts JSON.generate(attachments: [{
    color: look[0],
    title: "#{look[1]} #{esc.(ENV["JOB_NAME"])} ##{ENV["BUILD_NUMBER"]}: #{look[2]}",
    title_link: ENV["BUILD_URL"].to_s,
    text: text,
    fields: fields,
    footer: "Jenkins",
  }])
') || { echo "Slack: could not build the message, nothing posted."; exit 0; }

if [ -n "${SLACK_DRY_RUN:-}" ]; then printf '%s\n' "$payload"; exit 0; fi

printf '%s' "$payload" | curl --silent --show-error --fail --max-time 15 --retry 2 --retry-delay 2 \
  -K "$CURLRC" -H 'Content-Type: application/json' --data-binary @- -o /dev/null -w 'Slack: HTTP %{http_code}\n' \
  || echo "Slack: not delivered (the build result is not affected)."
exit 0
