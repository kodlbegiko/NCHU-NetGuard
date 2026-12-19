from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from check_native_install import check_build_identity  # noqa: E402
from stamp_native_build import REVISION_KEY, STATE_KEY, source_identity, stamp_plist  # noqa: E402


class NativeBuildStampTests(unittest.TestCase):
    def git(self, root, *args):
        return subprocess.run(
            ["git", "-c", "user.name=NetGuard Fixture", "-c", "user.email=fixture@example.invalid",
             "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
             "-C", str(root), *args],
            check=True, capture_output=True, text=True,
        ).stdout.strip()

    def seed(self, root):
        self.git(root, "init", "--quiet")
        (root / "source.swift").write_text("first fixture\n")
        self.git(root, "add", "source.swift")
        self.git(root, "commit", "--quiet", "-m", "first fixture")
        return self.git(root, "rev-parse", "HEAD")

    def test_clean_dirty_and_source_archive_distinguish_build_provenance(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            repo = root / "checkout"
            repo.mkdir()
            commit = self.seed(repo)
            template = root / "template.plist"
            template.write_bytes(plistlib.dumps({"CFBundleVersion": "450", "CFBundleShortVersionString": "4.5.0"}))
            output = root / "stamped.plist"

            clean = source_identity(repo)
            self.assertEqual(clean, {"commit": commit, "state": "clean"})
            stamp_plist(repo, clean, template, output)
            info = plistlib.loads(output.read_bytes())
            self.assertEqual(info[REVISION_KEY], commit)
            self.assertEqual(info[STATE_KEY], "clean")
            self.assertEqual(info["CFBundleVersion"], "450")

            (repo / "source.swift").write_text("uncommitted fixture\n")
            dirty = source_identity(repo)
            self.assertEqual(dirty, {"commit": commit, "state": "modified"})
            stamp_plist(repo, dirty, template, output)
            self.assertEqual(plistlib.loads(output.read_bytes())[STATE_KEY], "modified")

            archive = repo / "extracted-source"
            archive.mkdir()
            unknown = source_identity(archive)
            self.assertEqual(unknown, {"commit": None, "state": "unknown"})
            stamp_plist(archive, unknown, template, output)
            info = plistlib.loads(output.read_bytes())
            self.assertEqual(info[STATE_KEY], "unknown")
            self.assertNotIn(REVISION_KEY, info)

    def test_refuses_to_stamp_if_checkout_changed_during_compile(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.seed(root)
            before = source_identity(root)
            (root / "source.swift").write_text("second fixture\n")
            self.git(root, "add", "source.swift")
            self.git(root, "commit", "--quiet", "-m", "second fixture")
            output = root / "previous.plist"
            output.write_bytes(b"existing fixture")
            with self.assertRaisesRegex(ValueError, "changed during build"):
                stamp_plist(root, before, root / "unused.plist", output)
            self.assertEqual(output.read_bytes(), b"existing fixture")

    def test_checks_installed_exact_clean_revision_before_running_the_binary(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            candidate = root / "fixture.app"
            (candidate / "Contents").mkdir(parents=True)
            (candidate / "Contents/Info.plist").write_bytes(plistlib.dumps({
                STATE_KEY: "modified",
                REVISION_KEY: "a" * 40,
            }))
            with patch("check_native_install.subprocess.run") as run:
                with self.assertRaisesRegex(AssertionError, "expected clean revision"):
                    check_build_identity(candidate, root, "a" * 40)
                run.assert_not_called()


if __name__ == "__main__":
    unittest.main()
