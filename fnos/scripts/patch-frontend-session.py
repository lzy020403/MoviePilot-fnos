#!/usr/bin/env python3
"""Patch V3 frontend: after site auth / soft reset, refresh fnOS SSO instead of login redirect."""
from __future__ import annotations

import re
import sys
from pathlib import Path

RESET = re.compile(
    r"function (\w+)\((\w+)=!1\)\{[^{}]{0,400}?"
    r"\2\?(\w+)\.logout\(\):\3\.resetSession\(\),"
    r"\w+\.reset\(\),\w+\.push\(\"/login\"\)\}"
)
MARKER = "/* fnos-session-refresh */"
GUARD = re.compile(
    re.escape(MARKER)
    + r"if\(!\w+&&window\.MoviePilotFnos\?\.refreshSession\)"
    + r"\{window\.MoviePilotFnos\.refreshSession\(\);return\}"
)


def patch(public: Path) -> None:
    assets = public / "assets"
    if not assets.is_dir():
        print(f"no assets dir: {assets}", file=sys.stderr)
        return
    matches = []
    for path in assets.glob("default-*.js"):
        text = path.read_text(encoding="utf-8")
        text = GUARD.sub("", text)
        for match in RESET.finditer(text):
            matches.append((path, text, match))
    if not matches:
        print("frontend session reset target not found (ok if bundle shape changed)", file=sys.stderr)
        return
    if len(matches) != 1:
        raise RuntimeError(f"Frontend session reset target changed: {len(matches)} matches")
    path, text, match = matches[0]
    argument = match.group(2)
    guard = (
        f"{MARKER}if(!{argument}&&window.MoviePilotFnos?.refreshSession)"
        "{window.MoviePilotFnos.refreshSession();return}"
    )
    start = text.index("{", match.start()) + 1
    path.write_text(text[:start] + guard + text[start:], encoding="utf-8", newline="\n")
    print(f"patched session refresh in {path.name}")


if __name__ == "__main__":
    patch(Path(sys.argv[1]))
