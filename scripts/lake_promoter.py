#!/usr/bin/env python3
"""The keyed upload promoter: holds the lake KEK and promotes `high` uploads every 5 minutes.

system_3 #14737 (#12389's C3-2), under security's c76709 on #12234 and
c95641, c95659 and c97160 on #12389 and #14737. The operator's ask (c75905 on
#11558): "You enter the key once after each restart of the cell, and a service
promotes everything staged within about 5 minutes, medical included."

  lake_promoter.py serve    the service's command: the key intake and the loop
  lake_promoter.py accept   the key on stdin, at most 65 bytes, handed to serve;
                            lake-key-load's deliver end (`docker exec -i`)
  lake_promoter.py state    prints "awaiting_key" or "loaded <4 hex>"

The `normal` uploads are the 5-minute cron's (`promote --normal-only`, #12233);
this program takes only the `high` ones (`promote_keyed`, high only).

The rules:

* **One key source, the socket.** The intake is the Gmail holder's
  (`scripts/kek/key_holder.py`): `serve` refuses to start, naming the source
  and never its value, when any `LAKE_KEK*` variable other than the
  fingerprint and the version is set or `/run/secrets/lake_kek` exists, and
  when `LAKE_KEK_FINGERPRINT` is missing. The key is held in an `mlock`ed
  buffer. A second key replaces the first only if it is the same key.
* **The key stays in this process.** Each run decodes it into a `bytearray`,
  calls `promote_keyed` with the required fingerprint, and zeroes the array
  when the run ends. No child process, no fd, no file.
* **With no key, nothing is promoted.** A run then lists the landing uploads
  and reads their manifests, to count the `high` ones waiting, and promotes
  nothing. There is no fallback source.
* **Each run is fresh:** a new S3 client and a new DuckDB connection, closed at
  its end, under the one catalog lock (`scripts/lake/catalog_lock.py`).
* **Each run writes `lake_promoter_state`** (#14736): whether a key is loaded,
  its 4-hex prefix, the run's time, its outcome as one word, and the `high`
  uploads waiting. `last_outcome` is one word by the table's CHECK, so no
  error text can reach the explorer's read of it.
* **Logs** carry counts, upload ids and exception class names only. A failed
  upload is its id and its error's class. A top-level handler and both
  excepthooks print the class only. `faulthandler` stays off. boto's loggers
  stay at WARNING. Never more than the fingerprint's first 4 hex characters.

The environment (set by the `lake-promoter` service, #14738): `LAKE_CATALOG_DSN`
and `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` are the promoter's own role
and Garage key (#14736), never the runner's; the bucket names and
`LAKE_S3_ENDPOINT` / `LAKE_S3_REGION` as for the other runners;
`LAKE_PROMOTER_SOCKET_DIR` (the 0700 tmpfs); `LAKE_SPOOL_DIR`.
"""

from __future__ import annotations

import argparse
import faulthandler
import logging
import os
import re
import signal
import sys
import threading
from datetime import datetime, timezone

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(_HERE, "kek"))
sys.path.insert(0, os.path.join(_HERE, "lake"))
sys.path.insert(0, _HERE)

import key_holder  # noqa: E402

DEFAULT_SOCKET_DIR = "/run/lake-promoter"
INTERVAL_S = 300.0
#: How long a keyed run waits for the catalog lock before skipping its turn.
#: Less than the interval, so a busy lock never stacks runs.
LOCK_WAIT_S = 240.0
STATE_APPLICATION_NAME = "lake-promoter-state"

#: `lake_promoter_state.last_outcome`'s CHECK (#14736): one word, no digits.
_OUTCOME_RE = re.compile(r"^[A-Za-z_]{1,64}$")
_NOT_A_WORD = re.compile(r"[^A-Za-z_]")

QUIET_LOGGERS = ("boto3", "botocore", "s3transfer", "urllib3", "psycopg")


# --- logging --------------------------------------------------------------------


def log(message: str) -> None:
    stamp = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    print(f"{stamp} lake promoter: {message}", flush=True)


def quiet_libraries() -> None:
    """No request dumps: the libraries' own loggers stay at WARNING or above."""
    for name in QUIET_LOGGERS:
        logging.getLogger(name).setLevel(logging.WARNING)


def outcome_word(name: str) -> str:
    """An outcome as `last_outcome` can hold it: letters and `_` only, at most 64."""
    word = _NOT_A_WORD.sub("", name)[:64]
    return word if _OUTCOME_RE.match(word) else "error"


# --- the state row --------------------------------------------------------------


STATE_SQL = (
    "INSERT INTO public.lake_promoter_state"
    " (id, key_loaded, fingerprint_prefix, last_run_at, last_outcome, high_waiting, updated_at)"
    " VALUES (true, %s, %s, %s, %s, %s, now())"
    " ON CONFLICT (id) DO UPDATE SET key_loaded = EXCLUDED.key_loaded,"
    " fingerprint_prefix = EXCLUDED.fingerprint_prefix, last_run_at = EXCLUDED.last_run_at,"
    " last_outcome = EXCLUDED.last_outcome, high_waiting = EXCLUDED.high_waiting,"
    " updated_at = EXCLUDED.updated_at"
)


def write_state_row(dsn: str, *, key_loaded: bool, prefix: str, run_at: datetime,
                    outcome: str, high_waiting: int | None, connect=None) -> None:
    """Upsert the one state row through the promoter's own role (#14736)."""
    if connect is None:
        import catalog_lock

        connect = catalog_lock.connect
    conn = connect(dsn, STATE_APPLICATION_NAME)
    try:
        conn.execute(STATE_SQL, (key_loaded, prefix or None, run_at, outcome_word(outcome),
                                 high_waiting))
    finally:
        conn.close()


# --- one run --------------------------------------------------------------------


class Promoter:
    """Runs every `interval_s`, and at once when a key is loaded."""

    def __init__(self, key: key_holder.LockedKey, loaded: threading.Event, *,
                 env=None, interval_s: float = INTERVAL_S, deps=None, clock=None):
        self.key = key
        self.loaded = loaded
        self.env = os.environ if env is None else env
        self.interval_s = interval_s
        self.deps = deps if deps is not None else RealDeps(self.env)
        self.clock = clock or (lambda: datetime.now(timezone.utc))
        self.stopping = threading.Event()

    def run_once(self) -> str:
        """One run. Returns its outcome word; never raises."""
        now = self.clock()
        outcome, waiting = "error", None
        try:
            s3 = self.deps.s3_client()
            if self.key.loaded:
                outcome = self._keyed(s3, now)
            else:
                outcome = "no_key"
            waiting = self._count_waiting(s3)
            if outcome == "no_key":
                log(f"no key loaded since the start; {waiting} high upload(s) wait;"
                    " nothing promoted. Run lake-key-load to load it.")
        except Exception as exc:  # noqa: BLE001 - one run never takes the loop down
            outcome = outcome_word(type(exc).__name__)
            log(f"the run stopped on a {type(exc).__name__}")
        try:
            self.deps.write_state(key_loaded=self.key.loaded, prefix=self.key.prefix,
                                  run_at=now, outcome=outcome, high_waiting=waiting)
        except Exception as exc:  # noqa: BLE001 - the state row is a signal, not the run
            log(f"the state row was not written ({type(exc).__name__})")
        return outcome

    def _count_waiting(self, s3) -> int:
        waiting, unreadable = self.deps.count_high_waiting(s3)
        for upload_id in unreadable:
            log(f"upload {upload_id}: its manifest cannot be read (ManifestError); not counted")
        return waiting

    def _keyed(self, s3, now: datetime) -> str:
        import catalog_lock

        with self.key.lock:
            kek = self.key.key_bytes()
        con = drive = None
        try:
            con = self.deps.lake_connection()
            # The drive's records (system_3 #14179): this role files its own
            # upload through drive.take_upload and drive.file_upload, and
            # touches no drive table (security c97265).
            drive = self.deps.drive_records()
            try:
                summary = self.deps.promote_keyed(
                    s3=s3, store=self.deps.store(con), kek=kek,
                    expected_fingerprint=key_holder.expected_fingerprint(self.env),
                    catalog_lock=self.deps.catalog_lock(), now=now, drive=drive,
                )
            except catalog_lock.LockBusy:
                log("the catalog lock is held by another promotion or a move verb;"
                    " this run is skipped")
                return "lock_busy"
        finally:
            kek[:] = b"\x00" * len(kek)
            if drive is not None:
                drive.close()
            if con is not None:
                try:
                    con.close()
                except Exception:  # noqa: BLE001 - the connection is dropped either way
                    pass
        report(summary)
        return {"success": "ok", "partial": "partial"}.get(summary["status"], summary["status"])

    def serve(self) -> None:
        while not self.stopping.is_set():
            self.run_once()
            if self.loaded.wait(timeout=self.interval_s):
                self.loaded.clear()


def report(summary: dict) -> None:
    """One line of counts, then one line per failed upload: its id and its class."""
    run = f"run {summary['run_id']}" if summary.get("ledger_row") else "no ledger row"
    log(f"{summary['status']}; {summary['uploads_seen']} staged, {summary['written_high']} promoted,"
        f" {summary['skipped']} duplicates cleaned, {summary['left_for_normal_run']} left for the"
        f" normal run, {summary.get('in_trash', 0)} in Trash, {len(summary['failed'])} failed; {run}")
    for failure in summary["failed"]:
        reason = f" {failure['reason']}" if failure.get("reason") else ""
        log(f"  failed {failure['upload_id']}: {failure['error_class']}{reason}")


class RealDeps:
    """The real S3, catalog and promotion calls, made fresh for each run."""

    def __init__(self, env):
        self.env = env

    def _buckets(self) -> dict:
        import layout

        return layout.buckets_from_env(self.env)

    def s3_client(self):
        import boto3

        return boto3.client(
            "s3", endpoint_url=f"http://{self.env['LAKE_S3_ENDPOINT']}",
            aws_access_key_id=self.env["AWS_ACCESS_KEY_ID"],
            aws_secret_access_key=self.env["AWS_SECRET_ACCESS_KEY"],
            region_name=self.env["LAKE_S3_REGION"],
        )

    def lake_connection(self):
        import lake_promote_staging

        return lake_promote_staging._connect_lake(
            self._buckets()["staging"], self.env["LAKE_S3_ENDPOINT"],
            self.env["LAKE_S3_REGION"], self.env["LAKE_CATALOG_DSN"],
        )

    def store(self, con):
        from lake_ingest import DuckDBCatalogStore

        return DuckDBCatalogStore(con)

    def drive_records(self):
        from drive_records import DriveRecords

        return DriveRecords.connect(self.env["LAKE_CATALOG_DSN"])

    def catalog_lock(self):
        import catalog_lock

        return catalog_lock.CatalogLock(self.env["LAKE_CATALOG_DSN"], wait_s=LOCK_WAIT_S)

    def promote_keyed(self, **kwargs) -> dict:
        import lake_promote_staging

        buckets = self._buckets()
        return lake_promote_staging.promote_keyed(
            landing_bucket=buckets["landing"], bucket=buckets["raw"],
            spool_dir=self.env.get("LAKE_SPOOL_DIR", "/scratch-spool"),
            kek_version=int(self.env.get("LAKE_KEK_VERSION", "1")), **kwargs,
        )

    def count_high_waiting(self, s3) -> tuple[int, list[str]]:
        import lake_promote_staging

        return lake_promote_staging.count_high_waiting(s3, self._buckets()["landing"])

    def write_state(self, **kwargs) -> None:
        write_state_row(self.env["LAKE_CATALOG_DSN"], **kwargs)


# --- the commands ---------------------------------------------------------------


def socket_dir(env=None) -> str:
    env = os.environ if env is None else env
    return env.get("LAKE_PROMOTER_SOCKET_DIR", DEFAULT_SOCKET_DIR)


def cmd_serve(env=None, *, listener_cls=key_holder.KeyListener, promoter_cls=Promoter) -> int:
    env = os.environ if env is None else env
    key_holder.install_excepthooks(log)
    faulthandler.disable()
    quiet_libraries()
    try:
        key_holder.check_startup(env)
    except key_holder.HolderError as exc:
        log(f"refusing to start: {exc}")
        return 2
    key = key_holder.LockedKey()
    loaded = threading.Event()
    listener = listener_cls(socket_dir(env), key, loaded, log=log, env=env)
    promoter = promoter_cls(key, loaded, env=env)

    def _on_term(signum, frame):
        promoter.stopping.set()
        loaded.set()

    signal.signal(signal.SIGTERM, _on_term)
    try:
        listener.start()
    except key_holder.HolderError as exc:
        log(f"refusing to start: {exc}")
        return 2
    try:
        promoter.serve()
    finally:
        listener.stop()
        with key.lock:
            key.wipe()
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("command", choices=("serve", "accept", "state"))
    args = parser.parse_args(argv)
    if args.command == "accept":
        return key_holder.accept_main(socket_dir())
    if args.command == "state":
        return key_holder.state_main(socket_dir())
    try:
        return cmd_serve()
    except Exception as exc:  # noqa: BLE001 - the top-level handler: the class only
        log(f"stopped by an uncaught {type(exc).__name__}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
