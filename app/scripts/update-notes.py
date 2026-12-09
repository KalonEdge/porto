#!/usr/bin/env python3
"""The notes of one version, from its section of CHANGELOG.md.

    python3 scripts/update-notes.py CHANGELOG.md 1.1.0           the notes, as text
    python3 scripts/update-notes.py CHANGELOG.md 1.1.0 --json    the same, as a JSON string

release.sh puts them into update.json's `notes`, which Settings → About shows
before an update is installed, and into the text of the GitHub release.

A section starts at `## 1.1.0` (also `## v1.1.0`, `## [1.1.0]`, and anything
after the version, like a date) and ends at the next `## `. Its `###` headings
and `- ` bullets are kept as they are, one per line, because the app draws each
line on its own: a bullet written across several lines becomes one line. Exits
with an error when the version has no section or the section says nothing.
"""
import json
import re
import sys

HEADING = re.compile(r"^#{3,6}\s+\S")
BULLET = re.compile(r"^\s*[-*]\s+")


def section(changelog, version):
    start = re.compile(r"^##\s+\[?v?" + re.escape(version) + r"\]?(\s.*)?$")
    lines, inside = [], False
    for line in changelog.splitlines():
        if re.match(r"^##\s", line):
            if inside:
                break
            inside = bool(start.match(line.rstrip()))
            continue
        if inside:
            lines.append(line.rstrip())
    return lines


def notes(lines):
    out = []
    for line in lines:
        if not line.strip():
            if out and out[-1] != "":
                out.append("")
        elif HEADING.match(line) or BULLET.match(line) or not out or out[-1] == "" or HEADING.match(out[-1]):
            out.append(line.strip())
        else:
            # The rest of the bullet or paragraph above.
            out[-1] += " " + line.strip()
    while out and out[-1] == "":
        out.pop()
    return "\n".join(out)


def main():
    arguments = [a for a in sys.argv[1:] if a != "--json"]
    if len(arguments) != 2:
        sys.exit("usage: update-notes.py <CHANGELOG.md> <version> [--json]")
    path, version = arguments
    with open(path, encoding="utf-8") as file:
        text = notes(section(file.read(), version))
    if not text:
        sys.exit(f"update-notes.py: {path} has no notes under '## {version}'")
    sys.stdout.write(json.dumps(text, ensure_ascii=False) if "--json" in sys.argv[1:] else text + "\n")


if __name__ == "__main__":
    main()
