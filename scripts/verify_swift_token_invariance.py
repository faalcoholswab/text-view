#!/usr/bin/env python3
"""Compare HEAD or COMMENT_BASE with App, WatchApp, and Extensions Swift files.

Run with host Python 3, Git, and Docker: python3 scripts/verify_swift_token_invariance.py
This compares tokens and syntax structure, not compilation or source-location changes.
"""

import base64
import json
import os
import re
from pathlib import Path
import stat
import subprocess
import sys


SCOPES = ("App", "WatchApp", "Extensions")


def git(*args, cwd=None):
    return subprocess.check_output(["git", *args], cwd=cwd)


def head_files(root):
    base = os.environ.get("COMMENT_BASE")
    if base is not None and not re.fullmatch(r"[0-9a-fA-F]{40}", base):
        raise ValueError("COMMENT_BASE must be a full commit SHA")
    files = {}
    for entry in git("ls-tree", "-rz", (base or "HEAD") + "^{commit}", "--", *SCOPES, cwd=root).split(b"\0"):
        if not entry:
            continue
        metadata, name = entry.split(b"\t", 1)
        mode, _, oid = metadata.split()
        if name.endswith(b".swift"):
            path = Path(os.fsdecode(name))
            if mode not in (b"100644", b"100755"):
                raise ValueError(f"HEAD:{path}: expected a regular Swift file")
            files[path] = oid.decode("ascii")
    return files


def walk_error(error):
    raise error


def worktree_files(root):
    files = set()
    for scope in SCOPES:
        directory = root / scope
        try:
            mode = directory.lstat().st_mode
        except FileNotFoundError:
            continue
        if not stat.S_ISDIR(mode):
            raise ValueError(f"{scope}: expected a real directory")
        for parent, dirs, names in os.walk(directory, onerror=walk_error):
            for name in dirs + [name for name in names if name.endswith(".swift")]:
                path = Path(parent) / name
                mode = path.lstat().st_mode
                if stat.S_ISDIR(mode):
                    continue
                if not stat.S_ISREG(mode):
                    raise ValueError(f"{path.relative_to(root)}: expected a regular Swift file or directory")
                files.add(path.relative_to(root))
    return files


def verify(root):
    head = head_files(root)
    worktree = worktree_files(root)
    added = worktree - head.keys()
    removed = head.keys() - worktree
    for path in sorted(added):
        print(f"Added Swift file: {path}", file=sys.stderr)
    for path in sorted(removed):
        print(f"Missing Swift file: {path}", file=sys.stderr)
    if added or removed:
        return 1

    pairs = [
        {
            "path": path.as_posix(),
            "head": base64.b64encode(git("cat-file", "blob", head[path], cwd=root)).decode("ascii"),
            "worktree": base64.b64encode((root / path).read_bytes()).decode("ascii"),
        }
        for path in sorted(worktree)
    ]
    scripts = Path(__file__).resolve().parent
    result = subprocess.run(
        [
            "docker", "run", "--rm", "--network", "none", "-i", "-v", f"{scripts}:/scripts:ro",
            "swift:6.0-bookworm", "bash", "-ec",
            'build=$(mktemp -d)\n'
            'host=/usr/lib/swift/host\n'
            'swiftc -I "$host" -L "$host" -Xlinker -rpath -Xlinker "$host" '
            '-o "$build/verify" /scripts/verify_swift_token_invariance.swift\n'
            'exec "$build/verify"',
        ],
        input=json.dumps(pairs).encode("ascii"),
    )
    return result.returncode


def main():
    try:
        root = Path(os.fsdecode(git("rev-parse", "--show-toplevel")).removesuffix("\n"))
        return verify(root)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"Cannot verify Swift tokens: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
