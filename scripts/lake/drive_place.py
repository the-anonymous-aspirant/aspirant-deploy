"""Give every stored Raw file with no drive place its place, once (system_3
#14179, D2 of #14089; c90467 item 2; §3.199 Decisions 4 and 8; security
c97265 ruling 1).

Raw already holds files catalogued before the drive, and an upload made
before the drive is promoted with no record. Nothing else gives them a drive
row, and Browse lists the drive, so without this step Raw would look empty.

The rules:

- **Where.** At the file's `asset_inventory.source_path`, in Raw: §3.199
  Decision 8 makes Raw today's Browse tree, and Decision 4 keeps an old
  `/browse/<path>` link landing at `/browse/raw/<the same path>`. An upload's
  path is its file name, so it lands at Raw's root (acceptance 2). A file
  catalogued under several paths takes the earliest by `ingested_at`.
- **What is skipped.** A derived path (a segment starting with "."), as
  Browse skips it. A digest already in the ledger or with any drive row. A
  digest a staged manifest still claims: its upload is promotion's to file,
  and placing it first would pre-empt a crash recovery or a `high` upload
  waiting for the key (plan review c97266 Q1).
- **Names.** `drive.name_ok` and `drive.name_key`, called on the server with
  bound values, so nothing here mirrors the drive's name rules. A segment the
  drive refuses, or a folder's name already held by a file, puts the file at
  Raw's root named by its digest's first 12 hex characters. A name already
  taken takes " (2)", " (3)" and so on, in `ingested_at` order, then digest.
- **Once.** Each file's folders, its row, its `drive.events` row and its
  `drive.placed_files` row commit in one transaction. The ledger row stays
  when D3 later removes the item, so a removed file is never placed again
  (C5.3). A refusal rolls back that file alone and is counted by its code.

Run by the owner only, after the promote loop, in the normal-only cron's run:
inside `promote()`'s catalog lock and the cron's host `flock`. At most
`PER_RUN` files a run, so a first run over a large Raw cannot hold the lock
for long; the rest follow on the next runs.
"""

from __future__ import annotations

from drive_records import reason_of

PER_RUN = 500
SUBJECT = "lake-placer"


def unplaced(store, conn, staged: set[str]) -> list[tuple[str, str]]:
    """(digest, path) for each catalogued file to place, in placing order."""
    rows = store.con.execute(
        "SELECT sha256, arg_min(source_path, ingested_at), min(ingested_at) "
        "FROM asset_inventory GROUP BY sha256 ORDER BY 3, 1"
    ).fetchall()
    with conn.cursor() as cur:
        done = {r[0] for r in cur.execute("SELECT sha256 FROM drive.placed_files").fetchall()}
        done |= {r[0] for r in cur.execute(
            "SELECT sha256 FROM drive.items WHERE sha256 IS NOT NULL").fetchall()}
    conn.commit()
    todo = []
    for digest, path, _at in rows:
        if digest in done or digest in staged:
            continue
        segments = [s for s in (path or "").split("/") if s]
        if any(s.startswith(".") for s in segments):
            continue
        todo.append((digest, path or ""))
    return todo


def _one(cur, sql: str, params: tuple):
    row = cur.execute(sql, params).fetchone()
    return row[0] if row else None


def _held(cur, raw: int, parent: int | None, name: str):
    """(id, kind) of what holds `name` at the place, or None."""
    return cur.execute(
        "SELECT id, kind FROM drive.items WHERE bucket_id = %s "
        "AND coalesce(parent_id, 0) = coalesce(%s::bigint, 0) "
        "AND name_key = drive.name_key(%s) AND trashed_at IS NULL",
        (raw, parent, name),
    ).fetchone()


def _free(cur, raw: int, parent: int | None, base: str) -> str | None:
    if _held(cur, raw, parent, base) is None:
        return base
    stem, dot, ext = base.rpartition(".")
    if not dot or not stem:
        stem, ext = base, ""
    for n in range(2, 10_000):
        candidate = f"{stem} ({n}).{ext}" if ext else f"{stem} ({n})"
        if not _one(cur, "SELECT drive.name_ok(%s)", (candidate,)):
            return None
        if _held(cur, raw, parent, candidate) is None:
            return candidate
    return None


def place_one(conn, raw: int, digest: str, path: str) -> int:
    """Place one file, in one transaction. Returns its item id."""
    with conn.cursor() as cur:
        segments = [s for s in path.split("/") if s]
        parent, name = None, None
        if segments and all(_one(cur, "SELECT drive.name_ok(%s)", (s,)) for s in segments):
            # Walk the path before making anything: a folder name held by a
            # file sends the file to Raw's root, and leaves no empty folder
            # behind (nothing in Raw is ever deleted).
            existing, blocked = None, False
            folders = segments[:-1]
            depth = 0
            for depth, folder in enumerate(folders):
                held = _held(cur, raw, existing, folder)
                if held is None:
                    break
                if held[1] != "folder":
                    blocked = True
                    break
                existing = held[0]
            else:
                depth = len(folders)
            if not blocked and folders[depth:]:
                # New folders hold nothing yet, so the file's own name is free.
                parent = existing
                for folder in folders[depth:]:
                    parent = _one(cur, "INSERT INTO drive.items (kind, bucket_id, bucket_kind, parent_id, name) "
                                       "VALUES ('folder', %s, 'raw', %s, %s) RETURNING id", (raw, parent, folder))
                name = segments[-1]
            elif not blocked:
                parent = existing
                name = _free(cur, raw, parent, segments[-1])
        if name is None:
            parent = None
            name = _free(cur, raw, None, digest[:12])
        item = _one(cur, "INSERT INTO drive.items (kind, bucket_id, bucket_kind, parent_id, name, sha256) "
                         "VALUES ('file', %s, 'raw', %s, %s, %s) RETURNING id", (raw, parent, name, digest))
        cur.execute("INSERT INTO drive.placed_files (sha256, item_id, how) VALUES (%s, %s, 'placed')",
                    (digest, item))
        cur.execute("INSERT INTO drive.events (subject, action, outcome, place_kind, item_ids) "
                    "VALUES (%s, 'place', 'ok', 'raw', ARRAY[%s::bigint])", (SUBJECT, item))
    conn.commit()
    return item


def place(store, drive, staged: set[str], *, per_run: int = PER_RUN) -> dict:
    """Place up to `per_run` unplaced files. Returns the counts and refusals."""
    conn = drive.conn
    result = {"placed": 0, "left": 0, "failed": []}
    try:
        raw = _one(conn.cursor(), "SELECT id FROM drive.buckets WHERE kind = 'raw'", ())
        todo = unplaced(store, conn, staged)
    except Exception as exc:  # noqa: BLE001 - the placer never fails the promotion run
        drive.rollback()
        result["failed"].append({"sha256": None, "reason": reason_of(exc, "placer_unreadable")})
        return result
    result["left"] = max(0, len(todo) - per_run)
    for digest, path in todo[:per_run]:
        try:
            place_one(conn, raw, digest, path)
            result["placed"] += 1
        except Exception as exc:  # noqa: BLE001 - one file, not the run
            drive.rollback()
            result["failed"].append({"sha256": digest, "reason": reason_of(exc, "place_failed")})
    return result
