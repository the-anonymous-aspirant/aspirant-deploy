#!/usr/bin/env python3
"""The Gmail key holder: holds the lake KEK between restarts and runs the daily pull.

system_3 #14170 (#14104's B2), under security's ruling c83518 on #12990
(conditions 4 to 6) and its answer on the schedule, c90326 on #14104.

After each restart of the cell, the operator types the KEK once, and
`lake-skeleton.sh lake-key-load` hands it to every holder awaiting it. This
program is the Gmail pull's holder. Once a day it runs a fixed list of
children: the pull, the ingest, and the link. Each child that needs the key
gets it on fd 3 as it starts.

  gmail_key_holder.py serve    the holder (the service's command)
  gmail_key_holder.py accept   the key on stdin, at most 65 bytes, handed to the
                               holder; lake-key-load's deliver end
  gmail_key_holder.py state    prints "awaiting_key" or "loaded <4 hex>";
                               lake-key-load's state end

The rules, each from the ruling:

* **The key arrives only from lake-key-load.** `accept` reads it on stdin and
  passes it over a unix socket. The socket's directory must be a tmpfs mounted
  for it alone, set to 0700, and a peer is accepted only with this process's
  own uid (`SO_PEERCRED`). explorer-api takes its key the same way (c76709 on
  #12234). The socket takes one thing, a key. It runs no command and never
  returns the key; its replies are `loaded <4 hex>` or `refused <reason>`.
* **No other key source.** `serve` refuses to start, naming the source and
  never a value, when any `LAKE_KEK*` variable other than
  `LAKE_KEK_FINGERPRINT` and `LAKE_KEK_VERSION` is set, or when
  `/run/secrets/lake_kek` exists.
* **The fingerprint is required**, in `LAKE_KEK_FINGERPRINT`, and both halves
  check it.
* **`mlock`.** The key is held as its 64 hex characters in one buffer, locked
  into memory. If the lock fails, the key is refused.
* **The children are a fixed list** (`CHILDREN`). Each one that needs the key
  gets a pipe as its fd 3, named by `LAKE_KEK_FILE=/dev/fd/3`. The holder
  writes the key into the pipe and closes its end at once. The key never
  goes in an environment, argv or file. Every child is waited for and reaped
  before the next one starts, so between runs only the holder's locked buffer
  holds the key.
* **One run a day, scheduled here** (c90326). The hour and the time zone come
  from `gmail_key_holder.json` beside this file, which is in the image, never
  from a variable. The wait to the next occurrence is computed again for each
  run, so a run does not drift and the zone's DST change is followed. One
  fixed rule covers a key loaded late: when the key loads after today's hour,
  and today has no completed run, the run starts once, now. Nothing else
  starts a run. A run outside the schedule means restarting the holder and
  loading the key again.
* **No key, or exit 3: no run, one line.** At the hour with no key loaded since
  the start, nothing runs; one line says so. The pull's exit 3 (re-consent)
  stops the run the same way. Neither retries.
* **Logs** carry ids, counts, exit codes and exception class names only, under
  both excepthooks. A child's stderr is not passed on, because the holder
  cannot vouch for its text. The pull's summary line is read for its run id
  and its numeric counts.

Each day's outcome is written to `holder-last-run.json` in the staging
directory: the date, the outcome and the counts, nothing else. The
operator's line (#12990's A3) reads it.
"""

from __future__ import annotations

import argparse
import ctypes
import fcntl
import hmac
import json
import os
import re
import shutil
import signal
import socket
import stat
import struct
import sys
import threading
from dataclasses import dataclass
from datetime import date, datetime, time, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

HERE = Path(__file__).resolve().parent
SCRIPTS = HERE.parent
sys.path.insert(0, str(SCRIPTS / "kek"))

import kek_loader  # noqa: E402

CONFIG_PATH = HERE / "gmail_key_holder.json"
SOCKET_NAME = "kek.sock"
STATE_NAME = "state"
LAST_RUN_NAME = "holder-last-run.json"

KEY_HEX_LEN = 64
# One byte past a key: reading it is how an over-long input is seen.
READ_LIMIT = KEY_HEX_LEN + 1
FINGERPRINT_HEX_LEN = 16
PREFIX_LEN = 4
_HEX = frozenset(b"0123456789abcdefABCDEF")
_PEER_TIMEOUT_S = 5.0
_REPLY_LIMIT = 128
_DRAIN_LIMIT = 4096
_SUMMARY_LIMIT = 64 * 1024
# A wait is taken in slices no longer than this, so a change of the wall clock
# is noticed within one slice.
_WAIT_SLICE_S = 300.0

# The variables a key source could hide in. Their values are never printed.
ALLOWED_KEK_ENV = ("LAKE_KEK_FINGERPRINT", "LAKE_KEK_VERSION")
OTHER_SOURCE_PATHS = ("/run/secrets/lake_kek",)

EXIT_RECONSENT = 3

# Outcomes that count as today's run. Anything else lets a key loaded later
# today start the run once (the catch-up rule).
COMPLETED = ("ok", "no_change")


class HolderError(Exception):
    """A refusal. Its text names what was wrong and never holds key material."""


class SocketUnreachable(HolderError):
    """`accept` could not reach the holder."""


# --- the children -------------------------------------------------------------


@dataclass(frozen=True)
class Child:
    name: str
    script: Path
    keyed: bool


#: The fixed list. Nothing outside this file adds to it or changes it.
CHILDREN = {
    "pull": Child("pull", HERE / "gmail_pull.py", keyed=True),
    "ingest": Child("ingest", SCRIPTS / "lake_ingest.py", keyed=True),
    "link": Child("link", SCRIPTS / "lake_gmail_link.py", keyed=False),
}


# --- logging --------------------------------------------------------------------


def log(message: str) -> None:
    stamp = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    print(f"{stamp} gmail holder: {message}", flush=True)


def _excepthook(exc_type, exc, tb) -> None:
    log(f"stopped by an uncaught {exc_type.__name__}")


def _thread_excepthook(args) -> None:
    name = args.thread.name if args.thread is not None else "a thread"
    log(f"{name} stopped by an uncaught {args.exc_type.__name__}")


def install_excepthooks() -> None:
    """Both hooks print the exception's class only: no message, no traceback."""
    sys.excepthook = _excepthook
    threading.excepthook = _thread_excepthook


# --- configuration ---------------------------------------------------------


@dataclass(frozen=True)
class Config:
    hour: int
    zone: ZoneInfo
    socket_dir: str
    staging_dir: Path
    attachments: bool


def load_config(path: Path = CONFIG_PATH) -> Config:
    """The holder's config, from the file in the image. Refuse anything malformed."""
    try:
        raw = json.loads(path.read_text("utf-8"))
    except (OSError, ValueError) as exc:
        raise HolderError(f"cannot read the config {path} ({type(exc).__name__})") from None
    hour = raw.get("hour")
    if not isinstance(hour, int) or isinstance(hour, bool) or not 0 <= hour <= 23:
        raise HolderError("config: 'hour' must be a whole number from 0 to 23")
    try:
        zone = ZoneInfo(str(raw.get("timezone", "")))
    except (ValueError, KeyError, OSError):
        raise HolderError("config: 'timezone' is not a known time zone") from None
    socket_dir = raw.get("socket_dir")
    staging_dir = raw.get("staging_dir")
    if not isinstance(socket_dir, str) or not socket_dir.startswith("/"):
        raise HolderError("config: 'socket_dir' must be an absolute path")
    if not isinstance(staging_dir, str) or not staging_dir.startswith("/"):
        raise HolderError("config: 'staging_dir' must be an absolute path")
    attachments = raw.get("attachments", False)
    if not isinstance(attachments, bool):
        raise HolderError("config: 'attachments' must be true or false")
    return Config(hour, zone, socket_dir, Path(staging_dir), attachments)


# --- checks shared by both halves -----------------------------------------


def expected_fingerprint(env=None) -> str:
    """The ceremony fingerprint this holder accepts, lower-case, or raise."""
    env = os.environ if env is None else env
    fp = env.get("LAKE_KEK_FINGERPRINT", "").strip().lower()
    if not fp:
        raise HolderError("LAKE_KEK_FINGERPRINT is not set; a key cannot be checked without it")
    if len(fp) != FINGERPRINT_HEX_LEN or not set(fp.encode()) <= _HEX:
        raise HolderError(f"LAKE_KEK_FINGERPRINT is not {FINGERPRINT_HEX_LEN} hex characters")
    return fp


def check_key(raw: bytes | bytearray, expected: str) -> str:
    """Check exactly 64 hex characters with the expected fingerprint; return its prefix.

    The messages give lengths and kinds, never content.
    """
    if len(raw) > KEY_HEX_LEN:
        raise HolderError(f"input is longer than {KEY_HEX_LEN} characters")
    if len(raw) < KEY_HEX_LEN:
        raise HolderError(f"input is {len(raw)} characters, not {KEY_HEX_LEN}")
    if not set(raw) <= _HEX:
        raise HolderError("input is not hex")
    kek = bytearray(bytes.fromhex(bytes(raw).decode("ascii")))
    try:
        got = kek_loader.fingerprint(bytes(kek)).lower()
    finally:
        kek[:] = b"\x00" * len(kek)
    if not hmac.compare_digest(got, expected):
        raise HolderError("the key's fingerprint does not match LAKE_KEK_FINGERPRINT")
    return got[:PREFIX_LEN]


def check_startup(env=None, paths=OTHER_SOURCE_PATHS) -> None:
    """Refuse a start with another key source or no fingerprint. Name it, never its value."""
    env = os.environ if env is None else env
    for name in sorted(env):
        if name.startswith("LAKE_KEK") and name not in ALLOWED_KEK_ENV:
            raise HolderError(
                f"{name} is set; the holder takes its key only from lake-key-load (accept)"
            )
    for path in paths:
        if os.path.lexists(path):
            raise HolderError(
                f"{path} exists; the holder takes its key only from lake-key-load (accept)"
            )
    expected_fingerprint(env)


# --- the key, locked in memory ------------------------------------------------


def _libc_mlock(address: int, length: int) -> int:
    libc = ctypes.CDLL(None, use_errno=True)
    libc.mlock.argtypes = (ctypes.c_void_p, ctypes.c_size_t)
    if libc.mlock(ctypes.c_void_p(address), ctypes.c_size_t(length)) != 0:
        return ctypes.get_errno()
    return 0


def _libc_munlock(address: int, length: int) -> None:
    libc = ctypes.CDLL(None, use_errno=True)
    libc.munlock.argtypes = (ctypes.c_void_p, ctypes.c_size_t)
    libc.munlock(ctypes.c_void_p(address), ctypes.c_size_t(length))


class LockedKey:
    """The key's 64 hex characters in one buffer, locked into memory."""

    def __init__(self, mlock=_libc_mlock, munlock=_libc_munlock):
        self._mlock = mlock
        self._munlock = munlock
        self._buf = ctypes.create_string_buffer(KEY_HEX_LEN)
        self._locked = False
        self._loaded = False
        self.prefix = ""
        self.lock = threading.Lock()

    @property
    def loaded(self) -> bool:
        return self._loaded

    def install(self, raw: bytes | bytearray, prefix: str) -> None:
        """Copy a checked key into the buffer. Raise if the buffer cannot be locked."""
        if not self._locked:
            err = self._mlock(ctypes.addressof(self._buf), KEY_HEX_LEN)
            if err:
                raise HolderError(f"cannot lock the key's memory (mlock: {os.strerror(err)})")
            self._locked = True
        ctypes.memmove(self._buf, bytes(raw), KEY_HEX_LEN)
        self.prefix = prefix
        self._loaded = True

    def same_as(self, raw: bytes | bytearray) -> bool:
        return hmac.compare_digest(self._buf.raw, bytes(raw))

    def write_to(self, fd: int) -> None:
        """Write the key to `fd` from the buffer itself."""
        view = memoryview(self._buf).cast("B")[:KEY_HEX_LEN]
        written = 0
        while written < KEY_HEX_LEN:
            written += os.write(fd, view[written:])

    def wipe(self) -> None:
        ctypes.memset(self._buf, 0, KEY_HEX_LEN)
        self._loaded = False
        self.prefix = ""
        if self._locked:
            self._munlock(ctypes.addressof(self._buf), KEY_HEX_LEN)
            self._locked = False


# --- the listener (inside the holder) -----------------------------------------


def _unescape_mountinfo(field: str) -> str:
    # mountinfo writes space, tab, newline and backslash as \ooo octal.
    out, i = [], 0
    while i < len(field):
        if field[i] == "\\" and i + 3 < len(field) and field[i + 1 : i + 4].isdigit():
            out.append(chr(int(field[i + 1 : i + 4], 8)))
            i += 4
        else:
            out.append(field[i])
            i += 1
    return "".join(out)


def is_own_tmpfs(directory: str, mountinfo: str = "/proc/self/mountinfo") -> bool:
    """True if `directory` is itself the mount point of a tmpfs."""
    target = os.path.realpath(directory)
    try:
        with open(mountinfo, encoding="utf-8") as fh:
            lines = fh.read().splitlines()
    except OSError:
        return False
    found = False
    for line in lines:
        pre, sep, post = line.partition(" - ")
        if not sep:
            continue
        fields = pre.split()
        if len(fields) < 5 or _unescape_mountinfo(fields[4]) != target:
            continue
        # A later mount on the same point hides an earlier one: the last wins.
        found = (post.split() or [""])[0] == "tmpfs"
    return found


def _peer_uid(conn: socket.socket) -> int:
    creds = conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i"))
    _pid, uid, _gid = struct.unpack("3i", creds)
    return uid


def _read_limited(conn: socket.socket) -> bytearray:
    buf = bytearray()
    chunk = bytearray(READ_LIMIT)
    try:
        while len(buf) < READ_LIMIT:
            n = conn.recv_into(memoryview(chunk)[: READ_LIMIT - len(buf)])
            if n == 0:
                break
            buf += chunk[:n]
    finally:
        chunk[:] = b"\x00" * len(chunk)
    return buf


def _drain(conn: socket.socket) -> None:
    """Read and drop what the peer still sends, up to EOF or 4 KiB."""
    scratch = bytearray(512)
    total = 0
    try:
        while total < _DRAIN_LIMIT:
            n = conn.recv_into(scratch)
            if n == 0:
                break
            total += n
    except OSError:
        pass
    finally:
        scratch[:] = b"\x00" * len(scratch)


def write_state(directory: str, key: LockedKey) -> None:
    """The state file `state` prints: "awaiting_key" or "loaded <4 hex>"."""
    text = f"loaded {key.prefix}\n" if key.loaded else "awaiting_key\n"
    tmp = os.path.join(directory, f".{STATE_NAME}.tmp")
    with open(tmp, "w", encoding="ascii") as fh:
        fh.write(text)
    os.replace(tmp, os.path.join(directory, STATE_NAME))


class KeyListener:
    """The holder's half: one thread taking key deliveries on the socket."""

    def __init__(self, directory: str, key: LockedKey, loaded: threading.Event, *,
                 peer_uid=_peer_uid, tmpfs_check=is_own_tmpfs, env=None):
        self.directory = directory
        self.path = os.path.join(directory, SOCKET_NAME)
        self.key = key
        self.loaded_event = loaded
        self._peer_uid = peer_uid
        self._tmpfs_check = tmpfs_check
        self._env = env
        self._sock: socket.socket | None = None
        self._thread: threading.Thread | None = None
        self._stopping = threading.Event()

    def start(self) -> "KeyListener":
        if not os.path.isdir(self.directory):
            raise HolderError(f"the key socket directory {self.directory} does not exist")
        if not self._tmpfs_check(self.directory):
            raise HolderError(
                f"the key socket directory {self.directory} is not a tmpfs mounted for it; "
                "refusing to put the key socket on a disk or in an image layer"
            )
        os.chmod(self.directory, 0o700)
        if os.path.lexists(self.path):
            if not stat.S_ISSOCK(os.lstat(self.path).st_mode):
                raise HolderError(f"{self.path} exists and is not a socket")
            os.unlink(self.path)
        write_state(self.directory, self.key)
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.bind(self.path)
        os.chmod(self.path, 0o600)
        sock.listen(2)
        sock.settimeout(0.5)
        self._sock = sock
        self._thread = threading.Thread(target=self._serve, name="key intake", daemon=True)
        self._thread.start()
        log("awaiting the key (lake-key-load)")
        return self

    def stop(self) -> None:
        self._stopping.set()
        if self._thread is not None:
            self._thread.join(timeout=5)
        if self._sock is not None:
            self._sock.close()
        try:
            os.unlink(self.path)
        except FileNotFoundError:
            pass

    def _serve(self) -> None:
        while not self._stopping.is_set():
            try:
                conn, _ = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                if self._stopping.is_set():
                    return
                raise
            with conn:
                conn.settimeout(_PEER_TIMEOUT_S)
                try:
                    reply = self._handle(conn)
                except Exception as exc:  # one delivery never takes the listener down
                    log(f"a key delivery failed ({type(exc).__name__})")
                    reply = "refused internal error"
                # Closing with the peer's bytes unread makes the kernel reset the
                # connection, and the peer would see a reset, not the refusal.
                _drain(conn)
                try:
                    conn.sendall((reply + "\n").encode("ascii"))
                except OSError:
                    pass

    def _handle(self, conn: socket.socket) -> str:
        try:
            uid = self._peer_uid(conn)
        except OSError:
            return "refused cannot read the peer's credentials"
        if uid != os.getuid():
            log(f"a key delivery was refused: the peer's uid {uid} is not this process's")
            return "refused peer is not this container's user"
        raw = _read_limited(conn)
        try:
            try:
                prefix = check_key(raw, expected_fingerprint(self._env))
            except HolderError as exc:
                log(f"a key delivery was refused: {exc}")
                return f"refused {exc}"
            with self.key.lock:
                if self.key.loaded:
                    if self.key.same_as(raw):
                        return f"loaded {self.key.prefix}"
                    log("a key delivery was refused: a different key is already loaded")
                    return "refused a different key is already loaded"
                try:
                    self.key.install(raw, prefix)
                except HolderError as exc:
                    log(f"a key delivery was refused: {exc}")
                    return f"refused {exc}"
            write_state(self.directory, self.key)
        finally:
            raw[:] = b"\x00" * len(raw)
        log(f"the key {prefix}... is loaded, held in locked memory")
        self.loaded_event.set()
        return f"loaded {prefix}"


# --- the client: accept and state -----------------------------------------


def deliver(raw: bytes | bytearray, socket_path: str, env=None) -> str:
    """Check `raw` and send it to the holder; return the holder's reply line."""
    check_key(raw, expected_fingerprint(env))
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(_PEER_TIMEOUT_S)
        try:
            sock.connect(socket_path)
        except OSError as exc:
            raise SocketUnreachable(
                f"cannot reach the key socket at {socket_path}: {exc.strerror}"
            ) from None
        sock.sendall(bytes(raw))
        sock.shutdown(socket.SHUT_WR)
        reply = bytearray()
        while len(reply) < _REPLY_LIMIT:
            data = sock.recv(_REPLY_LIMIT - len(reply))
            if not data:
                break
            reply += data
    return reply.decode("ascii", "replace").strip()


def cmd_accept(cfg: Config, stdin=None) -> int:
    """Exit 0 only on `loaded`; 2 for a refusal here (nothing sent), 1 for the
    holder's refusal, 3 when the holder cannot be reached."""
    stdin = sys.stdin.buffer if stdin is None else stdin
    raw = bytearray(stdin.read(READ_LIMIT))
    try:
        reply = deliver(raw, os.path.join(cfg.socket_dir, SOCKET_NAME))
    except SocketUnreachable as exc:
        print(f"accept: {exc}", file=sys.stderr)
        return 3
    except HolderError as exc:
        print(f"accept: refused: {exc}", file=sys.stderr)
        return 2
    finally:
        raw[:] = b"\x00" * len(raw)
    print(reply)
    return 0 if reply.startswith("loaded ") else 1


def cmd_state(cfg: Config) -> int:
    """Print "<state> <prefix>" as lake-key-load reads it; nothing if the holder is not up."""
    try:
        text = Path(cfg.socket_dir, STATE_NAME).read_text("ascii").strip()
    except OSError:
        return 1
    state, _, prefix = text.partition(" ")
    if state not in ("awaiting_key", "loaded"):
        return 1
    print(state, prefix)
    return 0


# --- the schedule ---------------------------------------------------------------


def next_occurrence(now: datetime, hour: int, zone: ZoneInfo) -> datetime:
    """The next time the clock in `zone` reads `hour`:00 after `now`, in UTC."""
    local = now.astimezone(zone)
    day = local.date()
    for _ in range(3):
        candidate = datetime.combine(day, time(hour), tzinfo=zone)
        if candidate > local:
            return candidate.astimezone(timezone.utc)
        day += timedelta(days=1)
    raise AssertionError("unreachable: an hour occurs within three days")


def todays_hour_passed(now: datetime, hour: int, zone: ZoneInfo) -> bool:
    local = now.astimezone(zone)
    return local >= datetime.combine(local.date(), time(hour), tzinfo=zone)


def local_day(now: datetime, zone: ZoneInfo) -> date:
    return now.astimezone(zone).date()


def read_last_run(staging: Path) -> dict:
    try:
        data = json.loads((staging / LAST_RUN_NAME).read_text("utf-8"))
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def write_last_run(staging: Path, record: dict) -> None:
    staging.mkdir(mode=0o700, parents=True, exist_ok=True)
    tmp = staging / f".{LAST_RUN_NAME}.tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(record, fh, sort_keys=True)
        fh.write("\n")
    os.replace(tmp, staging / LAST_RUN_NAME)


def completed_today(staging: Path, now: datetime, zone: ZoneInfo) -> bool:
    last = read_last_run(staging)
    return last.get("date") == local_day(now, zone).isoformat() and last.get("outcome") in COMPLETED


# --- a run --------------------------------------------------------------------


_RUN_ID = re.compile(r"^[0-9]{8}T[0-9]{6}Z-(full|incremental)$")
_COUNT = re.compile(r"^([a-z_]+)=([0-9]+)$")


def parse_summary(text: str) -> tuple[str | None, dict]:
    """The pull's run id and its numeric counts, from its one summary line."""
    run_id, counts = None, {}
    for line in text.splitlines():
        if not line.startswith("gmail pull: "):
            continue
        for token in line[len("gmail pull: "):].split():
            if token.startswith("run_id=") and _RUN_ID.match(token[len("run_id="):]):
                run_id = token[len("run_id="):]
                continue
            m = _COUNT.match(token)
            if m:
                counts[m.group(1)] = int(m.group(2))
        if "(no change" in line:
            run_id = None
    return run_id, counts


def child_env(cfg: Config, keyed: bool, base=None) -> dict:
    """The holder's environment for a child, with no key variable but the fd-3 path."""
    base = os.environ if base is None else base
    env = {k: v for k, v in base.items() if not k.startswith("LAKE_KEK") or k in ALLOWED_KEK_ENV}
    env["GMAIL_STAGING_DIR"] = str(cfg.staging_dir)
    if keyed:
        env["LAKE_KEK_FILE"] = "/dev/fd/3"
    return env


def _high_fd(fd: int) -> int:
    """Move `fd` to 10 or above, close-on-exec, so no spawn action maps an fd onto itself.

    A dup2 of an fd onto its own number is a no-op that leaves close-on-exec
    set on some C libraries, and the child would then start without its fd 3.
    """
    high = fcntl.fcntl(fd, fcntl.F_DUPFD_CLOEXEC, 10)
    os.close(fd)
    return high


class Runner:
    """Starts the fixed children one at a time, each reaped before the next."""

    def __init__(self, cfg: Config, key: LockedKey, children=None, interpreter=sys.executable):
        self.cfg = cfg
        self.key = key
        self.children = CHILDREN if children is None else children
        self.interpreter = interpreter
        self.current_pid: int | None = None

    def start_child(self, name: str, args: list[str], capture: bool = False) -> tuple[int, str]:
        """Run one child to its end. Return its exit code and, if asked, its stdout."""
        child = self.children[name]
        argv = [self.interpreter, str(child.script), *args]
        devnull = key_r = key_w = out_r = out_w = None
        try:
            devnull = _high_fd(os.open(os.devnull, os.O_RDWR))
            actions = [
                (os.POSIX_SPAWN_DUP2, devnull, 0),
                (os.POSIX_SPAWN_DUP2, devnull, 2),
            ]
            if capture:
                out_r, out_w = (_high_fd(fd) for fd in os.pipe())
                actions.append((os.POSIX_SPAWN_DUP2, out_w, 1))
            else:
                actions.append((os.POSIX_SPAWN_DUP2, devnull, 1))
            if child.keyed:
                key_r, key_w = (_high_fd(fd) for fd in os.pipe())
                actions.append((os.POSIX_SPAWN_DUP2, key_r, 3))
            pid = os.posix_spawn(argv[0], argv, child_env(self.cfg, child.keyed), file_actions=actions)
            self.current_pid = pid
            if key_r is not None:
                os.close(key_r)
                key_r = None
                # The pipe holds 64 bytes without a reader, so this never blocks.
                try:
                    with self.key.lock:
                        self.key.write_to(key_w)
                except BrokenPipeError:
                    pass
                finally:
                    os.close(key_w)
                    key_w = None
            out = ""
            if out_w is not None:
                os.close(out_w)
                out_w = None
                chunks, total = [], 0
                while True:
                    data = os.read(out_r, 4096)
                    if not data:
                        break
                    if total < _SUMMARY_LIMIT:
                        chunks.append(data)
                        total += len(data)
                out = b"".join(chunks).decode("utf-8", "replace")
            _, status = os.waitpid(pid, 0)
            self.current_pid = None
            return os.waitstatus_to_exitcode(status), out
        finally:
            for fd in (key_r, key_w, out_r, out_w, devnull):
                if fd is not None:
                    try:
                        os.close(fd)
                    except OSError:
                        pass

    def stop_child(self) -> None:
        pid = self.current_pid
        if pid is not None:
            try:
                os.kill(pid, signal.SIGTERM)
            except ProcessLookupError:
                pass

    def run(self) -> dict:
        """One day's run: pull, then ingest, then link. Return its record."""
        pull_args = ["--attachments"] if self.cfg.attachments else []
        rc, out = self.start_child("pull", pull_args, capture=True)
        run_id, counts = parse_summary(out)
        if rc == EXIT_RECONSENT:
            log("the pull needs re-consent (exit 3); today's run stopped and nothing was ingested."
                " Run 'scripts/gmail/gmail.sh consent', then restart the holder and load the key.")
            return {"outcome": "reconsent", "exit_code": rc}
        if rc != 0:
            log(f"the pull exited {rc}; nothing ingested")
            return {"outcome": "pull_failed", "exit_code": rc}
        if run_id is None:
            log(f"the pull found no change; nothing to ingest ({_counts_text(counts)})")
            return {"outcome": "no_change", "counts": counts}
        run_dir = self.cfg.staging_dir / "runs" / run_id
        manifest = run_dir / "manifest.json"
        if not manifest.is_file():
            log(f"run {run_id} has no manifest; nothing ingested")
            return {"outcome": "pull_failed", "run_id": run_id, "counts": counts}
        log(f"pulled run {run_id} ({_counts_text(counts)}); ingesting")
        rc, _ = self.start_child("ingest", [str(manifest)])
        if rc != 0:
            log(f"the ingest of run {run_id} exited {rc}; the run is kept for a retry")
            return {"outcome": "ingest_failed", "run_id": run_id, "exit_code": rc, "counts": counts}
        links = run_dir / "links.json"
        if links.is_file():
            rc, _ = self.start_child("link", [str(links)])
            if rc != 0:
                log(f"the link step of run {run_id} exited {rc}; the run is kept")
                return {"outcome": "link_failed", "run_id": run_id, "exit_code": rc, "counts": counts}
            linked = self.cfg.staging_dir / "attachments-linked"
            linked.mkdir(mode=0o700, exist_ok=True)
            os.replace(links, linked / f"{run_id}.json")
        shutil.rmtree(run_dir)
        log(f"run {run_id} ingested; its clear export is removed")
        return {"outcome": "ok", "run_id": run_id, "counts": counts}


def _counts_text(counts: dict) -> str:
    return " ".join(f"{k}={v}" for k, v in counts.items()) or "no counts"


# --- the loop -----------------------------------------------------------------


def _utcnow() -> datetime:
    return datetime.now(timezone.utc)


class Holder:
    """The daily loop. Nothing outside it starts a run."""

    def __init__(self, cfg: Config, key: LockedKey, loaded: threading.Event, runner: Runner, *,
                 clock=_utcnow, started_at: datetime | None = None):
        self.cfg = cfg
        self.key = key
        self.loaded = loaded
        self.runner = runner
        self.clock = clock
        self.started_at = started_at or clock()
        self.stopping = threading.Event()

    def record(self, now: datetime, result: dict) -> None:
        record = {"date": local_day(now, self.cfg.zone).isoformat(),
                  "at": now.strftime("%Y-%m-%dT%H:%M:%SZ"), **result}
        write_last_run(self.cfg.staging_dir, record)

    def scheduled(self, now: datetime) -> None:
        """The hour has come: run with the key, or say in one line why not."""
        if not self.key.loaded:
            log(f"no key loaded since the start at {self.started_at.strftime('%Y-%m-%dT%H:%M:%SZ')};"
                " today's run is skipped. Run lake-key-load to load it.")
            self.record(now, {"outcome": "no_key"})
            return
        self.record(now, self.runner.run())

    def key_loaded(self, now: datetime) -> None:
        """The one fixed catch-up rule: a key loaded after today's hour runs today, once."""
        if todays_hour_passed(now, self.cfg.hour, self.cfg.zone) and \
                not completed_today(self.cfg.staging_dir, now, self.cfg.zone):
            log("the key loaded after today's hour and today has no completed run; running now")
            self.record(now, self.runner.run())

    def step(self) -> None:
        """Wait for the next hour or a key, and act on whichever comes first."""
        target = next_occurrence(self.clock(), self.cfg.hour, self.cfg.zone)
        log(f"next run at {target.strftime('%Y-%m-%dT%H:%M:%SZ')}")
        while not self.stopping.is_set():
            now = self.clock()
            if now >= target:
                self.scheduled(now)
                return
            if self.loaded.wait(timeout=min(_WAIT_SLICE_S, (target - now).total_seconds())):
                self.loaded.clear()
                self.key_loaded(self.clock())

    def serve(self) -> None:
        while not self.stopping.is_set():
            self.step()


def cmd_serve(cfg: Config) -> int:
    install_excepthooks()
    try:
        check_startup()
    except HolderError as exc:
        log(f"refusing to start: {exc}")
        return 2
    key = LockedKey()
    loaded = threading.Event()
    listener = KeyListener(cfg.socket_dir, key, loaded)
    runner = Runner(cfg, key)
    holder = Holder(cfg, key, loaded, runner)

    def _on_term(signum, frame):
        holder.stopping.set()
        runner.stop_child()
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, _on_term)
    try:
        listener.start()
    except HolderError as exc:
        log(f"refusing to start: {exc}")
        return 2
    try:
        holder.serve()
    finally:
        listener.stop()
        with key.lock:
            key.wipe()
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("command", choices=("serve", "accept", "state"))
    args = parser.parse_args(argv)
    try:
        cfg = load_config()
    except HolderError as exc:
        print(f"gmail holder: {exc}", file=sys.stderr)
        return 2
    if args.command == "serve":
        return cmd_serve(cfg)
    if args.command == "accept":
        return cmd_accept(cfg)
    return cmd_state(cfg)


if __name__ == "__main__":
    sys.exit(main())
