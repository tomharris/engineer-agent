"""Archive the checks completed in this pipeline pass for a trusted project policy."""
import fnmatch
import json
import re
import shutil
import sys
from pathlib import Path


def record(policy, root, head, live, passed):
    if not re.fullmatch(r"[0-9a-f]{40}(?:[0-9a-f]{24})?", head):
        raise ValueError("expected full head")
    rules = json.loads(policy.read_text())
    if not isinstance(rules, list) or not rules:
        raise ValueError("expected a nonempty policy")
    paths = root.joinpath("paths").read_bytes().decode(errors="surrogateescape").split("\0")
    archive = root / "evidence" / head
    archive.mkdir(parents=True, exist_ok=True)
    report = {"head": head, "criteria": [], "eligible": head == live}
    files = {"ci": "ci.tsv", "browser": "browser-report.md", "qa": "qa/tests.out",
             "manual": None, "unverified": None}
    for rule in rules:
        if set(rule) - {"criterion", "stage", "path", "required"}:
            raise ValueError("unknown policy field")
        stage = rule["stage"]
        name = rule["criterion"]
        required = rule.get("required", True)
        if not isinstance(required, bool) or not isinstance(name, str) or not name.strip():
            raise ValueError("invalid criterion")
        artifact = stage + ".out" if re.fullmatch(r"contract/[\w.-]+", stage) else files[stage]
        if "path" in rule:
            if not rule["path"]:
                raise ValueError("empty path")
            if not any(p and fnmatch.fnmatchcase(p, rule["path"]) for p in paths):
                continue
        verified = artifact and stage in passed and (root / artifact).is_file() and (root / artifact).stat().st_size > 0
        if verified and stage == "ci":
            verified = any(line.startswith("pass\t") for line in (root / artifact).read_text().splitlines())
        kind = "manual" if stage == "manual" else "unverified"
        if verified:
            kind = "exploratory" if stage == "browser" else "automated"
            (archive / artifact).parent.mkdir(exist_ok=True)
            shutil.copyfile(root / artifact, archive / artifact)
        elif required:
            report["eligible"] = False
        report["criteria"].append({"criterion": name, "kind": kind,
                                   "artifact": artifact if verified else None})
    (archive / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    return report["eligible"]


if __name__ == "__main__":
    policy, directory, head, live, *passed = sys.argv[1:]
    sys.exit(0 if record(Path(policy), Path(directory), head, live, passed) else 1)
