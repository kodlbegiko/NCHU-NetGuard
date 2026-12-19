#!/usr/bin/env python3
"""Create or verify a private NetGuard SQLite snapshot. Never replaces a file."""
import argparse
from contextlib import closing
import os
from pathlib import Path
import sqlite3
import sys
import tempfile
import time


def read_only(path: Path):
    return sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=1.0)


def checked_schema(database, deadline):
    database.set_progress_handler(lambda: int(time.monotonic() > deadline), 1000)
    checks = database.execute("PRAGMA quick_check;").fetchall()
    if checks != [("ok",)]:
        raise ValueError("SQLite integrity check failed")
    version = database.execute("PRAGMA user_version;").fetchone()[0]
    tables = {
        row[0] for row in database.execute("SELECT name FROM sqlite_master WHERE type = 'table';")
    }
    required = {"traffic_daily", "event_audit"}
    if version >= 3:
        required.add("quota_notification_watermark")
    if version >= 4:
        required.add("legacy_auto_import_block")
    if version < 1 or not required.issubset(tables):
        raise ValueError("file is not a recognizable native NetGuard ledger")
    if version >= 4 and database.execute("SELECT id FROM legacy_auto_import_block LIMIT 2;").fetchall() not in ([], [(1,)]):
        raise ValueError("invalid legacy import policy")
    return version


def verify(path: Path, timeout: float = 10.0) -> int:
    path = path.expanduser()
    if path.is_symlink() or not path.is_file():
        raise ValueError("expected a regular NetGuard SQLite file")
    with closing(read_only(path.resolve(strict=True))) as connection:
        return checked_schema(connection, time.monotonic() + timeout)


def create_snapshot(source: Path, output: Path, timeout: float = 15.0) -> int:
    source = source.expanduser()
    if source.is_symlink() or not source.is_file():
        raise ValueError("source must be a regular NetGuard SQLite file")
    source = source.resolve(strict=True)
    output = output.expanduser()
    folder = output.parent.resolve(strict=True)
    destination = folder / output.name
    if os.path.lexists(destination):
        raise FileExistsError("destination already exists; it was not changed")
    deadline = time.monotonic() + timeout

    def check_time(_status, _remaining, _total):
        if time.monotonic() > deadline:
            raise TimeoutError("SQLite snapshot timed out; no backup was published")

    with tempfile.TemporaryDirectory(prefix=".netguard-backup-", dir=folder) as temp:
        staged = Path(temp) / "snapshot.sqlite"
        with os.fdopen(os.open(staged, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "wb"):
            pass
        with closing(read_only(source)) as original, closing(sqlite3.connect(staged, timeout=1.0)) as copy:
            # Unlike copying just the main SQLite file, this preserves committed WAL data.
            original.backup(copy, pages=128, progress=check_time, sleep=0.05)
            if copy.execute("PRAGMA journal_mode=DELETE;").fetchone()[0].lower() != "delete":
                raise ValueError("backup is not a standalone SQLite file")
        result = verify(staged, max(0.0, deadline - time.monotonic()))
        check_time(0, 0, 0)
        with staged.open("r+b") as file:
            os.fsync(file.fileno())
        # Staging is on the same filesystem. An exclusive link cannot replace a file created
        # while the backup was running. Readers never see a partially copied destination.
        os.link(staged, destination, follow_symlinks=False)
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(dest="operation", required=True)
    snapshot = modes.add_parser("snapshot", help="publish a new private backup")
    snapshot.add_argument("--source", required=True, type=Path)
    snapshot.add_argument("--output", required=True, type=Path)
    inspect = modes.add_parser("verify", help="check an existing NetGuard SQLite backup")
    inspect.add_argument("--file", required=True, type=Path)
    args = parser.parse_args()
    try:
        if args.operation == "snapshot":
            version = create_snapshot(args.source, args.output)
            print(f"Saved private SQLite backup: {args.output} (schema {version}, integrity OK)")
        else:
            version = verify(args.file)
            print(f"Verified NetGuard SQLite schema {version}, integrity OK.")
    except (OSError, ValueError, sqlite3.Error) as error:
        parser.exit(1, f"NetGuard backup did not complete: {error}\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
