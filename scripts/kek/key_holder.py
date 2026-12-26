#!/usr/bin/env python3
"""The key intake every lake key holder shares: one socket, one key, locked in memory.

system_3 #14737 (#12389's C3-2) moved this out of `scripts/gmail/gmail_key_holder.py`
(#14170), unchanged, so that the Gmail holder and the keyed upload promoter
(`scripts/lake_promoter.py`) take the key the same way rather than each
carrying a copy. The rules are security's (c83518 on #12990, conditions 4 to
6; c76709 on #12234):

* **The key arrives only from lake-key-load.** `accept` reads it on stdin and
  passes it over a unix socket. The socket's directory must be a tmpfs mounted
  for it alone, set to 0700, and a peer is accepted only with this process's
  own uid (`SO_PEERCRED`). The socket takes one thing, a key. It runs no
  command and never returns the key; its replies are `loaded <4 hex>` or
  `refused <reason>`.
* **No other key source.** `check_startup` refuses, naming the source and never
  a value, when any `LAKE_KEK*` variable other than `LAKE_KEK_FINGERPRINT` and
  `LAKE_KEK_VERSION` is set, or when `/run/secrets/lake_kek` exists.
* **The fingerprint is required**, in `LAKE_KEK_FINGERPRINT`, and both halves
  check it. A second key replaces nothing: the same key again answers
  `loaded`, a different one is refused.
* **`mlock`.** The key is held as its 64 hex characters in one buffer, locked
  into memory. If the lock fails, the key is refused.
* **Logs** carry lengths, kinds, uids and exception class names only. Each
  holder passes its own `log`, so its lines keep its own prefix.
"""

from __future__ import annotations

import ctypes
import hmac
import os
import socket
import stat
import struct
import sys
import threading
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import kek_loader  # noqa: E402

SOCKET_NAME = "kek.sock"
STATE_NAME = "state"

KEY_HEX_LEN = 64
# One byte past a key: reading it is how an over-long input is seen.
READ_LIMIT = KEY_HEX_LEN + 1
FINGERPRINT_HEX_LEN = 16
PREFIX_LEN = 4
_HEX = frozenset(b"0123456789abcdefABCDEF")
_PEER_TIMEOUT_S = 5.0
_REPLY_LIMIT = 128
_DRAIN_LIMIT = 4096

# The variables a key source could hide in. Their values are never printed.
ALLOWED_KEK_ENV = ("LAKE_KEK_FINGERPRINT", "LAKE_KEK_VERSION")
OTHER_SOURCE_PATHS = ("/run/secrets/lake_kek",)


class HolderError(Exception):
    """A refusal. Its text names what was wrong and never holds key material."""


class SocketUnreachable(HolderError):
    """`accept` could not reach the holder."""


def _no_log(message: str) -> None:
    """The default for a caller that passes no log: say nothing."""


# --- logging ----------------------------------------------------------------------


def install_excepthooks(log) -> None:
    """Both hooks print the exception's class only: no message, no traceback."""

    def _excepthook(exc_type, exc, tb) -> None:
        log(f"stopped by an uncaught {exc_type.__name__}")

    def _thread_excepthook(args) -> None:
        name = args.thread.name if args.thread is not None else "a thread"
        log(f"{name} stopped by an uncaught {args.exc_type.__name__}")

    sys.excepthook = _excepthook
    threading.excepthook = _thread_excepthook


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


def check_startup(env=None, paths=OTHER_SOURCE_PATHS, *, allowed=ALLOWED_KEK_ENV) -> None:
    """Refuse a start with another key source or no fingerprint. Name it, never its value."""
    env = os.environ if env is None else env
    for name in sorted(env):
        if name.startswith("LAKE_KEK") and name not in allowed:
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

    def key_bytes(self) -> bytearray:
        """The key's 32 bytes, decoded from the buffer into a new `bytearray`.

        For a holder that uses the key in its own process (the keyed promoter,
        #14737). The caller zeroes the returned array when its run ends; the
        locked buffer is untouched.
        """
        if not self._loaded:
            raise HolderError("no key is loaded")
        out = bytearray(KEY_HEX_LEN // 2)
        view = memoryview(self._buf).cast("B")[:KEY_HEX_LEN]
        for i in range(len(out)):
            out[i] = (_hex_value(view[2 * i]) << 4) | _hex_value(view[2 * i + 1])
        return out

    def wipe(self) -> None:
        ctypes.memset(self._buf, 0, KEY_HEX_LEN)
        self._loaded = False
        self.prefix = ""
        if self._locked:
            self._munlock(ctypes.addressof(self._buf), KEY_HEX_LEN)
            self._locked = False


def _hex_value(c: int) -> int:
    """One hex digit's value, from its ASCII code, with no string made."""
    if 48 <= c <= 57:
        return c - 48
    if 97 <= c <= 102:
        return c - 87
    if 65 <= c <= 70:
        return c - 55
    raise HolderError("the held key is not hex")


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
                 peer_uid=_peer_uid, tmpfs_check=is_own_tmpfs, env=None, log=_no_log):
        self.directory = directory
        self.path = os.path.join(directory, SOCKET_NAME)
        self.key = key
        self.loaded_event = loaded
        self._peer_uid = peer_uid
        self._tmpfs_check = tmpfs_check
        self._env = env
        self._log = log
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
        self._log("awaiting the key (lake-key-load)")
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
                    self._log(f"a key delivery failed ({type(exc).__name__})")
                    reply = "refused internal error"
                # Closing with the peer's bytes unread makes the kernel reset the
                # connection, and the peer would see a reset, not the refusal.
                _drain(conn)
                try:
                    conn.sendall((reply + "\n").encode("ascii"))
                except OSError:
                    pass

    def _handle(self, conn: socket.socket) -> str:
        log = self._log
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


def accept_main(socket_dir: str, stdin=None) -> int:
    """Exit 0 only on `loaded`; 2 for a refusal here (nothing sent), 1 for the
    holder's refusal, 3 when the holder cannot be reached."""
    stdin = sys.stdin.buffer if stdin is None else stdin
    raw = bytearray(stdin.read(READ_LIMIT))
    try:
        reply = deliver(raw, os.path.join(socket_dir, SOCKET_NAME))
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


def state_main(socket_dir: str) -> int:
    """Print "<state> <prefix>" as lake-key-load reads it; nothing if the holder is not up."""
    try:
        text = Path(socket_dir, STATE_NAME).read_text("ascii").strip()
    except OSError:
        return 1
    state, _, prefix = text.partition(" ")
    if state not in ("awaiting_key", "loaded"):
        return 1
    print(state, prefix)
    return 0
