#!/usr/bin/env python3
"""Check the installed bundle and run only its synthetic entry point in a private directory."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import select
import stat
import subprocess
import sys
import tempfile

from install_native_app import APP_NAME, EXECUTABLE
from stamp_native_build import REVISION_KEY, SHA, STATE_KEY


def digest(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def check_build_identity(install, home, expected_commit):
    with (install / "Contents" / "Info.plist").open("rb") as file:
        info = plistlib.load(file)
    state = info.get(STATE_KEY)
    commit = info.get(REVISION_KEY)
    assert state in {"clean", "modified", "unknown"}, "bundle has no build identity; rebuild before checking"
    if state == "unknown":
        assert commit is None, "unknown source cannot claim a revision"
    else:
        assert isinstance(commit, str) and SHA.fullmatch(commit), "invalid stamped revision"
    if expected_commit is not None:
        assert state == "clean" and commit == expected_commit, "installed bundle is not the expected clean revision"

    found = subprocess.run(
        [str(install / "Contents" / "MacOS" / EXECUTABLE), "--build-info"],
        env={**os.environ, "HOME": str(home), "CFFIXED_USER_HOME": str(home)},
        check=True, capture_output=True, text=True, timeout=8,
    )
    expected = {"sourceState": state}
    for key, field in [("CFBundleShortVersionString", "version"), ("CFBundleVersion", "bundleBuild"),
                       (REVISION_KEY, "gitCommit")]:
        if info.get(key) is not None:
            expected[field] = info[key]
    assert json.loads(found.stdout) == expected, "running binary disagrees with its installed build identity"
    assert not (home / ".nchu_netguard_instance.lock").exists(), "build-info took the production lease"
    assert not (home / "Library/Application Support/NCHUNetGuard").exists(), "build-info touched production storage"
    print(f"NETGUARD_BUILD_INFO_OK commit={commit or 'unknown'} source={state}")


def check_instance_lease(executable, home):
    command = [str(executable), "--fixture-instance-lease"]

    def environment(profile):
        return {**os.environ, "HOME": str(profile), "CFFIXED_USER_HOME": str(profile),
                "NETGUARD_INSTANCE_FIXTURE_HOME": str(profile)}

    def probe(profile):
        return subprocess.run(command, env=environment(profile), input=b"", capture_output=True, timeout=8)

    owner = subprocess.Popen(command, env=environment(home), stdin=subprocess.PIPE,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        ready, _, _ = select.select([owner.stdout], [], [], 8)
        assert ready, "first instance did not acquire its lease"
        assert owner.stdout.readline().strip() == b"NETGUARD_INSTANCE_FIXTURE_HELD"
        competing = probe(home)
        assert competing.returncode != 0 and competing.stdout.strip() == b"NETGUARD_INSTANCE_FIXTURE_BUSY"

        other_home = home.parent / "other-fixture-home"
        other_home.mkdir(mode=0o700)
        unrelated = probe(other_home)
        assert unrelated.returncode == 0 and unrelated.stdout.strip() == b"NETGUARD_INSTANCE_FIXTURE_HELD"
        assert owner.poll() is None, "an unrelated profile changed the original owner"
    finally:
        # Only this synthetic child is terminated, to simulate an abrupt process exit.
        if owner.poll() is None:
            owner.terminate()
        owner.communicate(timeout=8)

    lock_file = home / ".nchu_netguard_instance.lock"
    assert lock_file.stat().st_size == 0, "lease should contain no user data"
    assert stat.S_IMODE(lock_file.stat().st_mode) == 0o600
    reopened = probe(home)
    assert reopened.returncode == 0 and reopened.stdout.strip() == b"NETGUARD_INSTANCE_FIXTURE_HELD"
    for profile in (home, other_home):
        assert not (profile / "Library/Application Support/NCHUNetGuard").exists(), "production storage touched"
    print("NETGUARD_INSTANCE_LEASE_OK shared-home blocked, different home isolated, abrupt-exit lease released")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True, type=Path)
    parser.add_argument("--expected-commit", help="require this exact clean Git revision")
    args = parser.parse_args()
    app = args.app.resolve(strict=True)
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
        installed_executable = install / "Contents" / "MacOS" / EXECUTABLE
        check_build_identity(install, home, args.expected_commit)
        fixture = subprocess.run(
            [str(installed_executable), "--fixture-smoke"],
            check=True, capture_output=True, text=True, timeout=15,
            env={**os.environ, "HOME": str(home), "CFFIXED_USER_HOME": str(home)},
        )
        assert fixture.stdout.strip() == "NETGUARD_PACKAGED_FIXTURES_OK checks=10", fixture.stdout
        assert not (home / "Library/Application Support/NCHUNetGuard").exists(), "production storage touched"
        print(fixture.stdout.strip())
        check_instance_lease(installed_executable, home)
        prior = install / "previous-bundle.marker"
        prior.write_bytes(b"do not replace")
        denied = subprocess.run(command, capture_output=True, text=True, timeout=20)
        assert denied.returncode != 0 and "existing app or link is untouched" in denied.stderr
        assert prior.read_bytes() == b"do not replace", "existing installation overwritten"
        assert sorted(path.name for path in target.iterdir()) == [APP_NAME], "staging leaked"
    print("Native bundle staged, verified and safely refused reinstall.")


if __name__ == "__main__":
    main()
