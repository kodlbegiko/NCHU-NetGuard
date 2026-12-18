from contextlib import closing
import os
from pathlib import Path
import sqlite3
import stat
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from backup_native_ledger import create_snapshot, verify  # noqa: E402

LEGACY = """
CREATE TABLE traffic_daily (date_key TEXT, scope TEXT, bytes INTEGER);
CREATE TABLE event_audit (id TEXT);
PRAGMA user_version = 2;
"""


class NativeLedgerBackupTests(unittest.TestCase):
    def test_committed_wal_is_included_and_backup_is_private_and_standalone(self):
        with tempfile.TemporaryDirectory() as temp:
            source = Path(temp) / "source ? ledger.sqlite"
            output = Path(temp) / "saved.sqlite"
            with closing(sqlite3.connect(source)) as writer:
                writer.execute("PRAGMA journal_mode=WAL;")
                writer.execute("PRAGMA wal_autocheckpoint=0;")
                writer.executescript(LEGACY)
                writer.execute("INSERT INTO traffic_daily VALUES ('2026-12-17', 'dormWired', 871);")
                writer.commit()
                self.assertGreater(Path(str(source) + "-wal").stat().st_size, 0)
                self.assertEqual(create_snapshot(source, output), 2)
                self.assertEqual(verify(output), 2)
                with closing(sqlite3.connect(output)) as archived:
                    self.assertEqual(archived.execute("SELECT bytes FROM traffic_daily").fetchall(), [(871,)])
                    self.assertEqual(archived.execute("PRAGMA journal_mode").fetchone(), ("delete",))
                self.assertEqual(writer.execute("SELECT COUNT(*) FROM traffic_daily").fetchone(), (1,))
                self.assertEqual(stat.S_IMODE(output.stat().st_mode), 0o600)
                self.assertFalse(Path(str(output) + "-wal").exists())

    def test_v4_backup_keeps_automatic_import_block_and_rejects_missing_policy(self):
        with tempfile.TemporaryDirectory() as temp:
            source = Path(temp) / "v4.sqlite"
            output = Path(temp) / "saved.sqlite"
            with closing(sqlite3.connect(source)) as writer:
                writer.execute("PRAGMA journal_mode=WAL;")
                writer.execute("PRAGMA wal_autocheckpoint=0;")
                writer.executescript(LEGACY + """
                    CREATE TABLE quota_notification_watermark (lane_id TEXT PRIMARY KEY);
                    PRAGMA user_version = 3;
                """)
                self.assertEqual(verify(source), 3)
                writer.execute("PRAGMA user_version = 4;")
                with self.assertRaisesRegex(ValueError, "not a recognizable"):
                    create_snapshot(source, output)
                self.assertFalse(output.exists())

                writer.executescript("""
                    CREATE TABLE legacy_auto_import_block (id INTEGER PRIMARY KEY CHECK(id = 1));
                    INSERT INTO legacy_auto_import_block VALUES (1);
                """)
                self.assertGreater(Path(str(source) + "-wal").stat().st_size, 0)
                self.assertEqual(create_snapshot(source, output), 4)
                self.assertEqual(verify(output), 4)
                with closing(sqlite3.connect(output)) as archived:
                    self.assertEqual(archived.execute("SELECT id FROM legacy_auto_import_block").fetchall(), [(1,)])

    def test_refuses_existing_target_and_non_netguard_database(self):
        with tempfile.TemporaryDirectory() as temp:
            source = Path(temp) / "fixture.sqlite"
            output = Path(temp) / "saved.sqlite"
            with closing(sqlite3.connect(source)) as fixture:
                fixture.executescript("CREATE TABLE unrelated (id TEXT);")
            output.write_bytes(b"original")
            with self.assertRaises(FileExistsError):
                create_snapshot(source, output)
            self.assertEqual(output.read_bytes(), b"original")
            other = Path(temp) / "other.sqlite"
            with self.assertRaises(ValueError):
                create_snapshot(source, other)
            self.assertFalse(other.exists())

    def test_destination_created_while_publishing_is_not_overwritten(self):
        with tempfile.TemporaryDirectory() as temp:
            source = Path(temp) / "source.sqlite"
            output = Path(temp) / "saved.sqlite"
            with closing(sqlite3.connect(source)) as fixture:
                fixture.executescript(LEGACY)
            link = os.link

            def collision(staged, destination, **options):
                destination.write_bytes(b"other writer")
                link(staged, destination, **options)

            with patch("backup_native_ledger.os.link", side_effect=collision):
                with self.assertRaises(FileExistsError):
                    create_snapshot(source, output)
            self.assertEqual(output.read_bytes(), b"other writer")
            self.assertEqual(sorted(p.name for p in Path(temp).iterdir()), ["saved.sqlite", "source.sqlite"])
