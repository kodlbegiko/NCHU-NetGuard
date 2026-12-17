import errno
import os
from pathlib import Path
import plistlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from install_native_app import APP_ID, APP_NAME, EXECUTABLE, install  # noqa: E402


def fixture(parent: Path) -> Path:
    bundle = parent / APP_NAME
    (bundle / "Contents/MacOS").mkdir(parents=True)
    (bundle / "Contents/Resources").mkdir()
    with (bundle / "Contents/Info.plist").open("wb") as stream:
        plistlib.dump({
            "CFBundleIdentifier": APP_ID, "CFBundleExecutable": EXECUTABLE,
            "CFBundlePackageType": "APPL"
        }, stream)
    for item in (bundle / "Contents/MacOS" / EXECUTABLE, bundle / "Contents/Resources/netguard-cli"):
        item.write_bytes(b"fixture")
        item.chmod(0o700)
    return bundle


class NativeInstallTests(unittest.TestCase):
    def test_stages_valid_bundle_and_refuses_replacement(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            args = (fixture(root), root / "Applications")
            # Native exclusive publication on CI macOS; fixture-only rename on Linux.
            publisher = {} if sys.platform == "darwin" else {"publish": os.rename}
            app = install(*args, **publisher)
            self.assertEqual((app / "Contents/MacOS" / EXECUTABLE).read_bytes(), b"fixture")
            sentinel = app / "previous-build"
            sentinel.write_bytes(b"keep")
            with self.assertRaises(FileExistsError):
                install(*args, **publisher)
            self.assertEqual(sentinel.read_bytes(), b"keep")

    def test_publication_failure_preserves_other_candidate_and_cleans_staging(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            source = fixture(root)
            folder = root / "Applications"

            def failed_publish(stage, destination):
                self.assertTrue(stage.is_dir())
                destination.mkdir()
                (destination / "other").write_bytes(b"keep")
                raise FileExistsError(errno.EEXIST, "destination already created")

            with self.assertRaises(FileExistsError):
                install(source, folder, publish=failed_publish)
            self.assertEqual((folder / APP_NAME / "other").read_bytes(), b"keep")
            self.assertEqual(list(folder.iterdir()), [folder / APP_NAME])

    def test_invalid_candidate_leaves_destination_uncreated_and_refuses_links(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            source = fixture(root)
            (source / "Contents" / "external").symlink_to(root)
            target = root / "Applications"
            with self.assertRaises(ValueError):
                install(source, target, publish=os.rename)
            self.assertFalse(target.exists())
            (source / "Contents" / "external").unlink()
            target.mkdir()
            (target / APP_NAME).symlink_to(target / "absent")
            with self.assertRaises(FileExistsError):
                install(source, target, publish=os.rename)
            self.assertTrue((target / APP_NAME).is_symlink())
