"""The drive's records, as promotion takes and files them (system_3 #14179, D2
of #14089; report 1380, C5.1 to C5.3; security c97265 on #14179).

D1 (#14178, `scripts/lake/drive.sql`) gives a waiting upload a row in Landing,
with the place it will be filed in. Promotion moves that row to its place.
It does so only through two functions the catalog's owner defines,
`drive.take_upload` and `drive.file_upload`, in both modes: the normal-only
cron, which runs as the owner, and the keyed promoter, which runs as
`lake_promoter` and has no privilege on any drive table. The checks therefore
live once, in SQL, beside D1's limits.

What this module keeps:

- **C5.1: bound parameters only.** The upload id and the digest reach
  Postgres as psycopg parameters, never as text in a statement. The functions
  return a state code and an item id, never a name or a destination, so
  nothing from the drive can reach a storage key, a `dataset_id` or a
  sensitivity: the promoter has nothing from the drive to put there.
- **C5.2: fail closed.** Any state but `waiting`, `in_raw`, `none` and
  `filed` is a refusal with its code. A call that raises (no EXECUTE, a lost
  connection) is a refusal too, `drive_unreadable`.
- **C5.3: the lock before the copy.** One transaction per upload on this
  connection: `take_upload` locks the row, then `file_upload` files it, then
  the promoter copies the bytes and writes the catalog row, and only then
  commits. The explorer's Trash write on that row waits for the commit.

Why psycopg, on a connection of its own: DuckDB's postgres extension does not
keep a lock on the connection that took it (c97151, c97153 on #14737), and
it cannot bind a parameter into `postgres_query`. psycopg is the lake image's
driver already (PR 197, security c97160), and security allowed it here
(c97265). The connection is made by `catalog_lock.connect`, which stays the
only importer of psycopg.

Logs name no file, folder or bucket (C6.2): upload ids, item ids, place kinds
and reason codes only.
"""

from __future__ import annotations

import re

APPLICATION_NAME = "lake-promote-drive"

#: take_upload's codes that are not refusals.
PROCEED = frozenset({"none", "waiting", "in_raw", "filed"})
#: The codes on which file_upload is called.
FILE = frozenset({"waiting", "in_raw"})

_REASON_RE = re.compile(r"^drive_limit:([a-z_]{1,64})$")


class DriveRefused(Exception):
    """This upload is not promoted. `reason` is a code, never a name."""

    def __init__(self, reason: str):
        super().__init__(reason)
        self.reason = reason


class InTrash(Exception):
    """The waiting row is in Trash: not promoted, and not a failure."""


def reason_of(exc: BaseException, default: str) -> str:
    """The limit a drive function refused by, from the error's DETAIL
    (`drive.refuse` writes `drive_limit:<code>`), else `default`. Never the
    error's text, which could quote a value."""
    diag = getattr(exc, "diag", None)
    detail = getattr(diag, "message_detail", None) if diag is not None else None
    match = _REASON_RE.match(detail or "")
    return match.group(1) if match else default


class DriveRecords:
    """The two functions, over one psycopg connection with one transaction
    open per upload. `take` opens it; `commit` or `rollback` ends it."""

    #: The placer needs a real drive (and the owner's DSN).
    can_place = True

    def __init__(self, conn):
        self.conn = conn

    @classmethod
    def connect(cls, dsn: str) -> "DriveRecords":
        """Through `catalog_lock.connect`, the one place psycopg is imported
        (security c97160 condition 3): its keepalives and connect timeout,
        named `lake-promote-drive`, and taken out of autocommit so that each
        upload is one transaction."""
        import catalog_lock

        conn = catalog_lock.connect(dsn, APPLICATION_NAME)
        conn.autocommit = False
        return cls(conn)

    def take(self, upload_id: str, sha256: str) -> tuple[str, int | None]:
        """Lock the upload's row and return its state. Raises InTrash or
        DriveRefused, with the transaction rolled back."""
        try:
            row = self.conn.execute("SELECT state, item_id FROM drive.take_upload(%s, %s)",
                                    (upload_id, sha256)).fetchone()
        except Exception as exc:  # noqa: BLE001 - every failure here is one refused upload
            self.rollback()
            raise DriveRefused(reason_of(exc, "drive_unreadable")) from None
        state, item_id = row
        if state == "in_trash":
            self.rollback()
            raise InTrash()
        if state not in PROCEED:
            self.rollback()
            raise DriveRefused(state)
        return state, item_id

    def file(self, upload_id: str, sha256: str) -> tuple[int, str]:
        """File the upload taken by `take`, in the same transaction. Raises
        DriveRefused, with the transaction rolled back."""
        try:
            filed_id, filed_kind = self.conn.execute(
                "SELECT filed_id, filed_kind FROM drive.file_upload(%s, %s)", (upload_id, sha256)
            ).fetchone()
        except Exception as exc:  # noqa: BLE001
            self.rollback()
            raise DriveRefused(reason_of(exc, "drive_write_failed")) from None
        return filed_id, filed_kind

    def commit(self) -> None:
        self.conn.commit()

    def rollback(self) -> None:
        try:
            self.conn.rollback()
        except Exception:  # noqa: BLE001 - a lost connection has nothing open
            pass

    def close(self) -> None:
        try:
            self.conn.close()
        except Exception:  # noqa: BLE001
            pass


class NoDriveRecords:
    """Every upload reads as one with no record. For a dry run, which reads no
    catalog and so checks no destination, and for the suites with no Postgres.
    `promote()` takes it only when it is passed by name: a run that writes and
    is handed no drive at all refuses."""

    can_place = False

    def take(self, upload_id: str, sha256: str) -> tuple[str, None]:
        return "none", None

    def file(self, upload_id: str, sha256: str) -> tuple[None, str]:
        raise AssertionError("a dry run files nothing")

    def commit(self) -> None: ...
    def rollback(self) -> None: ...
    def close(self) -> None: ...
