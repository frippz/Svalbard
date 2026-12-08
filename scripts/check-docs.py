#!/usr/bin/env python3
# The Markdown checks of scripts/check: no em dash, as CODING_STANDARDS.md
# says, and every relative link points at a file that exists and, when it
# has an anchor, at a heading in it, so a renamed heading fails the gate.
# External links are not fetched.
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LINK = re.compile(r"\[[^\]]*\]\(([^)\s]+)\)")
HEADING = re.compile(r"^#{1,6}\s+(.*?)\s*#*\s*$")
FENCE = re.compile(r"^\s*(```|~~~)")


def markdown_files():
    out = subprocess.run(
        ["git", "ls-files", "--cached", "--others", "--exclude-standard", "*.md"],
        cwd=ROOT, capture_output=True, text=True, check=True,
    ).stdout
    return [ROOT / f for f in out.splitlines() if (ROOT / f).is_file()]


def prose_lines(path):
    """Lines outside fenced code blocks, with their numbers."""
    in_fence = False
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if FENCE.match(line):
            in_fence = not in_fence
            continue
        if not in_fence:
            yield number, line


def slug(heading):
    """GitHub's anchor for a heading."""
    text = re.sub(r"[`*_]|\[([^\]]*)\]\([^)]*\)", r"\1", heading).strip().lower()
    return re.sub(r"[^\w\- ]", "", text).replace(" ", "-")


anchors = {}


def anchors_of(path):
    if path not in anchors:
        seen = {}
        found = set()
        for _, line in prose_lines(path):
            match = HEADING.match(line)
            if match:
                base = slug(match.group(1))
                count = seen.get(base, 0)
                seen[base] = count + 1
                found.add(base if count == 0 else f"{base}-{count}")
        anchors[path] = found
    return anchors[path]


errors = []
for path in markdown_files():
    rel = path.relative_to(ROOT)
    for number, line in prose_lines(path):
        if "—" in line:
            errors.append(f"{rel}:{number}: em dash; write '-' instead")
        for target in LINK.findall(re.sub(r"`[^`]*`", "", line)):
            if re.match(r"[a-z][a-z0-9+.-]*:", target, re.I):
                continue  # External, mailto and the like.
            file_part, _, anchor = target.partition("#")
            dest = (path.parent / file_part).resolve() if file_part else path
            if not dest.exists():
                errors.append(f"{rel}:{number}: broken link {target}")
            elif anchor and dest.suffix == ".md" and anchor not in anchors_of(dest):
                errors.append(f"{rel}:{number}: no heading for #{anchor} in {target or rel}")

if errors:
    print("\n".join(errors), file=sys.stderr)
    sys.exit(1)
