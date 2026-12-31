"""Promote verified uploads from landing into raw: catalog, encrypt by sensitivity, clean up.

DATA_LAKE_DESIGN.md §2 (raw blobs + blob catalog), §8.6 (connector ledger),
§9 (layer 2 envelope encryption). Task **#9758** (`#9546-A2`), child E2 of the
explorer-upload epic #4121 (`#9546`, child E). Design: #9546 c59561/c59562.

Why this exists
----------------
#9547 (child C, aspirant-explorer) lands an uploaded file's assembled bytes and
a manifest at ``uploads/<upload_id>/`` in the landing bucket, through a
write-only key (#9545/B) that cannot read what it just wrote. Nothing reads
that bucket back into the durable, catalogued lake — this is that reader.

Mirrors `lake_ingest.py`'s shape deliberately: the same fail-closed KEK
pre-flight, the same catalog-row-is-the-commit-marker ordering, the same
partial-run-on-one-bad-record tolerance. It differs in two ways a real-file
loader does not have to: the claimed digest is untrusted until re-verified
(an upload is attacker-reachable in a way a local manifest path is not), and a
`high` object is wrapped by streaming through a `/scratch` spool rather than
built in memory (#9546-A1), because an upload can be gigabytes and this
process holds only one chunk at a time.

The staged layout and the manifest schema are documented in
`docs/data-lake-design/STAGING_PROMOTION.md`.

The three properties worth reading the code for (same as `lake_ingest.py`)
----------------------------------------------------------------------------
**1. Fail closed, twice.** Every staged manifest is read in a pre-flight pass
before any object GET; if any resolves to `high` and no KEK is loaded, the
whole run refuses and writes nothing, with a `failed` ledger row.

**2. The catalog row is the commit marker.** The object is written to raw
(copied, or encrypted-and-PUT) *then* the `asset_inventory` row is written,
*then* the staged object and its manifest are deleted. A crash between any two
steps leaves evidence a re-run can act on: between PUT and row, an orphan
raw object that a same-day re-run's re-PUT (same key) repairs, and that a
later day's re-run leaves behind as an object no row names; between
row and delete, a staged duplicate the next run's skip-and-clean step removes.

**3. One bad upload does not lose the rest.** A hash mismatch, an unreadable
manifest, or a truncated spool is recorded by `upload_id` and stepped over;
the run finishes `partial`.

Usage
-----
    python scripts/lake_promote_staging.py [--dry-run] [--normal-only]

    scripts/lake-skeleton.sh promote [--dry-run]                 # keyed, via the container
    scripts/lake-skeleton.sh promote --normal-only [--dry-run]   # no key; the 5-minute cron
"""

from __future__ import annotations

import argparse
import contextlib
import hashlib
import hmac
import json
import os
import re
import sys
import tempfile
import time
import uuid
from datetime import datetime, timezone
from typing import Any

# Mirrors lake_ingest.py: the envelope machinery and the catalog contract live
# beside this script on disk, and mounted at /work/kek and /work/lake in the
# client container. Imported, never re-derived.
_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(_HERE, "kek"))
sys.path.insert(0, os.path.join(_HERE, "lake"))

from envelope_store import encrypt_for_storage_stream  # noqa: E402
from kek_loader import (  # noqa: E402
    ENV_KEK_FINGERPRINT,
    ENV_KEK_HEX,
    fingerprint,
    load_kek_from_env,
    load_kek_from_file,
)

import catalog  # noqa: E402
import catalog_lock  # noqa: E402
import drive_place  # noqa: E402
from drive_records import FILE, DriveRecords, DriveRefused, InTrash, NoDriveRecords  # noqa: E402
import layout  # noqa: E402

# lake_ingest.py owns the DuckDB catalog-store wrapper (ensure_tables' schema-
# drift guard, the skip-set reader, add_asset/add_run); this is the same
# asset_inventory + ingest_runs contract, so this runner reuses it rather than
# carrying a second copy that could drift from the first (#4270's whole point).
sys.path.insert(0, _HERE)
from lake_ingest import CatalogSchemaError, DuckDBCatalogStore, _NullStore  # noqa: E402

#: Recorded in every `ingest_runs` row this writer produces.
RUNNER_VERSION = "lake-promote-staging-1.0.0"

DEFAULT_KEK_VERSION = 1

#: The landing layout this runner reads and deletes: uploads/<upload_id>/.
#: See STAGING_PROMOTION.md for the full contract, and scripts/lake/layout.py
#: for the raw keys it writes.
LANDING_PREFIX = layout.LANDING_UPLOAD_PREFIX
OBJECT_NAME = "object"
MANIFEST_NAME = "manifest.json"

#: The promotion SWEEP's own ledger dataset_id. A single run can promote
#: uploads from several intake buckets (several real "datasets"); each
#: promoted asset_inventory row keeps its own per-bucket dataset_id
#: (`explorer-upload:<bucket>`) instead. See STAGING_PROMOTION.md.
PROMOTION_DATASET_ID = "explorer-staging"

REQUIRED_MANIFEST_FIELDS = (
    "claimed_sha256", "bucket", "sensitivity", "source_filename", "mime",
    "size_bytes", "upload_time",
)

#: #9547's own bucket -> sensitivity map, duplicated here (security review of
#: this PR, c63351): the map is applied once at upload time (#9547) but this
#: runner is the last check before raw, and a manifest's own `sensitivity`
#: field is exactly as untrusted as its `claimed_sha256` — both are written by
#: the same caller. An upload promotes under the STRICTER of its declared
#: sensitivity and this map, never the looser one. An unrecognised bucket maps
#: to `high`, matching `catalog.resolve_sensitivity`'s own fail-closed default.
BUCKET_SENSITIVITY = {
    "photos": catalog.SENSITIVITY_HIGH,
    "finance": catalog.SENSITIVITY_HIGH,
    "medical": catalog.SENSITIVITY_HIGH,
    "docs": catalog.SENSITIVITY_NORMAL,
    "general": catalog.SENSITIVITY_NORMAL,
}

#: `claimed_sha256` must look like a sha256 hex digest before it is ever used
#: as a dict key or a blob-key component (security review c63351).
_SHA256_HEX_RE = re.compile(r"^[0-9a-f]{64}$")

#: Streamed-read chunk size for both the verify pass and the encrypt pass.
#: Bounds resident memory near one chunk regardless of object size (#9546-A1).
STREAM_CHUNK = 8 * 1024 * 1024


class ManifestError(ValueError):
    """A staged manifest is missing, unreadable, or incomplete.

    Recorded per-upload and stepped over — a bad manifest does not abort the
    run, matching `lake_ingest.py`'s "one bad record" tolerance.
    """


class MissingKekError(RuntimeError):
    """A staged `high` upload must be promoted and no KEK is loaded.

    Deliberately NOT a per-upload failure: a systemic refusal aborts the whole
    run before any object is touched, because continuing would refuse every
    remaining `high` upload one at a time and promote none of them.
    """


class SpoolMismatchError(RuntimeError):
    """The bytes actually streamed into the `/scratch` spool do not match the
    claimed digest — a second, independent check of the same property
    `verify_staged_object` already checked once, closing the gap between that
    read and this one."""


class CopyMismatchError(RuntimeError):
    """The raw copy of a `normal` object, re-hashed after `copy_object`,
    does not match the claimed digest (security review c63351).

    `verify_staged_object`'s read and the server-side copy are two separate
    moments; anything that overwrites the staged object in between is copied
    under the content address of the bytes it replaced. Re-hashing the
    DESTINATION closes this: the uploader's key cannot write raw, so that
    read is final regardless of what happened to the landing copy.
    """


def _kind_for(mime: str) -> str:
    """A coarse `kind` from the uploaded file's MIME type. Mirrors
    `lake_ingest.py::_kind_for` — duplicated rather than imported because it is
    six lines and importing a leading-underscore name across scripts is a
    worse coupling than the duplication."""
    if mime.startswith("image/"):
        return "image"
    if mime.startswith("audio/"):
        return "audio"
    if mime.startswith("video/"):
        return "video"
    if mime.startswith("text/") or mime in ("application/pdf", "application/msword"):
        return "document"
    return "blob"


def _dataset_id(manifest: dict[str, Any]) -> str:
    """Each promoted row's dataset: the explorer bucket the upload came through."""
    return f"explorer-upload:{manifest['bucket']}"


def _raw_key(manifest: dict[str, Any], promoted: datetime, digest: str) -> str:
    """<source>/<yyyy>/<mm>/<dd>/<sha256> in the raw bucket, dated by promotion."""
    return layout.raw_key(_dataset_id(manifest), promoted, digest)


def _object_key(upload_id: str) -> str:
    return layout.landing_object_key(upload_id, OBJECT_NAME)


def _manifest_key(upload_id: str) -> str:
    return layout.landing_object_key(upload_id, MANIFEST_NAME)


# --------------------------------------------------------------------------
# Staged uploads — what is waiting, and what each one claims about itself.
# --------------------------------------------------------------------------


def list_staged_uploads(s3, landing_bucket: str) -> list[str]:
    """Every `upload_id` with a staged object today, sorted for a stable order.

    One listing call (paginated), not a per-upload existence probe: `Delimiter`
    groups keys under `uploads/<upload_id>/` into one `CommonPrefixes`
    entry per upload, which is the "list of folders" a raw key listing does
    not give directly.
    """
    upload_ids = []
    paginator = s3.get_paginator("list_objects_v2")
    for page in paginator.paginate(Bucket=landing_bucket, Prefix=LANDING_PREFIX, Delimiter="/"):
        for entry in page.get("CommonPrefixes") or []:
            upload_id = entry["Prefix"][len(LANDING_PREFIX):].rstrip("/")
            if upload_id:
                upload_ids.append(upload_id)
    return sorted(upload_ids)


def read_manifest(s3, landing_bucket: str, upload_id: str) -> dict[str, Any]:
    """The staged manifest for `upload_id`, validated against the contract.

    Validated up front — same reasoning as `lake_ingest.load_manifest`: a
    malformed manifest found here costs one line in the failure list; found
    mid-promotion it costs a half-finished object.
    """
    try:
        body = s3.get_object(Bucket=landing_bucket, Key=_manifest_key(upload_id))["Body"].read()
    except Exception as exc:  # noqa: BLE001 - any backend error means "not readable"
        raise ManifestError(f"upload {upload_id}: cannot read manifest: {exc}") from exc
    try:
        raw = json.loads(body)
    except (json.JSONDecodeError, UnicodeDecodeError) as exc:
        raise ManifestError(f"upload {upload_id}: manifest is not valid JSON: {exc}") from exc
    if not isinstance(raw, dict):
        raise ManifestError(f"upload {upload_id}: manifest must be a JSON object")
    missing = [field for field in REQUIRED_MANIFEST_FIELDS if field not in raw]
    if missing:
        raise ManifestError(f"upload {upload_id}: manifest missing required field(s) {missing}")

    # Type/format validation (security review c63351): a manifest is as
    # untrusted as the upload it describes. Catching a malshaped field here,
    # where it is one failed upload, is the whole point — the alternative is
    # discovering it as a TypeError on `in known` or an AttributeError on
    # `.startswith()` after raw has already been written.
    if not isinstance(raw["claimed_sha256"], str) or not _SHA256_HEX_RE.match(raw["claimed_sha256"]):
        raise ManifestError(
            f"upload {upload_id}: claimed_sha256 is not a 64-character hex digest: "
            f"{raw['claimed_sha256']!r}"
        )
    for field in ("bucket", "sensitivity", "source_filename", "mime", "upload_time"):
        if not isinstance(raw[field], str) or not raw[field]:
            raise ManifestError(f"upload {upload_id}: {field} must be a non-empty string, got {raw[field]!r}")
    if not isinstance(raw["size_bytes"], int) or isinstance(raw["size_bytes"], bool) or raw["size_bytes"] < 0:
        raise ManifestError(f"upload {upload_id}: size_bytes must be a non-negative integer, got {raw['size_bytes']!r}")
    return raw


def resolve_upload_sensitivity(manifest: dict[str, Any]) -> tuple[str, str]:
    """The sensitivity an upload promotes under, and why.

    The STRICTER of the manifest's own declared `sensitivity` (fail-closed via
    `catalog.resolve_sensitivity`) and `BUCKET_SENSITIVITY[bucket]` — never the
    looser one (security review c63351). Both inputs come from the same
    untrusted manifest; a writer that declares `normal` for a `medical` upload
    must not get a plaintext write just because it said so.
    """
    declared, declared_source = catalog.resolve_sensitivity(manifest["sensitivity"])
    mapped = BUCKET_SENSITIVITY.get(manifest["bucket"], catalog.SENSITIVITY_HIGH)
    if mapped == catalog.SENSITIVITY_HIGH and declared != catalog.SENSITIVITY_HIGH:
        return catalog.SENSITIVITY_HIGH, f"defaulted:bucket_map_overrides:{manifest['bucket']}"
    return declared, declared_source


def manifests_need_kek(manifests: dict[str, dict[str, Any]]) -> bool:
    """Would promoting these manifests write at least one `high` blob?

    Answerable without a single object GET, which is what makes the pre-flight
    refusal possible before any byte moves.
    """
    return any(
        resolve_upload_sensitivity(m)[0] == catalog.SENSITIVITY_HIGH
        for m in manifests.values()
    )


# --------------------------------------------------------------------------
# Verify — the claimed digest is untrusted until a streamed re-read confirms it.
# --------------------------------------------------------------------------


def verify_staged_object(s3, landing_bucket: str, upload_id: str, claimed_sha256: str) -> tuple[bool, int]:
    """Stream the staged object once, hash it, compare to the claim.

    Returns `(matches, actual_size_bytes)`. The size is the REAL byte count
    observed on this read, never the manifest's declared `size_bytes` — the
    same "size_bytes is of the bytes actually handled" property
    `lake_ingest.py` keeps for its own records.
    """
    body = s3.get_object(Bucket=landing_bucket, Key=_object_key(upload_id))["Body"]
    digest = hashlib.sha256()
    total = 0
    while True:
        chunk = body.read(STREAM_CHUNK)
        if not chunk:
            break
        digest.update(chunk)
        total += len(chunk)
    return digest.hexdigest() == claimed_sha256, total


# --------------------------------------------------------------------------
# Promote — normal via server-side copy; high via a streamed /scratch spool.
# --------------------------------------------------------------------------


def promote_normal(s3, landing_bucket: str, bucket: str, upload_id: str, digest: str, *, key: str) -> str:
    """Server-side copy: raw is the destination, this process is never in
    the data path for the bytes themselves.

    `verify_staged_object`'s earlier read and this copy are two separate
    moments on the landing side, so the copy is re-verified at its
    DESTINATION afterward (security review c63351): the uploader's key
    cannot write raw, so a hash of the raw object is final regardless
    of what happened to the landing copy in between. A mismatch deletes the
    raw object and raises — nothing is left half-promoted.
    """
    s3.copy_object(
        Bucket=bucket, Key=key,
        CopySource={"Bucket": landing_bucket, "Key": _object_key(upload_id)},
    )
    verify_body = s3.get_object(Bucket=bucket, Key=key)["Body"]
    actual = hashlib.sha256()
    while True:
        chunk = verify_body.read(STREAM_CHUNK)
        if not chunk:
            break
        actual.update(chunk)
    if actual.hexdigest() != digest:
        s3.delete_object(Bucket=bucket, Key=key)
        raise CopyMismatchError(
            f"upload {upload_id}: the raw copy does not match the claimed sha256 "
            f"— the staged object changed between verify and copy; the raw object "
            f"was deleted and nothing was catalogued"
        )
    return key


def promote_high(
    s3, landing_bucket: str, bucket: str, upload_id: str, claimed_sha256: str,
    kek: bytes, kek_version: int, spool_dir: str, *, key: str,
) -> tuple[str, str]:
    """Stream-encrypt the staged object into a `/scratch` spool, re-verify the
    digest against the bytes actually streamed, then PUT the spool.

    Plaintext never touches an unencrypted disk: the spool directory is on
    `/scratch` (LUKS at rest, per KEK_CEREMONY.md), and it holds ciphertext —
    `encrypt_for_storage_stream` writes `dst` the AOBJ bytes, never the
    plaintext chunks it reads from `src`.
    """
    digest = hashlib.sha256()
    fd, spool_path = tempfile.mkstemp(dir=spool_dir, prefix=f"promote-{upload_id}-")
    try:
        with os.fdopen(fd, "wb") as spool:
            body = s3.get_object(Bucket=landing_bucket, Key=_object_key(upload_id))["Body"]
            _total, wrapped_dek_b64 = encrypt_for_storage_stream(
                body, spool, kek, kek_version, plaintext_hash=digest
            )
        if digest.hexdigest() != claimed_sha256:
            raise SpoolMismatchError(
                f"upload {upload_id}: the bytes streamed into the spool do not match "
                f"the claimed sha256 (checked independently of the earlier verify pass)"
            )
        with open(spool_path, "rb") as spool_read:
            s3.put_object(Bucket=bucket, Key=key, Body=spool_read)
    finally:
        os.unlink(spool_path)
    return key, wrapped_dek_b64


# --------------------------------------------------------------------------
# The run.
# --------------------------------------------------------------------------


def new_run_id(now: datetime) -> str:
    return f"PROMOTE-{now.strftime('%Y%m%dT%H%M%SZ')}-{uuid.uuid4().hex[:8]}"


def promote(
    *,
    s3,
    landing_bucket: str,
    bucket: str,
    store,
    kek: bytes | None = None,
    kek_version: int = DEFAULT_KEK_VERSION,
    spool_dir: str = "/scratch-spool",
    now: datetime | None = None,
    run_id: str | None = None,
    dry_run: bool = False,
    normal_only: bool = False,
    high_only: bool = False,
    catalog_lock=None,
    ensure_tables: bool = True,
    drive=None,
    place: bool = False,
) -> dict[str, Any]:
    """Promote staged uploads under the catalog lock, and write the run to the ledger.

    ``catalog_lock`` is the one lock every promotion takes (system_3 #14737,
    `scripts/lake/catalog_lock.py`): a context manager held around the whole
    run, from the catalog's first read to its last write, so a keyed run, a
    normal-only run and a stop-window verb never overlap. `_run` passes one
    for every run that can commit; a dry run commits nothing and takes none.
    `None` is for the tests and the synthetic skeleton.

    ``high_only`` is the keyed promoter's mode (`promote_keyed`). It is the
    mirror of ``normal_only``: every upload that does not resolve ``high`` is
    counted in ``left_for_normal_run`` and stepped over before any GET of its
    object, so it stays staged for the normal-only cron. The promoter's key
    can write raw but not read it back (#14736), and the ``normal`` path reads
    its copy back, so letting one through would leave an orphan in raw on
    every run (security c95659 condition 1).

    ``ensure_tables`` False skips `store.ensure_tables()`; the keyed path has
    already run `store.check_tables()`, because its role may not create.

    ``drive`` is the drive's records (system_3 #14179, `drive_records.py`):
    each upload's row is taken and filed through it, before its copy. A run
    that writes must be handed one, so a caller that forgot it fails here
    rather than promoting uploads past their records (C5.2); a dry run
    checks no destination and takes `NoDriveRecords`. ``place`` runs the
    placer (`drive_place.py`) after the loop, inside the lock; only the
    normal-only cron's run, which holds the owner's DSN, sets it.
    """
    if normal_only and high_only:
        raise ValueError("normal_only and high_only are opposite modes; pass at most one")
    if drive is None:
        if not dry_run:
            raise ValueError("a run that writes needs the drive's records (drive=)")
        drive = NoDriveRecords()
    if place and dry_run:
        raise ValueError("a dry run places nothing")
    lock = catalog_lock if catalog_lock is not None else contextlib.nullcontext()
    with lock:
        return _promote_body(
            s3=s3, landing_bucket=landing_bucket, bucket=bucket, store=store, kek=kek,
            kek_version=kek_version, spool_dir=spool_dir, now=now, run_id=run_id,
            dry_run=dry_run, normal_only=normal_only, high_only=high_only,
            ensure_tables=ensure_tables, drive=drive, place=place,
        )


def _promote_body(
    *,
    s3,
    landing_bucket: str,
    bucket: str,
    store,
    kek: bytes | None,
    kek_version: int,
    spool_dir: str,
    now: datetime | None,
    run_id: str | None,
    dry_run: bool,
    normal_only: bool,
    high_only: bool,
    ensure_tables: bool,
    drive,
    place: bool,
) -> dict[str, Any]:
    """Promote every staged upload, and write the run to the ledger.

    Returns a summary dict (the same numbers the ledger row carries, plus the
    per-upload detail the ledger has no column for). Raises `MissingKekError`
    *after* writing a `failed` ledger row — same reasoning as `lake_ingest.py`:
    a run that refused must be visible in the ledger.

    ``normal_only`` is the unattended mode the 5-minute cron runs (system_3
    #12233, the operator's c75905 on #11558). It takes no key, so a ``kek``
    passed with it is a caller error. Every upload that resolves to ``high``
    is counted in ``waiting_for_key`` and stepped over before any GET of its
    object, so it stays staged and unread; that includes an upload from a
    bucket this runner does not know, which resolves to ``high`` by the
    fail-closed map. ``normal`` uploads promote exactly as in a keyed run.
    It writes a ledger row only when it changed the lake: an upload promoted,
    or a staged duplicate cleaned. A run that found nothing, only uploads
    waiting for the key, or only uploads that failed again writes none, so
    the connector ledger is not buried under a row every 5 minutes.
    """
    if normal_only and kek is not None:
        raise ValueError("the normal-only mode takes no key")
    now = now or datetime.now(timezone.utc)
    run_id = run_id or new_run_id(now)
    promoted_at = now.strftime("%Y-%m-%d %H:%M:%S")
    started = time.monotonic()

    if ensure_tables:
        store.ensure_tables()
    known = store.known_sha256()

    summary: dict[str, Any] = {
        "run_id": run_id,
        "dataset_id": PROMOTION_DATASET_ID,
        "uploads_seen": 0,
        "written_high": 0,
        "written_normal": 0,
        "skipped": 0,
        "failed": [],
        "bytes_promoted": 0,
        "waiting_for_key": 0,
        "left_for_normal_run": 0,
        "in_trash": 0,
        "placed": 0,
        "place_left": 0,
        "place_failed": [],
        "dry_run": dry_run,
        "normal_only": normal_only,
        "high_only": high_only,
        "ledger_row": False,
    }

    def finish(status: str, reason: str | None = None) -> dict[str, Any]:
        summary["status"] = status
        summary["failure_reason"] = reason
        summary["duration_seconds"] = round(time.monotonic() - started, 3)
        changed = summary["written_normal"] or summary["written_high"] or summary["skipped"]
        # Both unattended modes (the 5-minute cron and the keyed promoter's
        # loop) write a row only when they changed the lake.
        unattended = normal_only or high_only
        if not dry_run and (changed or not unattended):
            summary["ledger_row"] = True
            store.add_run(
                catalog.run_row(
                    run_id=run_id,
                    source="explorer-staging-promotion",
                    started_on=promoted_at,
                    duration_seconds=summary["duration_seconds"],
                    files_seen=summary["uploads_seen"],
                    bytes_ingested=summary["bytes_promoted"],
                    status=status,
                    dataset_id=PROMOTION_DATASET_ID,
                    runner_version=RUNNER_VERSION,
                    kek_version=kek_version if summary["written_high"] else None,
                    objects_high=summary["written_high"],
                    objects_normal=summary["written_normal"],
                    failure_reason=reason,
                )
            )
        return summary

    upload_ids = list_staged_uploads(s3, landing_bucket)
    summary["uploads_seen"] = len(upload_ids)

    manifests: dict[str, dict[str, Any]] = {}
    for upload_id in upload_ids:
        try:
            manifests[upload_id] = read_manifest(s3, landing_bucket, upload_id)
        except ManifestError as exc:
            summary["failed"].append(
                {"upload_id": upload_id, "error": str(exc), "error_class": type(exc).__name__}
            )

    # --- pre-flight: refuse the whole run before touching a single object ---
    # Not in the normal-only mode, which never promotes a `high` upload: it
    # steps over each one below, before any GET of its object.
    if kek is None and not normal_only and manifests_need_kek(manifests):
        finish(catalog.RUN_STATUS_FAILED, catalog.REASON_NO_KEK)
        # finish() writes no ledger row on a dry run, so only a real run may
        # point at one.
        outcome = (
            "This was a dry run: nothing was written, and no ledger row was recorded."
            if dry_run
            else f"No object was written; run {run_id} is in the ledger as failed."
        )
        raise MissingKekError(
            "refusing to promote: at least one staged upload declares "
            "sensitivity=high (or defaults to it under the fail-closed intake "
            f"rule) and no KEK is loaded. Set {ENV_KEK_HEX} to the off-cell "
            f"grouped hex (never on disk). {outcome}"
        )

    for upload_id, manifest in manifests.items():
        # One drive transaction per upload: whatever the last one left open
        # (a `continue` below) ends here, before the next row is taken.
        drive.rollback()
        claimed_sha256 = manifest["claimed_sha256"]

        sensitivity, sensitivity_source = resolve_upload_sensitivity(manifest)
        is_high = sensitivity == catalog.SENSITIVITY_HIGH

        if normal_only and is_high:
            # Ahead of the duplicate clean-up below as well: this mode leaves
            # a `high` upload exactly as it found it, objects and manifest.
            summary["waiting_for_key"] += 1
            continue

        if high_only and not is_high:
            # The mirror, for the keyed promoter (security c95659 condition 1):
            # ahead of the duplicate clean-up and of every object GET, so a
            # `normal` upload is left exactly as found, for the normal-only cron.
            summary["left_for_normal_run"] += 1
            continue

        # The drive (system_3 #14179; report 1380 C5.1 to C5.3): take the
        # upload's row before any object is read, and hold it until the
        # catalog row is written. A row in Trash is not promoted, and an
        # invalid destination is a failure with its reason; either way the
        # upload stays staged. Nothing from the drive reaches the storage
        # key, the dataset_id or the sensitivity: they come from the
        # manifest below, exactly as before, and the drive returns no name.
        try:
            state, _item = drive.take(upload_id, claimed_sha256)
        except InTrash:
            summary["in_trash"] += 1
            continue
        except DriveRefused as exc:
            _drive_failed(summary, upload_id, exc.reason)
            continue

        if claimed_sha256 in known:
            # Already catalogued — a leftover staged duplicate from a run that
            # crashed between the row and the delete (property 2). The next
            # run's job is to finish that delete, not re-promote.
            #
            # Every mode that writes reads the bytes first, and so does the
            # normal-only dry run (security c80736 on #12233): the manifest is
            # untrusted, so an upload that merely claims a catalogued hash must
            # not vanish, and must not be filed in the drive under a digest
            # nobody read (security R1 on PR 202, c99803; c97280's "the commit
            # only after the copy has confirmed it"). It stays staged, its row
            # stays waiting, and it is counted as failed. A plain dry run
            # neither files nor deletes, so it reads nothing here.
            if normal_only or not dry_run:
                try:
                    matched, _size = verify_staged_object(s3, landing_bucket, upload_id, claimed_sha256)
                    if not matched:
                        raise ValueError("claimed sha256 does not match the staged object's bytes")
                except Exception as exc:  # noqa: BLE001 - one bad upload, not the whole run
                    summary["failed"].append({
                        "upload_id": upload_id, "error": f"{type(exc).__name__}: {exc}",
                        "error_class": type(exc).__name__,
                    })
                    continue
            if not dry_run:
                # A catalogued file still waiting in the drive: a run stopped
                # between its catalog row and the drive's commit. File it now,
                # before the staged copy goes, so it is never gone unfiled.
                if state in FILE:
                    try:
                        drive.file(upload_id, claimed_sha256)
                    except DriveRefused as exc:
                        drive.rollback()
                        _drive_failed(summary, upload_id, exc.reason)
                        continue
                drive.commit()
                s3.delete_object(Bucket=landing_bucket, Key=_object_key(upload_id))
                s3.delete_object(Bucket=landing_bucket, Key=_manifest_key(upload_id))
            summary["skipped"] += 1
            continue

        if is_high and kek is None:
            drive.rollback()
            # Belt and braces over the pre-flight, as in lake_ingest.py: this
            # reads the resolved decision for the upload actually in hand.
            # NOT inside the broad per-upload guard below — a systemic
            # refusal aborts the whole run, it is never "one failed upload".
            finish(catalog.RUN_STATUS_FAILED, catalog.REASON_NO_KEK)
            raise MissingKekError(
                f"refusing to promote sensitivity=high upload {upload_id} with no KEK loaded"
            )

        # Everything from here is per-upload: ANY exception — a verify
        # mismatch, a spool mismatch, a copy mismatch, or anything this
        # function did not anticipate (a missing staged object, a backend
        # error) — is recorded against this upload_id and the run continues
        # to the next one (property 3; security review c63351 P2, which found
        # several uncaught-exception paths that previously aborted the whole
        # run with no ledger row).
        try:
            matched, actual_size = verify_staged_object(s3, landing_bucket, upload_id, claimed_sha256)
            if not matched:
                raise ValueError("claimed sha256 does not match the staged object's bytes")

            if dry_run:
                known.add(claimed_sha256)
                summary["written_high" if is_high else "written_normal"] += 1
                summary["bytes_promoted"] += actual_size
                continue

            # Filed now, in the held transaction, so the drive's own checks
            # (a name taken at the destination since the take, the one Raw
            # place per file) refuse before a byte moves. Committed only
            # after the catalog row below.
            if state in FILE:
                drive.file(upload_id, claimed_sha256)

            raw_key = _raw_key(manifest, now, claimed_sha256)
            if is_high:
                object_key, wrapped_dek = promote_high(
                    s3, landing_bucket, bucket, upload_id, claimed_sha256, kek, kek_version, spool_dir,
                    key=raw_key,
                )
            else:
                object_key = promote_normal(s3, landing_bucket, bucket, upload_id, claimed_sha256, key=raw_key)
                wrapped_dek = None

            # Row, then delete — the row is the commit marker (property 2);
            # the staged copy is cleanup, not the record of what happened.
            store.add_asset(
                catalog.asset_row(
                    sha256=claimed_sha256,
                    object_key=object_key,
                    source_path=manifest["source_filename"],
                    mime=manifest["mime"],
                    size_bytes=actual_size,
                    kind=_kind_for(manifest["mime"]),
                    sensitivity=sensitivity,
                    sensitivity_source=sensitivity_source,
                    wrapped_dek=wrapped_dek,
                    ingested_at=promoted_at,
                    ingest_run_id=run_id,
                    dataset_id=_dataset_id(manifest),
                    kek_version=kek_version if is_high else None,
                )
            )
            # Catalog row, then the drive's commit, then the stage's clean-up.
            # A stop between the first two leaves the row waiting and the
            # stage in place: the next run files it on the duplicate path.
            drive.commit()
            s3.delete_object(Bucket=landing_bucket, Key=_object_key(upload_id))
            s3.delete_object(Bucket=landing_bucket, Key=_manifest_key(upload_id))

            known.add(claimed_sha256)
            summary["written_high" if is_high else "written_normal"] += 1
            summary["bytes_promoted"] += actual_size
        except DriveRefused as exc:
            drive.rollback()
            _drive_failed(summary, upload_id, exc.reason)
            continue
        except Exception as exc:  # noqa: BLE001 - property 3: one bad upload, not the whole run
            # Anything after file_upload, the copy, its digest, the catalog
            # row, or any other class, undoes the filing at once: the row is
            # back in Landing with no event and no ledger row, and no later
            # upload's commit can carry it (security c97280 on #14179).
            drive.rollback()
            summary["failed"].append({
                "upload_id": upload_id, "error": f"{type(exc).__name__}: {exc}",
                "error_class": type(exc).__name__,
            })
            continue

    drive.rollback()
    if place and drive.can_place:
        # After the loop, and never for a digest a staged manifest still
        # claims: that upload is promotion's to file (plan review c97266 Q1).
        staged = {m["claimed_sha256"] for m in manifests.values()}
        placed = drive_place.place(store, drive, staged)
        summary["placed"] = placed["placed"]
        summary["place_left"] = placed["left"]
        summary["place_failed"] = placed["failed"]

    if summary["failed"]:
        return finish(
            catalog.RUN_STATUS_PARTIAL,
            catalog.partial_reason(len(summary["failed"]), summary["uploads_seen"], "upload", "promoted"),
        )
    return finish(catalog.RUN_STATUS_SUCCESS)


def _drive_failed(summary: dict[str, Any], upload_id: str, reason: str) -> None:
    """One upload not promoted for a drive reason: counted failed, by its
    upload id and its code. Never a name (C6.2). A row found in Trash by
    file_upload's own check is counted in Trash, as take_upload's is."""
    if reason == "in_trash":
        summary["in_trash"] += 1
        return
    summary["failed"].append({
        "upload_id": upload_id, "error": f"drive: {reason}",
        "error_class": "DriveRefused", "reason": reason,
    })


class KekFingerprintError(RuntimeError):
    """The key handed to `promote_keyed` is not the one the ceremony fingerprint names."""


def promote_keyed(
    *,
    s3,
    landing_bucket: str,
    bucket: str,
    store,
    kek: bytes | bytearray,
    expected_fingerprint: str,
    catalog_lock,
    drive,
    kek_version: int = DEFAULT_KEK_VERSION,
    spool_dir: str = "/scratch-spool",
    now: datetime | None = None,
    run_id: str | None = None,
) -> dict[str, Any]:
    """The keyed promoter's one entry (system_3 #14737; #12389 item 4).

    ``expected_fingerprint`` and ``catalog_lock`` have no default, so the
    service cannot reach the optional-fingerprint path `_run` keeps for the
    tests and the synthetic skeleton, nor a run without the lock. The key is
    checked against the fingerprint before any S3 or catalog call. The run
    promotes ``high`` uploads only (``high_only``), and checks the catalog's
    tables rather than creating them, because the ``lake_promoter`` role has
    no DDL (#14736; `layout.py ensure-tables` makes them at `up`).
    """
    if not expected_fingerprint:
        raise KekFingerprintError("no ceremony fingerprint was given; the keyed run refuses")
    if kek is None or len(kek) != 32:
        raise KekFingerprintError("the keyed run needs the 32-byte key")
    got = fingerprint(bytes(kek)).lower()
    if not hmac.compare_digest(got, expected_fingerprint.strip().lower()):
        raise KekFingerprintError("the key's fingerprint does not match the ceremony fingerprint")
    store.check_tables()
    return promote(
        s3=s3, landing_bucket=landing_bucket, bucket=bucket, store=store, kek=bytes(kek),
        kek_version=kek_version, spool_dir=spool_dir, now=now, run_id=run_id,
        high_only=True, catalog_lock=catalog_lock, ensure_tables=False, drive=drive,
    )


def count_high_waiting(s3, landing_bucket: str) -> tuple[int, list[str]]:
    """How many staged uploads resolve ``high``, and the ids whose manifest failed.

    Landing reads only (the listing and each manifest), never an object GET:
    the keyed promoter writes this count to `lake_promoter_state` whether or
    not it holds the key, so the operator's line can say uploads wait. A
    manifest that cannot be read is not counted, and its id is returned so the
    caller can log it by id alone.
    """
    waiting, unreadable = 0, []
    for upload_id in list_staged_uploads(s3, landing_bucket):
        try:
            manifest = read_manifest(s3, landing_bucket, upload_id)
        except ManifestError:
            unreadable.append(upload_id)
            continue
        if resolve_upload_sensitivity(manifest)[0] == catalog.SENSITIVITY_HIGH:
            waiting += 1
    return waiting, unreadable


# --------------------------------------------------------------------------
# Entrypoint — env + compose wiring, mirroring lake_ingest.py's.
# --------------------------------------------------------------------------


def _connect_lake(staging_layer_bucket: str, endpoint: str, region: str, dsn: str):
    """Attach the DuckLake catalog over Postgres, its tables in the staging layer's bucket.
    Identical to `lake_ingest.py::_connect_lake`; duplicated for the same
    reason as `_kind_for` — a leading-underscore helper is not an export."""
    import duckdb

    con = duckdb.connect()
    for extension in ("httpfs", "postgres", "ducklake"):
        con.execute(f"LOAD {extension}")
    con.execute(
        f"""
        CREATE OR REPLACE SECRET garage (
            TYPE s3, KEY_ID '{os.environ["AWS_ACCESS_KEY_ID"]}',
            SECRET '{os.environ["AWS_SECRET_ACCESS_KEY"]}',
            ENDPOINT '{endpoint}', REGION '{region}', URL_STYLE 'path', USE_SSL false
        )
        """
    )
    con.execute(
        f"ATTACH 'ducklake:postgres:{dsn}' AS lake "
        f"(DATA_PATH '{layout.data_path(staging_layer_bucket)}', DATA_INLINING_ROW_LIMIT 0)"
    )
    con.execute("USE lake")
    return con


def _connect_drive(dsn: str):
    """The drive's records (system_3 #14179). A seam, as `_connect_lake` is,
    so the entrypoint's tests can stand it in."""
    return DriveRecords.connect(dsn)


def _drive_line(summary: dict[str, Any]) -> str:
    """The drive's part of a run's line: in Trash, and what the placer did."""
    parts = [f"{summary['in_trash']} in Trash"]
    if summary["placed"] or summary["place_left"] or summary["place_failed"]:
        parts.append(f"{summary['placed']} placed in Raw, {summary['place_left']} left to place, "
                     f"{len(summary['place_failed'])} not placed")
    return ", ".join(parts)


def _report_normal_only(summary: dict[str, Any], now: datetime) -> None:
    """One line per run, for the cron log, with the time the run started.

    Counts and upload ids only, never a file name: a failure is named by its
    upload id and its error's class, since an error's text can quote a key or
    a manifest value (security c80736 C3 on #12233).
    """
    run = f"run {summary['run_id']}" if summary["ledger_row"] else "no ledger row"
    print(
        f"{now.strftime('%Y-%m-%dT%H:%M:%SZ')} promote --normal-only: {summary['status']}; "
        f"{summary['uploads_seen']} staged, {summary['written_normal']} promoted, "
        f"{summary['skipped']} duplicates cleaned, {summary['waiting_for_key']} waiting for the key, "
        f"{_drive_line(summary)}, {len(summary['failed'])} failed"
        f"{' (dry run)' if summary['dry_run'] else ''}; {run}"
    )
    for failure in summary["failed"]:
        reason = f" {failure['reason']}" if failure.get("reason") else ""
        print(f"  [FAILED] {failure['upload_id']}: {failure['error_class']}{reason}", file=sys.stderr)
    for failure in summary["place_failed"]:
        print(f"  [NOT PLACED] {failure['sha256'] or 'placer'}: {failure['reason']}", file=sys.stderr)


def _report(summary: dict[str, Any]) -> None:
    label = "DRY RUN — nothing written" if summary["dry_run"] else f"run {summary['run_id']}"
    print(f"{label}: {summary['status']}")
    print(f"  staged uploads seen  {summary['uploads_seen']}")
    print(f"  promoted high        {summary['written_high']}")
    print(f"  promoted normal      {summary['written_normal']}")
    print(f"  skipped (known)      {summary['skipped']}")
    print(f"  bytes promoted       {summary['bytes_promoted']}")
    print(f"  waiting for the key  {summary['waiting_for_key']}")
    print(f"  in Trash             {summary['in_trash']}")
    if summary["dry_run"]:
        print("  (skip counts assume an empty catalog; a dry run reads no catalog)")
        print("  (no destination was checked; a dry run reads no drive record)")
    for failure in summary["failed"]:
        print(f"  [FAILED] {failure['upload_id']}: {failure['error']}", file=sys.stderr)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Promote verified uploads from the landing bucket into raw.",
    )
    parser.add_argument(
        "--dry-run", action="store_true",
        help="verify and report what WOULD be promoted, writing nothing and deleting nothing.",
    )
    parser.add_argument(
        "--normal-only", action="store_true",
        help="promote only uploads that need no key, and leave every `high` upload staged "
             "and unread. Loads no key. What the 5-minute cron runs (system_3 #12233).",
    )
    args = parser.parse_args(sys.argv[1:] if argv is None else argv)
    if not args.normal_only:
        return _run(args)
    # Unattended, into a kept cron log (security c80736 C3 on #12233): any
    # exception outside the per-upload loop is one fixed line naming its
    # class, never its text or a traceback. `_connect_lake` puts the S3 secret
    # and the owner DSN into DuckDB statements, and a driver's message can
    # quote either (the class of system_3 #12921).
    try:
        return _run(args)
    except Exception as exc:  # noqa: BLE001 - see above
        print(
            f"{datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')} promote --normal-only: "
            f"failed: {type(exc).__name__}",
            file=sys.stderr,
        )
        return 4 if isinstance(exc, CatalogSchemaError) else 1


def _run(args: argparse.Namespace) -> int:
    kek_version = int(os.environ.get("LAKE_KEK_VERSION", str(DEFAULT_KEK_VERSION)))

    # Non-interactive load, same precedence as lake_ingest.py's main(): prefers
    # the file a real-KEK caller staged (LAKE_KEK_FILE, #10354) over the
    # one-shot env var LAKE_KEK_HEX, which stays for tests and the synthetic
    # skeleton. `None` here is not an error yet — the pre-flight below decides,
    # because a landing bucket of purely `normal` uploads legitimately needs no key.
    #
    # The normal-only mode loads no key at all, whatever the environment
    # holds: neither loader is called.
    kek = None
    if not args.normal_only:
        _kek_fp = os.environ.get(ENV_KEK_FINGERPRINT) or None
        kek = load_kek_from_file(expected_fingerprint=_kek_fp)
        if kek is None:
            kek = load_kek_from_env(expected_fingerprint=_kek_fp)
    spool_dir = os.environ.get("LAKE_SPOOL_DIR", "/scratch-spool")

    import boto3

    try:
        buckets = layout.buckets_from_env(os.environ)
    except layout.LegacyLayoutError as exc:
        print(f"refusing: {exc}", file=sys.stderr)
        return 2
    bucket = buckets["raw"]
    landing_bucket = buckets["landing"]
    endpoint = os.environ["LAKE_S3_ENDPOINT"]
    region = os.environ["LAKE_S3_REGION"]
    s3 = boto3.client(
        "s3", endpoint_url=f"http://{endpoint}",
        aws_access_key_id=os.environ["AWS_ACCESS_KEY_ID"],
        aws_secret_access_key=os.environ["AWS_SECRET_ACCESS_KEY"],
        region_name=region,
    )

    now = datetime.now(timezone.utc)
    if args.dry_run:
        summary = promote(
            s3=s3, landing_bucket=landing_bucket, bucket=bucket, store=_NullStore(),
            kek=kek, kek_version=kek_version, spool_dir=spool_dir, dry_run=True,
            normal_only=args.normal_only, now=now, drive=NoDriveRecords(),
        )
    else:
        dsn = os.environ["LAKE_CATALOG_DSN"]
        # The one catalog lock (#14737). The 5-minute cron tries once and
        # skips a busy fire, as its host flock does (`flock -n`); the keyed
        # verb waits up to 10 minutes, as its flock does (`flock -w 600`).
        lock = catalog_lock.CatalogLock(dsn, wait_s=0 if args.normal_only else 600)
        con = _connect_lake(buckets["staging"], endpoint, region, dsn)
        # The drive's records, on a connection of their own (system_3 #14179).
        # Only the normal-only cron places: it holds the owner's DSN.
        drive = _connect_drive(dsn)
        try:
            summary = promote(
                s3=s3, landing_bucket=landing_bucket, bucket=bucket,
                store=DuckDBCatalogStore(con), kek=kek, kek_version=kek_version,
                spool_dir=spool_dir, normal_only=args.normal_only, now=now, catalog_lock=lock,
                drive=drive, place=args.normal_only,
            )
        except catalog_lock.LockBusy:
            if not args.normal_only:
                raise
            print(f"{now.strftime('%Y-%m-%dT%H:%M:%SZ')} promote --normal-only: skipped;"
                  " another promotion holds the catalog lock")
            return 0
        finally:
            drive.close()

    if args.normal_only:
        _report_normal_only(summary, now)
    else:
        _report(summary)
    return 0 if summary["status"] == catalog.RUN_STATUS_SUCCESS else 1


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except MissingKekError as exc:
        print(f"REFUSED: {exc}", file=sys.stderr)
        raise SystemExit(3)
    except CatalogSchemaError as exc:
        print(f"REFUSED: {exc}", file=sys.stderr)
        raise SystemExit(4)
    except catalog_lock.LockBusy as exc:
        print(f"REFUSED: {exc}. Run this verb again when it ends.", file=sys.stderr)
        raise SystemExit(5)
