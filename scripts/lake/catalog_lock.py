"""The one catalog lock every promotion takes: a Postgres session advisory lock.

system_3 #14737 (#12389's C3-2; R2 c95635 finding 3; security c95641 and c97160).

Promotion used to be serialised by a host `flock` alone
(`$XDG_RUNTIME_DIR/lake-promote.lock`). The keyed promoter runs in a
container, which cannot see that file, so every promotion (`promote()` in
every mode) and the three stop-window verbs (`move`, `move-layers`,
`restore-rows`) also take this lock: one fixed advisory key on the lake
catalog's Postgres. `lake-skeleton.sh` takes the same key from a `psql`
session in the catalog container (`catalog_lock_take`).

Why a session lock on a connection of its own:

* **It fails closed when its holder dies.** Postgres frees a session lock
  when the connection ends, so a killed run cannot leave it held. A lease row
  would need an expiry, and a run longer than the lease would let a second
  run in (security c97160).
* **Not through DuckDB's `postgres` extension.** Its connection cache does not
  keep a lock on the connection that took it (probed on #14737, c97151), so
  this module owns its connection through psycopg.
* **Visible and bounded.** The connection carries
  `application_name = lake-promote-lock`, so a stuck holder shows in
  `pg_stat_activity`, and TCP keepalives, so a holder behind a dead network
  path is freed in minutes (security c97160 condition 4).

Only this module and `lake_promoter.py`'s state-row upsert import psycopg
(condition 3, pinned by `tests/lake_promoter_unit.sh`).
"""

from __future__ import annotations

import time

#: The one key. Its bytes spell "lakeprom" in ASCII; `lake-skeleton.sh`
#: carries the same literal (CATALOG_LOCK_KEY), and the unit test pins both.
LOCK_KEY = 0x6C616B6570726F6D

APPLICATION_NAME = "lake-promote-lock"

#: libpq keepalive settings: first probe after 30 s idle, then every 10 s,
#: given up after 3 misses.
KEEPALIVES = {"keepalives": 1, "keepalives_idle": 30, "keepalives_interval": 10,
              "keepalives_count": 3}
CONNECT_TIMEOUT_S = 10


class LockBusy(RuntimeError):
    """Another promotion or a stop-window verb holds the lock past this run's wait."""


def connect(dsn: str, application_name: str):
    """A psycopg connection with the name and the keepalives set, in autocommit."""
    import psycopg  # the lake image's driver (security c97160); imported here only

    return psycopg.connect(
        dsn, autocommit=True, application_name=application_name,
        connect_timeout=CONNECT_TIMEOUT_S, **KEEPALIVES,
    )


class CatalogLock:
    """Hold `LOCK_KEY` for the life of a `with` block, on a connection of its own.

    `wait_s` 0 tries once (the 5-minute cron skips a busy fire); a positive
    `wait_s` retries every `poll_s` until then, and raises `LockBusy` after.
    Leaving the block closes the connection, which frees the lock even if the
    explicit unlock fails.
    """

    def __init__(self, dsn: str, *, wait_s: float = 0.0, poll_s: float = 2.0,
                 connect=connect, clock=time.monotonic, sleep=time.sleep):
        self._dsn = dsn
        self._wait_s = wait_s
        self._poll_s = poll_s
        self._connect = connect
        self._clock = clock
        self._sleep = sleep
        self._conn = None

    def _try(self) -> bool:
        row = self._conn.execute("SELECT pg_try_advisory_lock(%s)", (LOCK_KEY,)).fetchone()
        return bool(row and row[0])

    def __enter__(self) -> "CatalogLock":
        self._conn = self._connect(self._dsn, APPLICATION_NAME)
        try:
            deadline = self._clock() + self._wait_s
            while not self._try():
                if self._clock() >= deadline:
                    raise LockBusy(
                        f"the catalog lock is held by another promotion or a move verb "
                        f"(waited {self._wait_s:g} s)"
                    )
                self._sleep(self._poll_s)
        except BaseException:
            self._close()
            raise
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        try:
            self._conn.execute("SELECT pg_advisory_unlock(%s)", (LOCK_KEY,))
        except Exception:  # noqa: BLE001 - closing the session frees it regardless
            pass
        finally:
            self._close()

    def _close(self) -> None:
        conn, self._conn = self._conn, None
        if conn is not None:
            try:
                conn.close()
            except Exception:  # noqa: BLE001 - nothing left to free
                pass
