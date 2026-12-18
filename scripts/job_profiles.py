"""Preview development profiles as ordinary validated engineer.yaml."""
import os
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml


class Loader(yaml.SafeLoader):
    def construct_mapping(self, node, deep=False):
        mapping = super().construct_mapping(node, deep)
        if len(mapping) != len(node.value):
            raise ValueError("duplicate key")
        return mapping


class Dumper(yaml.SafeDumper):
    def ignore_aliases(self, data):
        return True

    def increase_indent(self, flow=False, indentless=False):
        return super().increase_indent(flow, False)


def expand(config):
    profiles = config.pop("profiles")
    allowed = {"integration", "every", "days", "hours", "window", "board",
               "trusted_authors", "budget_usd", "guards", "after_pr", "base_branch"}
    for profile in profiles.values():
        if not isinstance(profile.get("trusted_authors", []), list):
            raise ValueError("expected a list of logins")
        if set(profile) - allowed or profile.get("integration") != "github-issues":
            raise ValueError("invalid development profile")
    for slug, project in config["projects"].items():
        for index, job in enumerate(project.get("jobs", [])):
            if "profile" not in job:
                continue
            name = job.pop("profile")
            defaults = profiles[name]
            if job["action"] not in ("implement-next", "address-feedback"):
                raise ValueError("invalid development action")
            if set(job) - {"id", "action", "rules", "trusted_authors", "budget_usd"}:
                raise ValueError("conflicting profile fields")
            if "trusted_authors" in job:
                authors = job["trusted_authors"]
                if not isinstance(authors, list) or not set(authors) <= set(defaults["trusted_authors"]):
                    raise ValueError("cannot widen trusted authors")
            if "budget_usd" in job and not 0 < job["budget_usd"] <= defaults["budget_usd"]:
                raise ValueError("cannot increase budget")
            project["jobs"][index] = {**defaults, **job}
            print(f"{slug}.{job['id']} inherits {name}: {sorted(defaults.keys()-job.keys())}", file=sys.stderr)


def preview():
    config = yaml.load(sys.stdin, Loader=Loader)
    expand(config)
    output = yaml.dump(config, Dumper=Dumper, sort_keys=False, width=100000)
    with tempfile.TemporaryDirectory() as directory:
        Path(directory, "engineer.yaml").write_text(output)
        subprocess.run(["bash", "-c", """
            source ./lib-paths.sh
            source ./lib-jobs.sh
            jobs_cfg_load
            rows="$(jobs_enumerate)"
            count=0
            while IFS= read -r row; do
              [ -n "$row" ] || continue
              jobs_validate "$row" "$rows" >&2 || exit 1
              count=$((count+1))
            done <<< "$rows"
            test "$count" = "$1"
        """, "preview", str(sum(len(p.get("jobs", [])) for p in config["projects"].values()))],
            cwd=Path(__file__).resolve().parent, check=True,
            env={**os.environ, "EA_AGENT_DIR": directory, "EA_JOBS_CFG": ""})
    print(output, end="")


if __name__ == "__main__":
    try:
        preview()
    except subprocess.CalledProcessError:
        sys.exit("Expanded jobs failed validation")
    except (KeyError, TypeError, ValueError, yaml.YAMLError) as exc:
        sys.exit(f"Invalid profile configuration: {exc}")
