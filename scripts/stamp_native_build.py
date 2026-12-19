#!/usr/bin/env python3
"""Identify the source checkout in a built app; this is not code signing."""
import argparse
import json
from pathlib import Path
import plistlib
import re
import subprocess
import sys

REVISION_KEY = "NetGuardBuildRevision"
STATE_KEY = "NetGuardBuildSourceState"
SHA = re.compile(r"(?:[0-9a-f]{40}|[0-9a-f]{64})\Z")


def source_identity(repo: Path) -> dict:
    root = repo.resolve()
    unknown = {"commit": None, "state": "unknown"}

    def git(*args):
        return subprocess.run(
            ["git", "-c", "core.fsmonitor=false", "-C", str(root), *args],
            check=True, capture_output=True, text=True, timeout=10,
        ).stdout.strip()

    try:
        if Path(git("rev-parse", "--show-toplevel")).resolve() != root:
            return unknown
        head = git("rev-parse", "--verify", "HEAD")
        if not SHA.fullmatch(head):
            return unknown
        dirty = bool(git("status", "--porcelain=v1", "--untracked-files=normal"))
        return {"commit": head, "state": "modified" if dirty else "clean"}
    except (OSError, subprocess.SubprocessError):
        # Building from a source archive still works; never assign it a guessed revision.
        return unknown


def stamp_plist(repo: Path, before: dict, template: Path, output: Path) -> None:
    actual = source_identity(repo)
    if before != actual:
        raise ValueError("source revision or working tree status changed during build; build again")
    with template.open("rb") as file:
        info = plistlib.load(file)
    info.pop(REVISION_KEY, None)
    if actual["commit"] is not None:
        info[REVISION_KEY] = actual["commit"]
    info[STATE_KEY] = actual["state"]
    with output.open("wb") as file:
        plistlib.dump(info, file, sort_keys=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(dest="mode", required=True)
    capture = modes.add_parser("capture", help="capture source identity before compiling")
    capture.add_argument("--repo", required=True, type=Path)
    write = modes.add_parser("write", help="render a candidate plist after compiling")
    write.add_argument("--repo", required=True, type=Path)
    write.add_argument("--before", required=True)
    write.add_argument("--template", required=True, type=Path)
    write.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    try:
        if args.mode == "capture":
            print(json.dumps(source_identity(args.repo), sort_keys=True, separators=(",", ":")))
        else:
            stamp_plist(args.repo, json.loads(args.before), args.template, args.output)
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        print(f"Could not stamp NetGuard build: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
