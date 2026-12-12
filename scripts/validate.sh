#!/usr/bin/env bash
# Render every kustomization (outside archive/) and enforce a few repo policies.
# Needs only `kubectl` (it bundles kustomize). Run from anywhere:  ./scripts/validate.sh
# CI runs the same script (.github/workflows/validate.yaml).
set -uo pipefail
cd "$(dirname "$0")/.."

fail=0
note() { printf '%s\n' "$*"; }

# 1. Every kustomization must build, and what it renders must satisfy the policies.
while IFS= read -r k; do
  d=$(dirname "$k")
  if ! out=$(kubectl kustomize "$d" 2>&1); then
    note "FAIL build   $d"; sed 's/^/       /' <<<"$out"; fail=1; continue
  fi
  note "ok   build   $d"

  # No floating tags: `:latest` (or no tag at all) makes a pod restart a silent upgrade.
  if grep -Eq '^\s+image:\s+\S+:latest(\s|$)' <<<"$out"; then
    note "FAIL policy  $d renders an image tagged :latest"; fail=1
  fi
  # No Secrets in git: use SealedSecrets / an external secret store instead.
  if grep -Eq '^kind: Secret$' <<<"$out"; then
    note "FAIL policy  $d renders a Secret (commit it encrypted instead)"; fail=1
  fi
done < <(find . -name kustomization.yaml -not -path './archive/*' -not -path './.git/*' -not -path './.claude/*' | sort)

# 2. Cheap secret-pattern scan of the whole tree (CI additionally runs gitleaks over history).
if hits=$(grep -rEn -e 'tskey-[a-z]+-[A-Za-z0-9]+' -e '-----BEGIN [A-Z ]*PRIVATE KEY-----' \
          -e 'AKIA[0-9A-Z]{16}' -e 'gh[pousr]_[A-Za-z0-9]{36}' \
          --exclude-dir=.git --exclude=validate.sh . 2>/dev/null); then
  note "FAIL secrets  credential-looking strings found:"; sed -E 's/(:[0-9]+:).*/\1 <redacted>/' <<<"$hits" | sed 's/^/       /'; fail=1
else
  note "ok   secrets  no credential patterns in tree"
fi

# 3. Every HOMEPAGE_VAR_* used by homepage's services.yaml must be defined.
used=$(grep -oh 'HOMEPAGE_VAR_[A-Z_]*' apps/homepage/base/config/*.yaml | sort -u)
defined=$(grep -oh '^HOMEPAGE_VAR_[A-Z_]*' apps/homepage/overlays/prod/homepage.env | sort -u)
if missing=$(comm -23 <(echo "$used") <(echo "$defined")) && [ -n "$missing" ]; then
  note "FAIL homepage undefined variables: $(echo $missing)"; fail=1
else
  note "ok   homepage all HOMEPAGE_VAR_* referenced are defined"
fi

# 4. Every Argo CD Application must be allowed by its AppProject: chart/git repo listed in
#    sourceRepos, destination namespace in destinations. Argo CD rejects violations only at sync
#    time on the cluster ("repository ... is not permitted in project"); catch them in the PR.
#    Uses ruby (preinstalled on macOS and GitHub runners) to read the rendered YAML.
if command -v ruby >/dev/null; then
  if out=$(kubectl kustomize clusters/homelab 2>/dev/null | ruby -ryaml -e '
      docs = YAML.load_stream($stdin.read).compact
      projects = docs.select { |d| d["kind"] == "AppProject" }.to_h { |d| [d["metadata"]["name"], d["spec"]] }
      bad = []
      docs.select { |d| d["kind"] == "Application" }.each do |a|
        name = a["metadata"]["name"]; spec = a["spec"]; pname = spec["project"] || "default"
        proj = projects[pname]
        next if pname == "default"            # the built-in project allows everything
        (bad << "#{name}: project #{pname} is not defined in clusters/homelab/projects"; next) unless proj
        repos = (spec["sources"] || [spec["source"]]).compact.map { |s| s["repoURL"] }
        repos.each do |r|
          ok = (proj["sourceRepos"] || []).any? { |p| File.fnmatch(p, r) }
          bad << "#{name}: repo #{r} is not in project #{pname} sourceRepos" unless ok
        end
        ns = spec.dig("destination", "namespace")
        ok = (proj["destinations"] || []).any? { |d| File.fnmatch(d["namespace"] || "*", ns.to_s) }
        bad << "#{name}: namespace #{ns} is not allowed by project #{pname}" unless ok
      end
      puts bad
      exit(bad.empty? ? 0 : 1)'); then
    note "ok   projects every Application is permitted by its AppProject"
  else
    note "FAIL projects Application/AppProject mismatch:"; sed 's/^/       /' <<<"$out"; fail=1
  fi
else
  note "FAIL projects ruby is required for the AppProject check"; fail=1
fi

# 5. The Jenkins controller image tag in values.yaml must be well formed: <jenkins version>-<12 hex>, the tag that
#    scripts/jenkins-image-tag.sh prints in mnmsw-api-spec, where the image is built. That an image exists under
#    this tag is NOT checked here: publish it first (merge there, wait for the workflow), then change the tag,
#    then sync. Until it exists the pod would sit in ImagePullBackOff.
if grep -A1 'repository: iam-sebastien/jenkins-controller' platform/jenkins/values.yaml | grep -qE 'tag: "[0-9]+(\.[0-9]+)+-[0-9a-f]{12}"'; then
  note "ok   jenkins image tag in values.yaml is well formed ($(grep -A1 'repository: iam-sebastien/jenkins-controller' platform/jenkins/values.yaml | grep -oE '"[^"]+"' | head -1 | tr -d '"'))"
else
  note "FAIL jenkins image tag: platform/jenkins/values.yaml needs controller.image.tag \"<jenkins version>-<12 hex>\" right after the repository line"
  note "       (the tag is printed by scripts/jenkins-image-tag.sh in mnmsw-api-spec)"; fail=1
fi

# 6. images/jenkins-controller moved to mnmsw-api-spec. .gitleaks.toml still exempts plugins.txt BY PATH, because old
#    commits hold the file and the Jenkins job scans every commit. So nothing may be committed at that path again.
if [ -e images/jenkins-controller/plugins.txt ]; then
  note "FAIL jenkins plugins.txt is back in this repository (it is exempt from gitleaks by path, and it is built in mnmsw-api-spec)"; fail=1
else
  note "ok   jenkins plugins.txt is not in this repository (the controller image is built in mnmsw-api-spec)"
fi

# 7. The Jenkinsfile must name the CI tools image whose tag is derived from images/ci-tools/Dockerfile: otherwise
#    a tool bump is merged while the pipeline keeps asking for the old image.
if want=$(scripts/ci-tools-image-tag.sh 2>&1); then
  if grep -qF "ghcr.io/iam-sebastien/ci-tools:$want" Jenkinsfile; then
    note "ok   ci-tools image tag in the Jenkinsfile matches images/ci-tools ($want)"
  else
    note "FAIL ci-tools image tag: the Jenkinsfile must use ghcr.io/iam-sebastien/ci-tools:$want"
    note "       (run scripts/ci-tools-image-tag.sh after changing images/ci-tools/Dockerfile)"; fail=1
  fi
else
  note "FAIL ci-tools image tag: $want"; fail=1
fi

[ "$fail" -eq 0 ] && note "ALL CHECKS PASSED" || note "CHECKS FAILED"
exit "$fail"
