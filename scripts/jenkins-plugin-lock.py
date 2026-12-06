#!/usr/bin/env python3
"""Print a fully pinned Jenkins plugin list, as YAML list items, for platform/jenkins/values.yaml.

Why: the Jenkins chart pins only a few top-level plugins and lets jenkins-plugin-cli resolve the rest at
start. The pins can disagree with each other (chart 5.14.10: `kubernetes` 4560 needs pipeline-model-extensions
2.2277, which needs newer workflow-job / pipeline-model-api / pipeline-stage-step than `workflow-aggregator`
608 pulls in), and then Pipeline fails to load. This takes the top-level plugins and walks their required
dependencies in the Jenkins update center for ONE core version, at the latest version listed there, so every
plugin in the result satisfies every other. Replace the list under `controller.installPlugins` with the output.
It replaces the chart's own list, so every plugin is a top-level pin and jenkins-plugin-cli has nothing left to
resolve. Re-run it (and review the diff) to bump plugins. Several plugin names contain words such as `auth` or
`token`, so .gitleaks.toml allowlists the `- name:version` line shape.

Usage:  scripts/jenkins-plugin-lock.py [CORE_VERSION] [plugin ...]
        scripts/jenkins-plugin-lock.py 2.580.3 kubernetes workflow-aggregator git configuration-as-code oic-auth matrix-auth
Needs only the Python standard library and network access to updates.jenkins.io.
"""
import json
import sys
import urllib.request

DEFAULT_CORE = "2.580.3"
DEFAULT_TOP = ["kubernetes", "workflow-aggregator", "git", "configuration-as-code", "oic-auth", "matrix-auth"]


def main() -> int:
    core = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_CORE
    top = sys.argv[2:] or DEFAULT_TOP
    url = f"https://updates.jenkins.io/update-center.actual.json?version={core}"
    with urllib.request.urlopen(url, timeout=120) as resp:  # follows the redirect to a mirror
        center = json.load(resp)
    if center["core"]["version"] != core:
        print(f"update center answered for core {center['core']['version']}, not {core}", file=sys.stderr)
        return 1
    plugins = center["plugins"]

    wanted, queue = {}, list(top)
    while queue:
        name = queue.pop()
        if name in wanted:
            continue
        if name not in plugins:
            print(f"plugin {name} is not in the update center for core {core}", file=sys.stderr)
            return 1
        wanted[name] = plugins[name]["version"]
        queue.extend(d["name"] for d in plugins[name]["dependencies"] if not d.get("optional"))

    for name in sorted(wanted):
        print(f"    - {name}:{wanted[name]}")
    print(f"# {len(wanted)} plugins for core {core}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
