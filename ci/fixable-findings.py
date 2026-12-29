#!/usr/bin/env python3
"""List High/Critical findings that already have a fix, across Grype reports.

Usage: fixable-findings.py OUT.md SCAN.json [SCAN.json ...]

Each SCAN.json is a Grype JSON report named scan-<variant>-<arch>.json
(scan-ubi10-amd64.json, scan-hummingbird-arm64.json). The image name comes
from the file name.

Writes a Markdown body to OUT.md (empty when nothing is fixable) and prints
two lines for $GITHUB_OUTPUT: count=<n> and fingerprint=<hash of the set>.
The fingerprint lets the workflow skip updating the issue when nothing changed.

Findings without a fix are left out on purpose: they are visible in each run's
summary, and an issue nobody can act on just gets ignored.
"""
import collections
import hashlib
import json
import os
import re
import sys

SEVERITIES = {"Critical", "High"}


def image_of(path: str) -> str:
    base = os.path.basename(path)
    m = re.match(r"scan-(?:(.+)-)?(amd64|arm64)\.json$", base)
    if not m:
        return base
    return f"{m.group(1) or 'openclaw'} ({m.group(2)})"


def owner_of(art: dict) -> str:
    kind = art.get("type", "")
    paths = " ".join(loc.get("path", "") for loc in art.get("locations", []))
    if kind == "rpm":
        return "Red Hat: the next nightly applies it (dnf upgrade, or the rebuilt Hummingbird base)"
    if kind == "binary" and "/usr/local/bin/node" in paths:
        return "Node.js release: the next nightly installs the newest Node release of the line"
    if "/lib/node_modules/npm/" in paths:
        return "npm: the next nightly installs npm@latest; if it persists, npm has not shipped the fix"
    if "/node_modules/" in paths:
        return "Upstream dependency tree (openclaw/openclaw pnpm-lock)"
    return "Check the package location in the scan artifact"


def collect(paths):
    # key: (package, installed, type) -> details
    rows = {}
    for path in paths:
        try:
            with open(path) as fh:
                data = json.load(fh)
        except (OSError, json.JSONDecodeError) as exc:
            print(f"skipping {path}: {exc}", file=sys.stderr)
            continue
        image = image_of(path)
        for match in data.get("matches", []):
            vuln = match.get("vulnerability", {})
            fix = vuln.get("fix", {})
            if vuln.get("severity") not in SEVERITIES or fix.get("state") != "fixed":
                continue
            art = match.get("artifact", {})
            key = (art.get("name", "?"), art.get("version", "?"), art.get("type", "?"))
            row = rows.setdefault(key, {
                "images": set(), "ids": set(), "fixed": set(),
                "severity": set(), "owner": owner_of(art),
            })
            row["images"].add(image.split(" (")[0])
            row["ids"].add(vuln.get("id", "?"))
            row["fixed"].update(fix.get("versions", []))
            row["severity"].add(vuln.get("severity"))
    return rows


def render(rows) -> str:
    if not rows:
        return ""
    lines = [
        "High or Critical vulnerabilities **with a fix available** are in the published images.",
        "",
        "| Package | Installed | Fixed in | Severity | Advisories | Images | Who fixes it |",
        "|---|---|---|---|---|---|---|",
    ]
    for (name, version, kind), row in sorted(rows.items()):
        sev = "Critical" if "Critical" in row["severity"] else "High"
        ids = ", ".join(sorted(row["ids"]))
        lines.append(
            f"| `{name}` ({kind}) | {version} | {', '.join(sorted(row['fixed'])) or '?'} "
            f"| {sev} | {ids} | {', '.join(sorted(row['images']))} | {row['owner']} |"
        )
    lines += [
        "",
        "Findings without a fix are not listed; they are in each run's summary.",
        "This issue updates when the list changes and closes itself when it is empty.",
    ]
    return "\n".join(lines) + "\n"


def fingerprint(rows) -> str:
    canon = sorted(
        (k[0], k[1], k[2], sorted(v["ids"]), sorted(v["images"])) for k, v in rows.items()
    )
    return hashlib.sha256(json.dumps(canon).encode()).hexdigest()[:16]


def main() -> int:
    if len(sys.argv) < 3:
        print("usage: fixable-findings.py OUT.md SCAN.json [SCAN.json ...]", file=sys.stderr)
        return 2
    out, scans = sys.argv[1], sys.argv[2:]
    rows = collect(scans)
    with open(out, "w") as fh:
        fh.write(render(rows))
    print(f"count={len(rows)}")
    print(f"fingerprint={fingerprint(rows) if rows else ''}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
