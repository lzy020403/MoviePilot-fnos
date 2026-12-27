#!/usr/bin/env python3
"""Patch V3 frontend: non-admin home opens 探索 (/discover) instead of 更多 (/apps)."""
from __future__ import annotations

import re
import sys
from pathlib import Path

# Upstream: return userStore.superUser ? '/dashboard' : '/apps'
# Minified: e.superUser?"/dashboard":"/apps"
HOME = re.compile(r'(\.superUser\?"/dashboard":)"/apps"')
MARKER = "/* fnos-home-discover */"


def patch(public: Path) -> None:
    assets = public / "assets"
    if not assets.is_dir():
        print(f"no assets dir: {assets}", file=sys.stderr)
        return
    patched = 0
    for path in sorted(assets.glob("main-*.js")):
        text = path.read_text(encoding="utf-8")
        if MARKER in text:
            print(f"already patched: {path.name}")
            patched += 1
            continue
        new_text, n = HOME.subn(rf'\1"/discover"{MARKER}', text, count=1)
        if n != 1:
            continue
        path.write_text(new_text, encoding="utf-8", newline="\n")
        print(f"patched home redirect in {path.name}")
        patched += 1
    if not patched:
        print(
            "frontend home redirect target not found (ok if bundle shape changed)",
            file=sys.stderr,
        )


if __name__ == "__main__":
    patch(Path(sys.argv[1]))
