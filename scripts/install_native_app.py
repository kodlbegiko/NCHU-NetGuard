#!/usr/bin/env python3
"""Install a fresh native build without replacing an existing app."""
import argparse
import ctypes
import errno
import os
from pathlib import Path
import plistlib
import shutil
import sys
import tempfile

APP_NAME = "NCHU-NetGuard.app"
APP_ID = "tw.edu.nchu.netguard"
EXECUTABLE = "NetGuardApp"


def inspect_bundle(path: Path) -> None:
    if path.is_symlink() or not path.is_dir():
        raise ValueError("expected a real app bundle directory")
    for current, directories, files in os.walk(path, followlinks=False):
        for name in directories + files:
            entry = Path(current, name)
            if entry.is_symlink() or not (entry.is_dir() or entry.is_file()):
                raise ValueError("the candidate contains a link or a non-regular item")
    contents = path / "Contents"
    with (contents / "Info.plist").open("rb") as file:
        info = plistlib.load(file)
    if (
        info.get("CFBundleIdentifier") != APP_ID
        or info.get("CFBundleExecutable") != EXECUTABLE
        or info.get("CFBundlePackageType") != "APPL"
    ):
        raise ValueError("unexpected native app bundle identity")
    for executable in (contents / "MacOS" / EXECUTABLE, contents / "Resources" / "netguard-cli"):
        if not executable.is_file() or not os.access(executable, os.X_OK):
            raise ValueError(f"missing executable: {executable.name}")


def publish_exclusive(staging: Path, destination: Path) -> None:
    if sys.platform != "darwin":
        raise OSError("native app installation requires macOS")
    # Darwin renameatx_np with RENAME_EXCL refuses files, directories and links at the destination.
    rename = ctypes.CDLL(None, use_errno=True).renameatx_np
    rename.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    rename.restype = ctypes.c_int
    parent_flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    source_fd = os.open(staging.parent, parent_flags)
    try:
        dest_fd = os.open(destination.parent, parent_flags)
        try:
            if rename(source_fd, os.fsencode(staging.name), dest_fd, os.fsencode(destination.name), 0x00000004) != 0:
                code = ctypes.get_errno()
                raise OSError(code, os.strerror(code), str(destination))
        finally:
            os.close(dest_fd)
    finally:
        os.close(source_fd)


def install(source: Path, directory: Path, publish=publish_exclusive) -> Path:
    inspect_bundle(source)
    source = source.resolve(strict=True)
    resolved_directory = directory.expanduser().resolve()
    if resolved_directory == source or source in resolved_directory.parents:
        raise ValueError("installation directory cannot be inside the candidate")
    resolved_directory.mkdir(parents=True, exist_ok=True)
    destination = resolved_directory / APP_NAME
    if os.path.lexists(destination):
        raise FileExistsError(errno.EEXIST, "existing app or link is untouched; choose another installation folder", str(destination))
    with tempfile.TemporaryDirectory(prefix=".netguard-stage-", dir=resolved_directory) as temp:
        staged = Path(temp, APP_NAME)
        shutil.copytree(source, staged, symlinks=True)
        inspect_bundle(staged)
        publish(staged, destination)
    return destination


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--install-dir", type=Path, required=True)
    args = parser.parse_args()
    if sys.platform != "darwin" or os.geteuid() == 0:
        parser.exit(1, "Install the native app on macOS as your regular user.\n")
    try:
        destination = install(args.app, args.install_dir)
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        parser.exit(1, f"Installation not applied: {error}\n")
    print(f"Installed native app at {destination}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
