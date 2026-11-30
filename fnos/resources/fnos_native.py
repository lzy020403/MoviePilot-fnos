"""
fnOS helpers for MoviePilot native FPK.

- authorized path checks for LocalStorage (reads TRIM snapshot)
- in-process restart signal for the backend watcher
"""

from __future__ import annotations

import functools
import inspect
import os
import signal
import threading
from pathlib import Path


def restart_backend() -> tuple[bool, str]:
    """Ask the fnOS watcher for one graceful backend restart."""
    pkgvar = os.environ.get("TRIM_PKGVAR") or os.environ.get("MOVIEPILOT_PKGVAR")
    if not pkgvar:
        return False, "TRIM_PKGVAR missing"
    marker = Path(pkgvar) / ".backend-restart"
    try:
        marker.touch(mode=0o600)
    except OSError as exc:
        return False, str(exc)
    threading.Timer(0.5, lambda: os.kill(os.getpid(), signal.SIGTERM)).start()
    return True, ""


def authorized_roots(*, internal: bool = False) -> tuple[Path, ...]:
    filename = os.environ.get("MOVIEPILOT_ALLOWED_PATHS_FILE")
    try:
        raw = (
            Path(filename).read_text(encoding="utf-8")
            if filename
            else os.environ.get("TRIM_DATA_ACCESSIBLE_PATHS", "")
        )
    except OSError:
        raw = ""
    values = raw.strip().split(":")
    if internal:
        values += [
            os.environ.get("CONFIG_DIR", ""),
            os.environ.get("MOVIEPILOT_CONFIG_DIR", ""),
            os.environ.get("TRIM_PKGVAR", ""),
        ]
    roots: list[Path] = []
    for value in values:
        if not value or not Path(value).is_absolute():
            continue
        try:
            root = Path(value).resolve()
        except (OSError, RuntimeError):
            continue
        if root != Path(root.anchor) and root not in roots:
            roots.append(root)
    return tuple(roots)


def path_allowed(value, *, internal: bool = True) -> bool:
    if not value:
        return False
    # No grants published yet → do not hard-block (legacy installs / first boot).
    if not authorized_roots(internal=True) and not authorized_roots(internal=False):
        return True
    try:
        path = Path(value).resolve()
        return any(path == root or root in path.parents for root in authorized_roots(internal=internal))
    except (ValueError, OSError, RuntimeError, TypeError):
        return False


def require_path(value) -> None:
    if not path_allowed(value):
        raise PermissionError(f"请先在飞牛应用设置中授权此目录：{value}")


def local_storage(cls):
    """Wrap LocalStorage ops with fnOS authorized-directory checks."""
    methods = (
        "list",
        "create_folder",
        "get_folder",
        "get_item",
        "get_item_strict",
        "detail",
        "delete",
        "rename",
        "download",
        "upload",
        "copy",
        "move",
        "link",
        "softlink",
        "reflink",
    )
    for name in methods:
        original = getattr(cls, name, None)
        if original is None:
            continue
        signature = inspect.signature(original)

        def wrap(function, sig, operation):
            @functools.wraps(function)
            def guarded(self, *args, **kwargs):
                arguments = sig.bind(self, *args, **kwargs).arguments
                item = arguments.get("fileitem")
                if operation == "list" and item is not None and item.path in ("", "/"):
                    roots = authorized_roots()
                    if roots:
                        return [
                            self._LocalStorage__get_diritem(root)
                            for root in roots
                            if root.is_dir()
                        ]
                if item is not None and getattr(item, "path", None) not in (None, "", "/"):
                    require_path(item.path)
                for key in ("path", "target_file"):
                    if arguments.get(key) is not None:
                        require_path(arguments[key])
                leaf = arguments.get("new_name") or arguments.get("name")
                if leaf:
                    if leaf in (".", "..") or "/" in str(leaf) or "\\" in str(leaf):
                        raise PermissionError("文件名不能包含目录跳转")
                    parent = arguments.get("path") if operation in ("copy", "move", "upload") else Path(item.path)
                    if operation == "rename":
                        parent = Path(parent).parent
                    require_path(Path(parent) / leaf)
                result = function(self, *args, **kwargs)
                if operation == "list" and authorized_roots():
                    return [entry for entry in result if path_allowed(entry.path)]
                return result

            return guarded

        setattr(cls, name, wrap(original, signature, name))
    return cls
