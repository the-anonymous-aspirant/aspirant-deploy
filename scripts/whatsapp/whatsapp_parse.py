#!/usr/bin/env python3
"""WhatsApp chat export -> a message_export for the lake, sealed high.

system_3 #13303 (epic #13064). The operator exports a chat from the phone and
copies the zip to `/data/whatsapp/` on the cell. This program reads the chat
text out of that zip and writes the same two files the Gmail pull writes
(`scripts/gmail/gmail_pull.py`): `messages.json` and the manifest
`scripts/lake_ingest.py` loads, at `sensitivity: high`. It does not encrypt
and it does not ingest: the ingest is the operator's keyed step,
`scripts/lake-skeleton.sh ingest <run>/manifest.json`
(docs/WHATSAPP_INGEST.md).

What it reads
-------------
One member of the zip, the chat text: `_chat.txt` (iOS) or
`WhatsApp Chat with <name>.txt` / `WhatsApp Chat - <name>.txt` (Android), or
the member `--member` names. It is opened in place with `zipfile`; nothing is
unpacked to disk. Photos, videos, voice notes and documents stay in the zip
unread: no other member is ever opened (the operator's item 3 on #13064). A
zip with no chat member, or with two, is refused rather than guessed.

The two dialects
----------------
    iOS      [31/12/2020, 21:41:05] Ada Example: text
    Android  31/12/2020, 21:41 - Ada Example: text

Either may use `/`, `.` or `-` between date fields, a two- or four-digit year,
and 24-hour or 12-hour time (`9:41 PM`, with a narrow no-break space before
the PM in recent builds). The dialect is the first header line's; after that
only lines in that dialect start a message, and every other line continues the
message above it (a multi-line message).

The date order follows the phone's locale, so it is detected, never assumed:
a first field over 12 means day-first, a second over 12 means month-first.
When no field is over 12, the order whose timestamps never go backwards wins
(an export is in time order). When neither order wins, the run refuses (exit
4) and asks for `--date-order dmy|mdy`.

Times carry no zone: they are the phone's local time. `--tz` names it (an IANA
zone such as `Europe/Berlin`) and is required, because a guess would shift
every message silently. Dates are written in UTC.

Each message is `id, date, from, text, attachments, kind, edited`:
- `kind` is `message`, `system` (encryption notice, joins, subject changes:
  an Android line with no sender, an iOS line whose text starts with U+200E)
  or `deleted` ("This message was deleted", "You deleted this message").
  A system line has `from: null`: on iOS its "sender" is the chat's own name.
- `attachments` is `[{"name", "omitted"}]`: `<attached: NAME>` (iOS) and
  `NAME (file attached)` (Android) give the name; an export made without media
  (`<Media omitted>`, `image omitted`, ...) gives `name: null, omitted: true`.
  The attachment names are kept here and nowhere else: this export is sealed.
- `edited` is true when the text ended `<This message was edited>`, which is
  then removed from the text.
- `id` is `wa-` and 16 hex digits of the message's own hash, so the same
  message gets the same id from a later export of the same chat.

What is never printed
---------------------
Counts, the date span, the dialect, the date order and the run id. Never a
name, a message, an attachment name or the chat's name. A failure prints its
exception's class name only, never its message or a traceback: an error
raised while reading the zip quotes the member's name, which on Android is
the other person's. The manifest's
`source` names the chat text's hash and the run id, because the source string
lands in the lake's run ledger, which is not sealed.

Exit codes: 0 ok; 1 any other failure, printed as its class name only;
2 configuration refused (`--tz`, the staging directory); 3 the zip refused
(not a zip, no chat member or two, the member too large, damaged or encrypted);
4 the chat refused (no message lines, the date order undecided or
contradictory); 5 the run directory already exists.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import stat
import sys
import zipfile
import zlib
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path, PurePosixPath
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

STAGING_DIR = Path(os.environ.get("WHATSAPP_STAGING_DIR", "/data/whatsapp"))
EXPORT_NAME = "messages.json"
MANIFEST_NAME = "manifest.json"
DATASET_ID = "whatsapp"
SOURCE = "whatsapp:export"
EXPORT_FORMAT = "whatsapp-message-export/1"
#: The chat text of a years-long chat is a few MB; a member claiming more than
#: this is not a chat export, and reading it would only fill memory.
CHAT_MEMBER_CAP = 256 * 1024 * 1024

EXIT_CONFIG, EXIT_ZIP, EXIT_CHAT, EXIT_EXISTS = 2, 3, 4, 5

DMY, MDY = "dmy", "mdy"
IOS, ANDROID = "ios", "android"

LRM = "‎"
#: Direction marks and a stray BOM that WhatsApp puts at line starts.
_LEADING_MARKS = "‎‏﻿"

_DATE = r"(?P<a>\d{1,2})[./-](?P<b>\d{1,2})[./-](?P<y>\d{4}|\d{2})"
_TIME = (
    r"(?P<H>\d{1,2})[:.](?P<M>\d{2})(?:[:.](?P<S>\d{2}))?"
    r"(?:[   ]?(?P<ampm>[AaPp]\.?[   ]?[Mm]\.?))?"
)
_HEADERS = {
    IOS: re.compile(rf"\[{_DATE},? {_TIME}\] (?P<rest>.*)"),
    ANDROID: re.compile(rf"{_DATE},? {_TIME} - (?P<rest>.*)"),
}

_CHAT_MEMBER_RE = re.compile(r"_chat\.txt|WhatsApp Chat (?:with|-) .+\.txt")
_IOS_ATTACHED_RE = re.compile(r"<attached: ([^>]+)>")
_ANDROID_ATTACHED_RE = re.compile(r"(?P<name>.+?) \(file attached\)")
_OMITTED_RE = re.compile(
    r"<Media omitted>|(?:image|video|audio|sticker|GIF|document|Contact card) omitted", re.I
)
_DELETED = {"this message was deleted", "you deleted this message"}
_EDITED_SUFFIX = "<This message was edited>"


class Refused(Exception):
    """A refusal: one line for the operator, and the exit code it leaves with."""

    def __init__(self, code: int, message: str):
        super().__init__(message)
        self.code = code


@dataclass
class RawLine:
    """A header line's fields before the date order is known."""

    a: int
    b: int
    year: int
    hour: int
    minute: int
    second: int
    rest: str
    continuation: list[str] = field(default_factory=list)


# --- the zip -----------------------------------------------------------------


def find_chat_member(archive: zipfile.ZipFile, member: str | None = None) -> zipfile.ZipInfo:
    """The chat text member, from the names alone: nothing is opened here."""
    files = [info for info in archive.infolist() if not info.is_dir()]
    if member is not None:
        named = [info for info in files if info.filename == member]
        if not named:
            raise Refused(EXIT_ZIP, "the zip has no member by the name --member gave")
        return named[0]
    found = [info for info in files if _CHAT_MEMBER_RE.fullmatch(PurePosixPath(info.filename).name)]
    if not found:
        raise Refused(
            EXIT_ZIP,
            f"no chat text in the zip ({len(files)} member(s)); name it with --member "
            "(`unzip -l` lists the members)",
        )
    if len(found) > 1:
        raise Refused(
            EXIT_ZIP, f"{len(found)} chat text members in the zip; name one with --member"
        )
    return found[0]


def read_chat(zip_path: Path, member: str | None = None) -> tuple[str, str]:
    """The chat member's text and the sha256 of its bytes. Only that member is
    opened; a member over CHAT_MEMBER_CAP is refused before and while reading."""
    try:
        archive = zipfile.ZipFile(zip_path)
    except (OSError, zipfile.BadZipFile) as exc:
        raise Refused(EXIT_ZIP, f"cannot open the zip: {type(exc).__name__}") from exc
    with archive:
        info = find_chat_member(archive, member)
        if info.file_size > CHAT_MEMBER_CAP:
            raise Refused(EXIT_ZIP, f"the chat member is {info.file_size} bytes, over the cap")
        # A damaged or encrypted member raises with the member's name in the
        # message, and an Android member's name is the other person's. Only the
        # class name leaves (security c83662 on #13303).
        try:
            with archive.open(info) as handle:
                data = handle.read(CHAT_MEMBER_CAP + 1)
        except (zipfile.BadZipFile, RuntimeError, NotImplementedError, EOFError, zlib.error, OSError) as exc:
            raise Refused(EXIT_ZIP, f"cannot read the chat member: {type(exc).__name__}") from None
    if len(data) > CHAT_MEMBER_CAP:
        raise Refused(EXIT_ZIP, "the chat member is over the cap")
    return data.decode("utf-8-sig", errors="replace"), hashlib.sha256(data).hexdigest()


# --- parsing -----------------------------------------------------------------


def _strip_marks(line: str) -> str:
    return line.lstrip(_LEADING_MARKS)


def detect_dialect(lines: list[str]) -> str:
    for line in lines:
        bare = _strip_marks(line)
        for dialect, pattern in _HEADERS.items():
            if pattern.fullmatch(bare):
                return dialect
    raise Refused(EXIT_CHAT, "no message line in either WhatsApp dialect")


def _hour24(hour: int, ampm: str | None) -> int:
    if not ampm:
        return hour
    pm = ampm.lower().startswith("p")
    return (hour % 12) + (12 if pm else 0)


def split_lines(text: str, dialect: str) -> list[RawLine]:
    """Header lines with their continuation lines. Text before the first header
    (there is none in a real export) is dropped."""
    pattern = _HEADERS[dialect]
    out: list[RawLine] = []
    for line in text.split("\n"):
        line = line.rstrip("\r")
        match = pattern.fullmatch(_strip_marks(line))
        if match is None:
            if out:
                out[-1].continuation.append(line)
            continue
        year = int(match["y"])
        out.append(
            RawLine(
                a=int(match["a"]),
                b=int(match["b"]),
                year=year + 2000 if year < 100 else year,
                hour=_hour24(int(match["H"]), match["ampm"]),
                minute=int(match["M"]),
                second=int(match["S"] or 0),
                rest=match["rest"],
            )
        )
    return out


def _naive(raw: RawLine, order: str) -> datetime:
    day, month = (raw.a, raw.b) if order == DMY else (raw.b, raw.a)
    return datetime(raw.year, month, day, raw.hour, raw.minute, raw.second)


def _backwards(raws: list[RawLine], order: str) -> int | None:
    """How often the timestamps go backwards in this order; None if a date is invalid."""
    try:
        moments = [_naive(raw, order) for raw in raws]
    except ValueError:
        return None
    return sum(1 for earlier, later in zip(moments, moments[1:]) if later < earlier)


def decide_order(raws: list[RawLine], forced: str | None = None) -> str:
    """The date order: the operator's, else a field over 12, else the monotonic one."""
    if forced:
        return forced
    first_over = any(raw.a > 12 for raw in raws)
    second_over = any(raw.b > 12 for raw in raws)
    if first_over and second_over:
        raise Refused(
            EXIT_CHAT,
            "the dates contradict each other: both fields go over 12; "
            "pass --date-order dmy|mdy",
        )
    if first_over:
        return DMY
    if second_over:
        return MDY
    if all(raw.a == raw.b for raw in raws):
        return DMY  # every date reads the same either way
    dmy, mdy = _backwards(raws, DMY), _backwards(raws, MDY)
    if dmy is not None and (mdy is None or dmy < mdy):
        return DMY
    if mdy is not None and (dmy is None or mdy < dmy):
        return MDY
    raise Refused(
        EXIT_CHAT, "cannot tell day-first from month-first dates; pass --date-order dmy|mdy"
    )


def _attachments_and_text(text: str, dialect: str) -> tuple[list[dict], str]:
    attachments = [{"name": name, "omitted": False} for name in _IOS_ATTACHED_RE.findall(text)]
    text = _IOS_ATTACHED_RE.sub("", text)
    if dialect == ANDROID:
        head, _, tail = text.partition("\n")
        found = _ANDROID_ATTACHED_RE.fullmatch(head.strip())
        if found:
            attachments.append({"name": found["name"].strip(), "omitted": False})
            text = tail
    first = text.split("\n", 1)[0].strip()
    if _OMITTED_RE.fullmatch(first):
        attachments.append({"name": None, "omitted": True})
        text = text.split("\n", 1)[1] if "\n" in text else ""
    return attachments, text.strip()


def classify(raw: RawLine, dialect: str) -> dict:
    """One message from a header line: sender, kind, text, attachments, edited."""
    rest = raw.rest
    if raw.continuation:
        rest = rest + "\n" + "\n".join(raw.continuation)
    sender, sep, text = rest.partition(": ")
    if not sep:
        # Android's system lines carry no sender.
        return {"from": None, "kind": "system", "text": rest.strip(), "attachments": [], "edited": False}
    marked = text.startswith(LRM)
    text = text.lstrip(_LEADING_MARKS)
    edited = False
    if text.rstrip().endswith(_EDITED_SUFFIX):
        # iOS puts U+200E before the marker too.
        text = text.rstrip()[: -len(_EDITED_SUFFIX)].rstrip(" " + _LEADING_MARKS)
        edited = True
    if text.strip().rstrip(".").lower() in _DELETED:
        return {"from": sender, "kind": "deleted", "text": "", "attachments": [], "edited": edited}
    attachments, body = _attachments_and_text(text, dialect)
    if dialect == IOS and marked and not attachments:
        # iOS marks its system lines with U+200E, under the chat's own name.
        return {"from": None, "kind": "system", "text": body, "attachments": [], "edited": False}
    return {"from": sender, "kind": "message", "text": body, "attachments": attachments, "edited": edited}


def _message_id(message: dict, seen: dict[str, int]) -> str:
    names = [a["name"] or "" for a in message["attachments"]]
    key = "\x1f".join([message["date"], message["from"] or "", message["text"], *names])
    digest = hashlib.sha256(key.encode("utf-8")).hexdigest()[:16]
    seen[digest] = seen.get(digest, 0) + 1
    return f"wa-{digest}" if seen[digest] == 1 else f"wa-{digest}-{seen[digest]}"


def parse_chat(text: str, tz: ZoneInfo, forced_order: str | None = None) -> dict:
    """The chat text -> the dialect, the date order and the messages, in UTC."""
    lines = text.split("\n")
    dialect = detect_dialect(lines)
    raws = split_lines(text, dialect)
    order = decide_order(raws, forced_order)
    messages, seen = [], {}
    for raw in raws:
        try:
            local = _naive(raw, order).replace(tzinfo=tz)
        except ValueError as exc:
            raise Refused(EXIT_CHAT, f"a date is invalid in the {order} order") from exc
        message = classify(raw, dialect)
        message["date"] = local.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        message["id"] = _message_id(message, seen)
        messages.append(message)
    return {"dialect": dialect, "date_order": order, "messages": messages}


# --- output ------------------------------------------------------------------


def canonical_json(obj) -> bytes:
    return json.dumps(obj, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode("utf-8")


def _write_private(path: Path, data: bytes) -> None:
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        os.write(fd, data)
        os.fsync(fd)
    finally:
        os.close(fd)
    os.chmod(path, 0o600)


def _fsync_dir(path: Path) -> None:
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def build_manifest(run_id: str, chat_sha256: str) -> dict:
    """The source manifest `scripts/lake_ingest.py` loads. The source string
    names the chat text's hash, never the chat."""
    return {
        "dataset_id": DATASET_ID,
        "source": f"{SOURCE} {chat_sha256[:12]} run {run_id}",
        "records": [
            {
                "path": EXPORT_NAME,
                "mime": "application/json",
                "kind": "message_export",
                "sensitivity": "high",
            }
        ],
    }


def write_run(staging: Path, run_id: str, document: dict, chat_sha256: str) -> Path:
    """Write the export and its manifest; the run dir appears only when complete."""
    runs = staging / "runs"
    runs.mkdir(mode=0o700, parents=True, exist_ok=True)
    final = runs / run_id
    if final.exists():
        raise Refused(EXIT_EXISTS, f"run {run_id} already exists")
    partial = runs / f".{run_id}.{os.getpid()}.partial"
    if partial.exists():
        shutil.rmtree(partial)
    partial.mkdir(mode=0o700)
    _write_private(partial / EXPORT_NAME, canonical_json(document))
    manifest = build_manifest(run_id, chat_sha256)
    _write_private(partial / MANIFEST_NAME, json.dumps(manifest, indent=1).encode("utf-8"))
    _fsync_dir(partial)
    os.rename(partial, final)
    _fsync_dir(runs)
    return final


def summarize(parsed: dict) -> dict:
    """Counts only: never a name, a text or an attachment name."""
    messages = parsed["messages"]
    kinds = {
        f"kind_{kind}": sum(1 for m in messages if m["kind"] == kind)
        for kind in ("message", "system", "deleted")
    }
    attachments = [a for m in messages for a in m["attachments"]]
    dates = sorted(m["date"] for m in messages)
    return {
        "messages": len(messages),
        **kinds,
        "senders": len({m["from"] for m in messages if m["from"] is not None}),
        "attachments": sum(1 for a in attachments if not a["omitted"]),
        "omitted_media": sum(1 for a in attachments if a["omitted"]),
        "edited": sum(1 for m in messages if m["edited"]),
        "first": dates[0] if dates else None,
        "last": dates[-1] if dates else None,
        "dialect": parsed["dialect"],
        "date_order": parsed["date_order"],
    }


def _summary_line(summary: dict) -> str:
    return " ".join(f"{key}={value}" for key, value in summary.items())


def _warn_if_open(path: Path, want: int, what: str) -> None:
    mode = stat.S_IMODE(path.stat().st_mode)
    if mode & 0o077:
        print(f"warning: {what} is mode {mode:o}; keep it {want:o}", file=sys.stderr)


def run(args: argparse.Namespace, now: datetime | None = None) -> int:
    try:
        tz = ZoneInfo(args.tz)
    except (ZoneInfoNotFoundError, ValueError):
        raise Refused(EXIT_CONFIG, "--tz is not an IANA time zone (e.g. Europe/Berlin)") from None
    zip_path = Path(args.zip)
    if not zip_path.is_file():
        raise Refused(EXIT_ZIP, "the zip is not a file")
    _warn_if_open(zip_path, 0o600, "the zip")
    text, chat_sha256 = read_chat(zip_path, args.member)
    parsed = parse_chat(text, tz, args.date_order)
    summary = summarize(parsed)
    if args.dry_run:
        print(f"whatsapp_parse: dry run, nothing written: {_summary_line(summary)}")
        return 0
    now = now or datetime.now(timezone.utc)
    run_id = f"{now.strftime('%Y%m%dT%H%M%SZ')}-{chat_sha256[:12]}"
    staging = Path(args.staging)
    staging.mkdir(mode=0o700, parents=True, exist_ok=True)
    _warn_if_open(staging, 0o700, "the staging directory")
    document = {
        "format": EXPORT_FORMAT,
        "parsed_at": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "chat_sha256": chat_sha256,
        "tz": args.tz,
        "dialect": parsed["dialect"],
        "date_order": parsed["date_order"],
        "messages": parsed["messages"],
    }
    final = write_run(staging, run_id, document, chat_sha256)
    print(f"whatsapp_parse: run_id={run_id} dir={final} {_summary_line(summary)}")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("zip", help="the export zip, e.g. /data/whatsapp/<export>.zip")
    parser.add_argument("--tz", required=True, help="the phone's IANA time zone, e.g. Europe/Berlin")
    parser.add_argument("--date-order", choices=(DMY, MDY), help="only when detection refuses")
    parser.add_argument("--member", help="the chat text member, when the zip names it otherwise")
    parser.add_argument("--dry-run", action="store_true", help="parse and print counts; write nothing")
    parser.add_argument("--staging", default=str(STAGING_DIR), help="where runs/<run id>/ goes")
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        return run(args)
    except Refused as exc:
        print(f"whatsapp_parse: refused: {exc}", file=sys.stderr)
        return exc.code
    except Exception as exc:  # noqa: BLE001 - the last resort, by design
        # Any other failure: its class name only, never its message or a
        # traceback, which can quote what this program read (c83662, after
        # the ids-counts-class-names rule of c76709).
        print(f"whatsapp_parse: failed: {type(exc).__name__}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
