#!/usr/bin/env python3
"""Check the installed bundle and run only its synthetic entry point in a private directory."""
import argparse
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from install_native_app import APP_NAME, EXECUTABLE


def digest(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True, type=Path)
    app = parser.parse_args().app.resolve(strict=True)
    installer = Path(__file__).with_name("install_native_app.py")
    with tempfile.TemporaryDirectory(prefix="netguard-ci-install-") as temp:
        target = Path(temp) / "Applications"
        command = [sys.executable, str(installer), "--app", str(app), "--install-dir", str(target)]
        subprocess.run(command, check=True, timeout=20)
        install = target / APP_NAME
        for path in ("Contents/Info.plist", f"Contents/MacOS/{EXECUTABLE}", "Contents/Resources/netguard-cli"):
            assert digest(app / path) == digest(install / path), f"installed bundle mismatch: {path}"
        home = Path(temp) / "fixture-home"
        home.mkdir(mode=0o700)
        fixture = subprocess.run(
            [str(install / "Contents" / "MacOS" / EXECUTABLE), "--fixture-smoke"],
            check=True, capture_output=True, text=True, timeout=15,
            env={**os.environ, "HOME": str(home), "CFFIXED_USER_HOME": str(home)},
        )
        assert fixture.stdout.strip() == "NETGUARD_PACKAGED_FIXTURES_OK checks=10", fixture.stdout
        assert not (home / "Library/Application Support/NCHUNetGuard").exists(), "production storage touched"
        print(fixture.stdout.strip())
        prior = install / "previous-bundle.marker"
        prior.write_bytes(b"do not replace")
        denied = subprocess.run(command, capture_output=True, text=True, timeout=20)
        assert denied.returncode != 0 and "existing app or link is untouched" in denied.stderr
        assert prior.read_bytes() == b"do not replace", "existing installation overwritten"
        assert sorted(path.name for path in target.iterdir()) == [APP_NAME], "staging leaked"
    print("Native bundle staged, verified and safely refused reinstall.")


if __name__ == "__main__":
    main()
