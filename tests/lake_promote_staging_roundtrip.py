"""Drive the staging promotion runner end-to-end against moto S3 + real DuckDB.

Task #9758 (`#9546-A2`), child E2 of the explorer-upload epic #4121 (`#9546`).
DATA_LAKE_DESIGN.md §9 layer 2 success criterion, applied to promotion: a
`high` object read raw from raw is NOT plaintext, and nothing is served
before it has a catalog row.

What this exercises
--------------------
`scripts/lake_promote_staging.py` end to end — listing staged uploads,
re-verifying the claimed digest, the normal/high promotion split, the
catalog row as commit marker, cleanup, and the fail-closed KEK pre-flight —
against a real DuckDB running the real DDL from `scripts/lake/catalog.py` and
`moto` standing in for Garage (both buckets live in the same moto S3).

Every KEK here is an ephemeral synthetic key generated in-process; every
fixture byte is obviously-fake. No production key material and no real data.

Run in the container test (tests/lake_promote_staging_unit.sh), which installs
`cryptography boto3 moto duckdb`.
"""

import hashlib
import json
import os
import re
import sys
import tempfile

import boto3
import duckdb
from moto import mock_aws

_REPO = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
sys.path.insert(0, os.path.join(_REPO, "scripts"))
sys.path.insert(0, os.path.join(_REPO, "scripts", "kek"))
sys.path.insert(0, os.path.join(_REPO, "scripts", "lake"))

import catalog  # noqa: E402
import lake_promote_staging as promote_mod  # noqa: E402

# system_3 #14179: a run that writes must be handed the drive's records. This
# suite has no drive schema, so every upload reads as one with no record, as
# promotion ran before the drive. tests/lake_promote_drive_unit.sh runs the
# drive's own cases against a real catalog.
_real_promote = promote_mod.promote


def _promote_with_no_drive(**kwargs):
    kwargs.setdefault("drive", promote_mod.NoDriveRecords())
    return _real_promote(**kwargs)


promote_mod.promote = _promote_with_no_drive
from envelope_store import decrypt_from_storage  # noqa: E402

# Each test gets its own bucket pair. moto's in-process S3 persists for the
# whole mock_aws context, so a shared bucket would let one test's leftovers
# falsify another's "nothing was promoted" assertion.
_BUCKET_PAIRS = iter(
    (f"lake-test-raw-{n}", f"lake-test-landing-{n}") for n in range(1, 99)
)

PASSED = 0
FAILED = 0


def check(label, cond, detail=""):
    global PASSED, FAILED
    if cond:
        PASSED += 1
        print(f"[PASS] {label}")
    else:
        FAILED += 1
        print(f"[FAIL] {label}" + (f" — {detail}" if detail else ""))


# --------------------------------------------------------------------------
# Fixtures. Obviously-fake bytes, in the §11.0 house style.
# --------------------------------------------------------------------------

PHOTO = b"SYNTHETIC PHOTO BYTES - NOT REAL - FAKE-UPLOAD-9758-" + os.urandom(512)
INVOICE = b"SYNTHETIC INVOICE - NOT REAL. Billed to: SYNTHETIC - Ada Notarealperson"


def fresh_buckets():
    raw_bucket, landing = next(_BUCKET_PAIRS)
    client = boto3.client("s3", region_name="us-east-1")
    client.create_bucket(Bucket=raw_bucket)
    client.create_bucket(Bucket=landing)
    return client, raw_bucket, landing


def fresh_store():
    """A store over a plain in-memory DuckDB, running catalog.py's real DDL."""
    return promote_mod.DuckDBCatalogStore(duckdb.connect())


def layer_bucket_env(*, landing, raw):
    """The five layer bucket names main() reads (#12991); the three it only
    passes on are fixed names nothing here reaches."""
    return {
        "LAKE_S3_LANDING_BUCKET": landing, "LAKE_S3_RAW_BUCKET": raw,
        "LAKE_S3_STAGING_LAYER_BUCKET": "lake-test-staging-layer",
        "LAKE_S3_INTERMEDIATE_BUCKET": "lake-test-intermediate",
        "LAKE_S3_CURATED_BUCKET": "lake-test-curated",
    }


def stage_upload(s3, landing_bucket, upload_id, payload, *, bucket="photos",
                  sensitivity="high", claimed_sha256=None):
    """Write a staged object + manifest, as #9547's `complete` step would.

    `claimed_sha256` defaults to the real digest; a test passes a wrong one to
    exercise the mismatch-refusal path.
    """
    s3.put_object(Bucket=landing_bucket, Key=promote_mod._object_key(upload_id), Body=payload)
    manifest = {
        "claimed_sha256": claimed_sha256 or hashlib.sha256(payload).hexdigest(),
        "bucket": bucket,
        "sensitivity": sensitivity,
        "source_filename": f"{upload_id}.bin",
        "mime": "application/octet-stream",
        "size_bytes": len(payload),
        "upload_time": "2026-11-09T00:00:00Z",
    }
    s3.put_object(
        Bucket=landing_bucket, Key=promote_mod._manifest_key(upload_id),
        Body=json.dumps(manifest).encode("utf-8"),
    )


def staged_keys(s3, landing_bucket):
    return sorted(
        obj["Key"] for obj in
        s3.list_objects_v2(Bucket=landing_bucket, Prefix=promote_mod.LANDING_PREFIX)
        .get("Contents", [])
    )


def raw_keys(s3, raw_bucket):
    return sorted(
        obj["Key"] for obj in
        s3.list_objects_v2(Bucket=raw_bucket).get("Contents", [])
    )


def rows(store, table, order_by=None):
    suffix = f" ORDER BY {order_by}" if order_by else ""
    return store.con.execute(f"SELECT * FROM {table}{suffix}").fetchall()


def ledger_row(store, run_id):
    found = store.con.execute("SELECT * FROM ingest_runs WHERE run_id = ?", [run_id]).fetchall()
    return found[0] if found else None


def field(table, row, name):
    fields = (
        catalog.ASSET_INVENTORY_FIELDS if table == "asset_inventory" else catalog.INGEST_RUNS_FIELDS
    )
    return row[fields.index(name)]


# --------------------------------------------------------------------------
# 1. Normal promotes via server-side copy; high via the streamed spool.
# --------------------------------------------------------------------------


def test_normal_and_high_promotion(kek):
    s3, raw_bucket, landing = fresh_buckets()
    store = fresh_store()

    with tempfile.TemporaryDirectory() as spool_dir:
        stage_upload(s3, landing, "upload-high", PHOTO, bucket="photos", sensitivity="high")
        stage_upload(s3, landing, "upload-normal", INVOICE, bucket="docs", sensitivity="normal")

        summary = promote_mod.promote(
            s3=s3, landing_bucket=landing, bucket=raw_bucket, store=store,
            kek=kek, spool_dir=spool_dir,
        )

    check("run status is success", summary["status"] == catalog.RUN_STATUS_SUCCESS, summary["status"])
    check("one high, one normal promoted",
          (summary["written_high"], summary["written_normal"]) == (1, 1),
          f"{summary['written_high']}/{summary['written_normal']}")

    by_path = {field("asset_inventory", r, "source_path"): r for r in rows(store, "asset_inventory")}
    check("both uploads produced a row", len(by_path) == 2, str(sorted(by_path)))

    # --- the high upload ----------------------------------------------------
    high_row = by_path["upload-high.bin"]
    raw_high = s3.get_object(
        Bucket=raw_bucket, Key=field("asset_inventory", high_row, "object_key")
    )["Body"].read()
    check("raw high object carries the AOBJ header", raw_high[:4] == b"AOBJ")
    check("raw high object does not contain the plaintext", PHOTO not in raw_high)
    check("high row carries a wrapped DEK", bool(field("asset_inventory", high_row, "wrapped_dek")))
    check("high row's size_bytes is the real plaintext size",
          field("asset_inventory", high_row, "size_bytes") == len(PHOTO))
    check("high row's provenance is the per-bucket dataset id",
          field("asset_inventory", high_row, "dataset_id") == "explorer-upload:photos")
    recovered = decrypt_from_storage(
        raw_high, field("asset_inventory", high_row, "wrapped_dek"), lambda _v: kek
    )
    check("the row's own wrapped DEK decrypts the stored object byte-identically",
          recovered == PHOTO)

    # --- the normal upload: a server-side copy, byte-identical -------------
    normal_row = by_path["upload-normal.bin"]
    raw_normal = s3.get_object(
        Bucket=raw_bucket, Key=field("asset_inventory", normal_row, "object_key")
    )["Body"].read()
    check("raw normal object is stored as plaintext, byte-identical", raw_normal == INVOICE)
    check("normal row carries no wrapped DEK",
          field("asset_inventory", normal_row, "wrapped_dek") is None)
    check("normal row's provenance is the per-bucket dataset id",
          field("asset_inventory", normal_row, "dataset_id") == "explorer-upload:docs")

    # --- the raw layout (#12991): <source>/<yyyy>/<mm>/<dd>/<sha256> --------
    for label, row, payload, folder in (
        ("high", high_row, PHOTO, "explorer-upload-photos"),
        ("normal", normal_row, INVOICE, "explorer-upload-docs"),
    ):
        key = field("asset_inventory", row, "object_key")
        want = re.fullmatch(rf"{folder}/\d{{4}}/\d{{2}}/\d{{2}}/([0-9a-f]{{64}})", key)
        check(f"the {label} object is under its source's dated raw folder", bool(want), key)
        check(f"the {label} object's name is the plaintext's sha256",
              bool(want) and want.group(1) == hashlib.sha256(payload).hexdigest(), key)

    # --- cleanup: both staged objects and manifests are gone ---------------
    check("nothing remains staged", staged_keys(s3, landing) == [], str(staged_keys(s3, landing)))

    # --- the ledger row: the SWEEP's own dataset id, not either upload's ---
    ledger = ledger_row(store, summary["run_id"])
    check("the run wrote exactly one ledger row",
          ledger is not None and len(rows(store, "ingest_runs")) == 1)
    if ledger:
        check("the ledger row uses the sweep's own dataset id",
              field("ingest_runs", ledger, "dataset_id") == "explorer-staging")
        check("the ledger row splits objects by sensitivity",
              (field("ingest_runs", ledger, "objects_high"),
               field("ingest_runs", ledger, "objects_normal")) == (1, 1))
        check("the ledger row names the runner version",
              field("ingest_runs", ledger, "runner_version") == promote_mod.RUNNER_VERSION)


# --------------------------------------------------------------------------
# 2. A claimed digest that does not match the staged bytes is refused.
# --------------------------------------------------------------------------


def test_hash_mismatch_is_refused_and_left_staged(kek):
    s3, raw_bucket, landing = fresh_buckets()
    store = fresh_store()

    with tempfile.TemporaryDirectory() as spool_dir:
        # A manifest claiming a digest that does not match the uploaded bytes.
        stage_upload(
            s3, landing, "upload-tampered", PHOTO, bucket="photos", sensitivity="high",
            claimed_sha256="0" * 64,
        )
        # A good upload alongside it, so the run's tolerance is exercised too.
        stage_upload(s3, landing, "upload-good", INVOICE, bucket="docs", sensitivity="normal")

        summary = promote_mod.promote(
            s3=s3, landing_bucket=landing, bucket=raw_bucket, store=store,
            kek=kek, spool_dir=spool_dir,
        )

    check("the run is partial, not success", summary["status"] == catalog.RUN_STATUS_PARTIAL,
          summary["status"])
    check("the good upload still promotes", summary["written_normal"] == 1, str(summary))
    check("the tampered upload is named in the failure list",
          [f["upload_id"] for f in summary["failed"]] == ["upload-tampered"], str(summary["failed"]))
    ledger = ledger_row(store, summary["run_id"])
    reason = field("ingest_runs", ledger, "failure_reason") if ledger else None
    check("the partial run says how many did not promote and what next (#11048)",
          reason == "1 of 2 uploads could not be promoted; the other one is in the lake. The "
                    "runner's report names it and says why. Running it again retries it and skips the rest.",
          str(reason))
    check("the reason names no upload and carries no exception text",
          reason is not None and "upload-tampered" not in reason and "sha256" not in reason, str(reason))
    check("the tampered upload's object is still staged (left alone, not deleted)",
          promote_mod._object_key("upload-tampered") in staged_keys(s3, landing))
    check("nothing was catalogued for the tampered upload",
          len(rows(store, "asset_inventory")) == 1)


def test_unreadable_manifest_is_refused_without_aborting_the_run(kek):
    s3, raw_bucket, landing = fresh_buckets()
    store = fresh_store()

    with tempfile.TemporaryDirectory() as spool_dir:
        # The object is staged, but its manifest is missing required fields
        # (mime, size_bytes, upload_time) — written directly so the test
        # exercises the real "missing key" path, not a value that happens to
        # be falsy.
        s3.put_object(Bucket=landing, Key=promote_mod._object_key("upload-incomplete"), Body=PHOTO)
        broken = {
            "claimed_sha256": hashlib.sha256(PHOTO).hexdigest(),
            "bucket": "photos", "sensitivity": "high", "source_filename": "x.bin",
        }
        s3.put_object(
            Bucket=landing, Key=promote_mod._manifest_key("upload-incomplete"),
            Body=json.dumps(broken).encode("utf-8"),
        )
        stage_upload(s3, landing, "upload-good", INVOICE, bucket="docs", sensitivity="normal")

        summary = promote_mod.promote(
            s3=s3, landing_bucket=landing, bucket=raw_bucket, store=store,
            kek=kek, spool_dir=spool_dir,
        )

    check("the run is partial", summary["status"] == catalog.RUN_STATUS_PARTIAL, summary["status"])
    check("the incomplete manifest is named by its upload_id",
          [f["upload_id"] for f in summary["failed"]] == ["upload-incomplete"], str(summary["failed"]))
    check("the good upload still promotes despite the bad manifest", summary["written_normal"] == 1)


# --------------------------------------------------------------------------
# 3. Fail closed on a missing KEK — nothing written, and the refusal is legible.
# --------------------------------------------------------------------------


def test_refuses_high_without_kek():
    s3, raw_bucket, landing = fresh_buckets()
    store = fresh_store()

    with tempfile.TemporaryDirectory() as spool_dir:
        # The normal upload comes first, same reasoning as lake_ingest.py's
        # own test: even it must not be written once the pre-flight refuses.
        stage_upload(s3, landing, "upload-normal", INVOICE, bucket="docs", sensitivity="normal")
        stage_upload(s3, landing, "upload-high", PHOTO, bucket="photos", sensitivity="high")

        refused = False
        try:
            promote_mod.promote(
                s3=s3, landing_bucket=landing, bucket=raw_bucket, store=store,
                kek=None, spool_dir=spool_dir,
            )
        except promote_mod.MissingKekError:
            refused = True

    check("a run with a staged high upload is refused with no KEK", refused)
    check("nothing was written to the catalog", rows(store, "asset_inventory") == [])
    check("no object was PUT to raw, including the normal one ahead of the high one",
          raw_keys(s3, raw_bucket) == [], str(raw_keys(s3, raw_bucket)))
    check("both uploads are still staged", len(staged_keys(s3, landing)) == 4,
          str(staged_keys(s3, landing)))  # 2 objects + 2 manifests

    ledger = rows(store, "ingest_runs")
    check("the refusal is in the ledger, not silence", len(ledger) == 1)
    if ledger:
        check("the refused run's status is 'failed'",
              field("ingest_runs", ledger[0], "status") == catalog.RUN_STATUS_FAILED)
        check("a run that wrote nothing high names no KEK",
              field("ingest_runs", ledger[0], "kek_version") is None)
        check("the refused run says why, in words (#11048)",
              field("ingest_runs", ledger[0], "failure_reason") == catalog.REASON_NO_KEK)

    # Fail-closed is not fail-always: an all-normal staging area needs no key.
    s3, raw_bucket, landing = fresh_buckets()
    store = fresh_store()
    with tempfile.TemporaryDirectory() as spool_dir:
        stage_upload(s3, landing, "upload-normal", INVOICE, bucket="docs", sensitivity="normal")
        summary = promote_mod.promote(
            s3=s3, landing_bucket=landing, bucket=raw_bucket, store=store,
            kek=None, spool_dir=spool_dir,
        )
    check("an all-normal staging area promotes with no KEK",
          summary["status"] == catalog.RUN_STATUS_SUCCESS and summary["written_normal"] == 1,
          summary["status"])

    # The refusal's words match what happened (#11613): a real run points at
    # its ledger row; a dry run, which writes none, must not claim one.
    s3, raw_bucket, landing = fresh_buckets()
    store = fresh_store()
    with tempfile.TemporaryDirectory() as spool_dir:
        stage_upload(s3, landing, "upload-high", PHOTO, bucket="photos", sensitivity="high")
        real_msg = dry_msg = None
        try:
            promote_mod.promote(s3=s3, landing_bucket=landing, bucket=raw_bucket, store=store,
                                kek=None, spool_dir=spool_dir)
        except promote_mod.MissingKekError as exc:
            real_msg = str(exc)
        try:
            promote_mod.promote(s3=s3, landing_bucket=landing, bucket=raw_bucket,
                                store=promote_mod._NullStore(), kek=None,
                                spool_dir=spool_dir, dry_run=True)
        except promote_mod.MissingKekError as exc:
            dry_msg = str(exc)
    check("a real refusal names its ledger row",
          real_msg is not None and "is in the ledger as failed" in real_msg, str(real_msg))
    check("a dry-run refusal claims no ledger row",
          dry_msg is not None and "ledger as failed" not in dry_msg
          and "no ledger row was recorded" in dry_msg, str(dry_msg))
    check("the dry run added nothing to the real ledger",
          len(rows(store, "ingest_runs")) == 1, str(len(rows(store, "ingest_runs"))))


# --------------------------------------------------------------------------
# 4. Idempotent re-run: skips on the catalog row, cleans up a leftover stage.
# --------------------------------------------------------------------------


def test_rerun_skips_and_cleans_up_a_leftover_staged_duplicate(kek):
    s3, raw_bucket, landing = fresh_buckets()
    store = fresh_store()

    with tempfile.TemporaryDirectory() as spool_dir:
        stage_upload(s3, landing, "upload-1", PHOTO, bucket="photos", sensitivity="high")

        first = promote_mod.promote(
            s3=s3, landing_bucket=landing, bucket=raw_bucket, store=store,
            kek=kek, spool_dir=spool_dir,
        )
        check("run 1 promotes the upload", first["written_high"] == 1, str(first))
        check("run 1 leaves nothing staged", staged_keys(s3, landing) == [])

        after_first_raw = raw_keys(s3, raw_bucket)
        assets_after_first = rows(store, "asset_inventory", order_by="sha256")

        # Simulate the crash-between-row-and-delete case: the row exists (from
        # run 1) but a staged duplicate re-appears — the same bytes, restaged
        # under a NEW upload_id, as a retried client upload would produce.
        stage_upload(s3, landing, "upload-1-retry", PHOTO, bucket="photos", sensitivity="high")

        puts = []
        real_put = s3.put_object

        def counting_put(**kwargs):
            puts.append(kwargs["Key"])
            return real_put(**kwargs)

        s3.put_object = counting_put
        try:
            second = promote_mod.promote(
                s3=s3, landing_bucket=landing, bucket=raw_bucket, store=store,
                kek=kek, spool_dir=spool_dir,
            )
        finally:
            s3.put_object = real_put

        check("run 2 issues no PUT to raw for an already-catalogued digest",
              puts == [], str(puts))
        check("run 2 reports the duplicate as skipped, not promoted",
              (second["skipped"], second["written_high"]) == (1, 0), str(second))
        check("run 2 cleans up the leftover staged duplicate",
              staged_keys(s3, landing) == [], str(staged_keys(s3, landing)))
        check("run 2 writes no new asset rows",
              rows(store, "asset_inventory", order_by="sha256") == assets_after_first)
        check("raw is unchanged", raw_keys(s3, raw_bucket) == after_first_raw)
        check("run 2 is still success — a cleaned-up duplicate is not a failure",
              second["status"] == catalog.RUN_STATUS_SUCCESS, second["status"])


# --------------------------------------------------------------------------
# 5. A staged-but-unpromoted object has no catalog row — cannot be served.
# --------------------------------------------------------------------------


def test_staged_object_has_no_catalog_row_before_promotion():
    s3, raw_bucket, landing = fresh_buckets()
    store = fresh_store()
    store.ensure_tables()

    stage_upload(s3, landing, "upload-untouched", PHOTO, bucket="photos", sensitivity="high")

    check("a staged object has no asset_inventory row",
          store.con.execute(
              "SELECT count(*) FROM asset_inventory WHERE sha256 = ?",
              [hashlib.sha256(PHOTO).hexdigest()],
          ).fetchone()[0] == 0)
    # The explorer's read path resolves exclusively through a catalog lookup
    # (`_asset(sha256)`, aspirant-explorer app/routes.py, read per #9546
    # c59562) — a staged object with no row is unreachable through that path.
    # This asserts the catalog side of that property directly, which is what
    # makes a staged object unservable without re-deriving the explorer's own
    # lookup logic here.


# --------------------------------------------------------------------------
# 6. Manifest / listing mechanics.
# --------------------------------------------------------------------------


def test_listing_and_manifest_validation():
    s3, _raw_bucket, landing = fresh_buckets()

    check("an empty staging area lists no uploads",
          promote_mod.list_staged_uploads(s3, landing) == [])

    stage_upload(s3, landing, "b-upload", INVOICE, bucket="docs", sensitivity="normal")
    stage_upload(s3, landing, "a-upload", PHOTO, bucket="photos", sensitivity="high")
    check("listing finds both uploads, sorted",
          promote_mod.list_staged_uploads(s3, landing) == ["a-upload", "b-upload"])

    manifest = promote_mod.read_manifest(s3, landing, "a-upload")
    check("the manifest round-trips every required field",
          all(f in manifest for f in promote_mod.REQUIRED_MANIFEST_FIELDS), str(manifest))

    try:
        promote_mod.read_manifest(s3, landing, "does-not-exist")
        check("reading a missing manifest raises ManifestError", False)
    except promote_mod.ManifestError:
        check("reading a missing manifest raises ManifestError", True)

    s3.put_object(Bucket=landing, Key=promote_mod._manifest_key("bad-json"), Body=b"{not json")
    try:
        promote_mod.read_manifest(s3, landing, "bad-json")
        check("malformed JSON raises ManifestError", False)
    except promote_mod.ManifestError:
        check("malformed JSON raises ManifestError", True)

    matched, size = promote_mod.verify_staged_object(
        s3, landing, "a-upload", hashlib.sha256(PHOTO).hexdigest()
    )
    check("verify confirms a correct claimed digest", matched)
    check("verify reports the real observed size", size == len(PHOTO))

    matched, _ = promote_mod.verify_staged_object(s3, landing, "a-upload", "f" * 64)
    check("verify refuses a wrong claimed digest", not matched)


# --------------------------------------------------------------------------
# Security review (c63351 on #9758): P1 and the two P2s.
# --------------------------------------------------------------------------


def test_overwrite_between_verify_and_copy_is_caught(kek):
    """P1: the staged object changes after `verify_staged_object` reads it,
    before `copy_object` runs. The raw copy must be re-hashed at its
    destination and refused, not trusted because an earlier read matched."""
    s3, raw_bucket, landing = fresh_buckets()
    store = fresh_store()

    benign = INVOICE
    swapped = PHOTO
    stage_upload(s3, landing, "upload-swap", benign, bucket="docs", sensitivity="normal")

    # `verify_staged_object`'s read (a `get_object`) happens first and
    # matches honestly — the staged bytes are still the benign ones at that
    # point. The race is between THAT read finishing and `copy_object`
    # running: `copy_object` is its own server-side S3 operation, not routed
    # through this client's `get_object` at all, so the swap has to patch
    # `copy_object` itself to land the bytes a moment before Garage's
    # server-side copy reads its source.
    real_copy_object = s3.copy_object
    target_key = promote_mod._object_key("upload-swap")

    def swapping_copy_object(**kwargs):
        source = kwargs.get("CopySource") or {}
        if source.get("Key") == target_key:
            s3.put_object(Bucket=landing, Key=target_key, Body=swapped)
        return real_copy_object(**kwargs)

    s3.copy_object = swapping_copy_object
    try:
        with tempfile.TemporaryDirectory() as spool_dir:
            summary = promote_mod.promote(
                s3=s3, landing_bucket=landing, bucket=raw_bucket, store=store,
                kek=kek, spool_dir=spool_dir,
            )
    finally:
        s3.copy_object = real_copy_object

    check("the swapped upload is refused, not promoted as the benign digest",
          summary["written_normal"] == 0, str(summary))
    check("the run is partial", summary["status"] == catalog.RUN_STATUS_PARTIAL, summary["status"])
    check("the mismatch is named against the upload_id",
          [f["upload_id"] for f in summary["failed"]] == ["upload-swap"], str(summary["failed"]))
    check("nothing was catalogued under the benign digest",
          len(rows(store, "asset_inventory")) == 0)
    check("no raw object survives under the benign digest",
          not any(k.endswith(hashlib.sha256(benign).hexdigest()) for k in raw_keys(s3, raw_bucket)))
    check("no raw object survives under the swapped digest either (never trusted)",
          not any(k.endswith(hashlib.sha256(swapped).hexdigest()) for k in raw_keys(s3, raw_bucket)))


def test_malformed_manifest_fields_are_refused_without_aborting_the_run(kek):
    """P2: a manifest whose fields are the wrong TYPE (not merely missing) is
    refused in read_manifest, before it can crash something downstream
    (`in known` on an unhashable claimed_sha256, `.startswith()` on a
    non-string mime)."""
    s3, raw_bucket, landing = fresh_buckets()
    store = fresh_store()

    cases = [
        ("upload-bad-sha-type", {"claimed_sha256": 12345}),
        ("upload-bad-sha-shape", {"claimed_sha256": "not-hex-and-wrong-length"}),
        ("upload-bad-mime-type", {"mime": None}),
        ("upload-bad-bucket-type", {"bucket": ["photos"]}),
        ("upload-bad-size-type", {"size_bytes": "4812345"}),
        ("upload-bad-size-bool", {"size_bytes": True}),
        ("upload-bad-size-negative", {"size_bytes": -1}),
    ]
    for upload_id, override in cases:
        s3.put_object(Bucket=landing, Key=promote_mod._object_key(upload_id), Body=INVOICE)
        manifest = {
            "claimed_sha256": hashlib.sha256(INVOICE).hexdigest(),
            "bucket": "docs", "sensitivity": "normal", "source_filename": "x.bin",
            "mime": "application/octet-stream", "size_bytes": len(INVOICE),
            "upload_time": "2026-11-09T00:00:00Z",
        }
        manifest.update(override)
        s3.put_object(
            Bucket=landing, Key=promote_mod._manifest_key(upload_id),
            Body=json.dumps(manifest).encode("utf-8"),
        )
    stage_upload(s3, landing, "upload-good", INVOICE, bucket="docs", sensitivity="normal")

    with tempfile.TemporaryDirectory() as spool_dir:
        summary = promote_mod.promote(
            s3=s3, landing_bucket=landing, bucket=raw_bucket, store=store,
            kek=kek, spool_dir=spool_dir,
        )

    check("the run does not crash and reaches 'partial'",
          summary["status"] == catalog.RUN_STATUS_PARTIAL, summary["status"])
    check("every malformed manifest is refused",
          {f["upload_id"] for f in summary["failed"]} == {c[0] for c in cases}, str(summary["failed"]))
    check("the good upload still promotes despite seven bad manifests alongside it",
          summary["written_normal"] == 1, str(summary))


def test_missing_staged_object_does_not_abort_the_run(kek):
    """P2: a manifest exists but its `object` does not (an uploader that
    crashed between its two PUTs). The verify GET fails; that failure must be
    recorded against the one upload, not propagate out of `promote`."""
    s3, raw_bucket, landing = fresh_buckets()
    store = fresh_store()

    manifest = {
        "claimed_sha256": hashlib.sha256(PHOTO).hexdigest(),
        "bucket": "photos", "sensitivity": "high", "source_filename": "x.bin",
        "mime": "application/octet-stream", "size_bytes": len(PHOTO),
        "upload_time": "2026-11-09T00:00:00Z",
    }
    s3.put_object(
        Bucket=landing, Key=promote_mod._manifest_key("upload-no-object"),
        Body=json.dumps(manifest).encode("utf-8"),
    )
    # Deliberately no put_object for the object key itself.
    stage_upload(s3, landing, "upload-good", INVOICE, bucket="docs", sensitivity="normal")

    with tempfile.TemporaryDirectory() as spool_dir:
        summary = promote_mod.promote(
            s3=s3, landing_bucket=landing, bucket=raw_bucket, store=store,
            kek=kek, spool_dir=spool_dir,
        )

    check("the run does not crash and reaches 'partial'",
          summary["status"] == catalog.RUN_STATUS_PARTIAL, summary["status"])
    check("the upload with no staged object is named in the failure list",
          "upload-no-object" in {f["upload_id"] for f in summary["failed"]}, str(summary["failed"]))
    check("the good upload still promotes", summary["written_normal"] == 1, str(summary))


def test_sensitivity_is_the_stricter_of_declared_and_bucket_map(kek):
    """P2: a manifest declaring `sensitivity: normal` for a `bucket: medical`
    upload must still promote as `high` — the bucket map overrides a looser
    declared value, never the reverse."""
    s3, raw_bucket, landing = fresh_buckets()
    store = fresh_store()

    stage_upload(s3, landing, "upload-undersold", PHOTO, bucket="medical", sensitivity="normal")

    with tempfile.TemporaryDirectory() as spool_dir:
        summary = promote_mod.promote(
            s3=s3, landing_bucket=landing, bucket=raw_bucket, store=store,
            kek=kek, spool_dir=spool_dir,
        )

    check("the medical upload promotes as high despite declaring normal",
          summary["written_high"] == 1 and summary["written_normal"] == 0, str(summary))
    row = rows(store, "asset_inventory")[0]
    raw = s3.get_object(Bucket=raw_bucket, Key=field("asset_inventory", row, "object_key"))["Body"].read()
    check("the object is actually encrypted, not merely labelled high", raw[:4] == b"AOBJ")

    # The reverse must NOT happen: a 'docs' upload declaring high stays high
    # (the map's job is to raise the floor, never lower it).
    s3b, rawb, landingb = fresh_buckets()
    storeb = fresh_store()
    stage_upload(s3b, landingb, "upload-cautious", INVOICE, bucket="docs", sensitivity="high")
    with tempfile.TemporaryDirectory() as spool_dir:
        summary2 = promote_mod.promote(
            s3=s3b, landing_bucket=landingb, bucket=rawb, store=storeb,
            kek=kek, spool_dir=spool_dir,
        )
    check("a 'docs' upload that declares high is not downgraded by the map",
          summary2["written_high"] == 1 and summary2["written_normal"] == 0, str(summary2))


# --------------------------------------------------------------------------


# --------------------------------------------------------------------------
# 12. The no-key mode the 5-minute cron runs (system_3 #12233, c80735).
# --------------------------------------------------------------------------


def _counting_gets(s3):
    """Patch `s3.get_object` to record every key it reads; returns (keys, undo)."""
    calls, undo = _counting_calls(s3)
    return calls["get_object"], undo


def _counting_calls(s3):
    """Patch the client's object reads, copies and deletes to record each key.

    Returns ({"get_object": [...], "copy_object": [...], "delete_object": [...]},
    undo). A copy is recorded by its source key, which is the staged one.
    """
    calls = {"get_object": [], "copy_object": [], "delete_object": []}
    real = {name: getattr(s3, name) for name in calls}

    def recorder(name):
        def record(**kwargs):
            key = kwargs.get("Key")
            if name == "copy_object":
                key = (kwargs.get("CopySource") or {}).get("Key")
            calls[name].append(key)
            return real[name](**kwargs)
        return record

    for name in calls:
        setattr(s3, name, recorder(name))

    def undo():
        for name, fn in real.items():
            setattr(s3, name, fn)

    return calls, undo


def test_normal_only_promotes_normal_and_leaves_high_unread():
    s3, raw_bucket, landing = fresh_buckets()
    store = fresh_store()
    stage_upload(s3, landing, "upload-high", PHOTO, bucket="photos", sensitivity="high")
    stage_upload(s3, landing, "upload-normal", INVOICE, bucket="docs", sensitivity="normal")
    # An upload from a bucket the runner does not know resolves to `high` by
    # the fail-closed map, so the no-key mode must leave it too.
    stage_upload(s3, landing, "upload-unknown", INVOICE + b" 2", bucket="no-such-bucket",
                 sensitivity="normal")
    high_keys = {promote_mod._object_key(u) for u in ("upload-high", "upload-unknown")}

    gets, undo = _counting_gets(s3)
    try:
        with tempfile.TemporaryDirectory() as spool_dir:
            summary = promote_mod.promote(
                s3=s3, landing_bucket=landing, bucket=raw_bucket, store=store,
                kek=None, spool_dir=spool_dir, normal_only=True,
            )
            spool_left = os.listdir(spool_dir)
    finally:
        undo()

    check("status is success with only high uploads left",
          summary["status"] == catalog.RUN_STATUS_SUCCESS, summary["status"])
    check("the normal upload was promoted, nothing high was written",
          (summary["written_normal"], summary["written_high"]) == (1, 0), str(summary))
    check("both high uploads are counted as waiting for the key",
          summary["waiting_for_key"] == 2, str(summary["waiting_for_key"]))
    check("no high upload's object was read",
          not (high_keys & set(gets)), str(sorted(high_keys & set(gets))))
    check("the normal upload's object was read (the verify)",
          promote_mod._object_key("upload-normal") in gets, str(gets))
    check("both high uploads are still staged, object and manifest",
          staged_keys(s3, landing) == sorted(
              [promote_mod._object_key(u) for u in ("upload-high", "upload-unknown")]
              + [promote_mod._manifest_key(u) for u in ("upload-high", "upload-unknown")]
          ), str(staged_keys(s3, landing)))
    check("nothing was spooled", spool_left == [], str(spool_left))
    by_path = {field("asset_inventory", r, "source_path"): r for r in rows(store, "asset_inventory")}
    check("only the normal upload has a catalog row", sorted(by_path) == ["upload-normal.bin"],
          str(sorted(by_path)))
    ledger = ledger_row(store, summary["run_id"])
    check("a run that promoted something writes its ledger row",
          ledger is not None and summary["ledger_row"])
    if ledger:
        check("the ledger row counts the normal upload only",
              (field("ingest_runs", ledger, "objects_high"),
               field("ingest_runs", ledger, "objects_normal")) == (0, 1))
        check("the ledger row names no KEK version",
              field("ingest_runs", ledger, "kek_version") is None)

    # The keyed run that follows promotes what the no-key run left.
    kek = os.urandom(32)
    with tempfile.TemporaryDirectory() as spool_dir:
        keyed = promote_mod.promote(
            s3=s3, landing_bucket=landing, bucket=raw_bucket, store=store,
            kek=kek, spool_dir=spool_dir,
        )
    check("a keyed run then promotes both high uploads",
          (keyed["written_high"], keyed["written_normal"], keyed["waiting_for_key"]) == (2, 0, 0),
          str(keyed))
    check("nothing remains staged after the keyed run", staged_keys(s3, landing) == [])
    check("the keyed run writes its ledger row", ledger_row(store, keyed["run_id"]) is not None)


def test_normal_only_with_only_high_writes_nothing():
    s3, raw_bucket, landing = fresh_buckets()
    store = fresh_store()
    stage_upload(s3, landing, "upload-high", PHOTO, bucket="photos", sensitivity="high")

    summary = promote_mod.promote(
        s3=s3, landing_bucket=landing, bucket=raw_bucket, store=store, kek=None, normal_only=True,
    )
    check("status is success: waiting for the key is not a failure",
          summary["status"] == catalog.RUN_STATUS_SUCCESS, summary["status"])
    check("one upload waits", summary["waiting_for_key"] == 1)
    check("nothing reached raw", raw_keys(s3, raw_bucket) == [], str(raw_keys(s3, raw_bucket)))
    check("the upload is still staged", len(staged_keys(s3, landing)) == 2)
    check("a run that changed nothing writes no ledger row",
          rows(store, "ingest_runs") == [] and not summary["ledger_row"])

    empty = promote_mod.promote(
        s3=s3, landing_bucket=landing, bucket=raw_bucket, store=fresh_store(), kek=None,
        normal_only=True,
    )
    check("an empty-handed run is success too", empty["status"] == catalog.RUN_STATUS_SUCCESS)

    s3b, raw_b, landing_b = fresh_buckets()
    store_b = fresh_store()
    stage_upload(s3b, landing_b, "upload-none", b"", bucket="docs", sensitivity="normal")
    s3b.delete_object(Bucket=landing_b, Key=promote_mod._object_key("upload-none"))
    failed = promote_mod.promote(
        s3=s3b, landing_bucket=landing_b, bucket=raw_b, store=store_b, kek=None,
        normal_only=True,
    )
    check("a run whose only upload failed is partial, so the cron exits 1",
          failed["status"] == catalog.RUN_STATUS_PARTIAL, failed["status"])
    check("and writes no ledger row, since it changed nothing",
          rows(store_b, "ingest_runs") == [])


def test_normal_only_leaves_a_high_duplicate_staged(kek):
    """A leftover staged duplicate is cleaned by a keyed run; the no-key mode
    leaves a `high` one exactly as it found it."""
    s3, raw_bucket, landing = fresh_buckets()
    store = fresh_store()
    with tempfile.TemporaryDirectory() as spool_dir:
        stage_upload(s3, landing, "upload-first", PHOTO, bucket="photos", sensitivity="high")
        promote_mod.promote(s3=s3, landing_bucket=landing, bucket=raw_bucket, store=store,
                            kek=kek, spool_dir=spool_dir)
    stage_upload(s3, landing, "upload-again", PHOTO, bucket="photos", sensitivity="high")
    stage_upload(s3, landing, "upload-doc", INVOICE, bucket="docs", sensitivity="normal")
    stage_upload(s3, landing, "upload-doc-again", INVOICE, bucket="docs", sensitivity="normal")
    before = len(rows(store, "ingest_runs"))
    calls, undo = _counting_calls(s3)
    try:
        summary = promote_mod.promote(s3=s3, landing_bucket=landing, bucket=raw_bucket, store=store,
                                      kek=None, normal_only=True)
    finally:
        undo()
    high_keys = {promote_mod._object_key("upload-again"), promote_mod._manifest_key("upload-again")}
    # Security c80736 C2 and C6 on #12233: exact, not "at least one".
    check("the high duplicate: zero object GETs, zero copies, zero deletes",
          [sum(1 for k in calls[n] if k == promote_mod._object_key("upload-again"))
           for n in ("get_object", "copy_object")]
          + [sum(1 for k in calls["delete_object"] if k in high_keys)] == [0, 0, 0], str(calls))
    check("the high duplicate's manifest was read once, the only read allowed",
          calls["get_object"].count(promote_mod._manifest_key("upload-again")) == 1, str(calls))
    check("the high duplicate is waiting, not cleaned",
          (summary["waiting_for_key"], summary["skipped"], summary["written_normal"]) == (1, 1, 1),
          str(summary))
    check("only the high duplicate is still staged",
          staged_keys(s3, landing) == sorted([promote_mod._object_key("upload-again"),
                                              promote_mod._manifest_key("upload-again")]),
          str(staged_keys(s3, landing)))
    check("the run wrote one ledger row", len(rows(store, "ingest_runs")) == before + 1)

    # Only a cleaned normal duplicate, nothing promoted: still a change.
    stage_upload(s3, landing, "upload-doc-third", INVOICE, bucket="docs", sensitivity="normal")
    cleaned = promote_mod.promote(s3=s3, landing_bucket=landing, bucket=raw_bucket, store=store,
                                  kek=None, normal_only=True)
    check("a run that only cleaned a duplicate writes its ledger row",
          cleaned["skipped"] == 1 and cleaned["ledger_row"]
          and len(rows(store, "ingest_runs")) == before + 2, str(cleaned))

    # A `normal` upload that only CLAIMS a catalogued hash is not deleted
    # unattended: its bytes are read first (security c80736, recommended).
    stage_upload(s3, landing, "upload-doc-liar", b"SYNTHETIC - NOT THE INVOICE", bucket="docs",
                 sensitivity="normal", claimed_sha256=hashlib.sha256(INVOICE).hexdigest())
    liar = promote_mod.promote(s3=s3, landing_bucket=landing, bucket=raw_bucket, store=store,
                               kek=None, normal_only=True)
    check("a normal upload claiming a catalogued hash with other bytes stays staged",
          promote_mod._object_key("upload-doc-liar") in staged_keys(s3, landing)
          and [f["upload_id"] for f in liar["failed"]] == ["upload-doc-liar"]
          and liar["skipped"] == 0, str(liar))


def test_normal_only_refuses_a_key(kek):
    s3, raw_bucket, landing = fresh_buckets()
    try:
        promote_mod.promote(s3=s3, landing_bucket=landing, bucket=raw_bucket, store=fresh_store(),
                            kek=kek, normal_only=True)
        raised = False
    except ValueError:
        raised = True
    check("normal_only with a key passed is a caller error", raised)


def test_normal_only_main_loads_no_key_and_names_no_file():
    """`main()` with `--normal-only` calls neither loader, even with a key in
    the environment, and prints one line of counts and ids."""
    import contextlib
    import io

    s3, raw_bucket, landing = fresh_buckets()
    store = fresh_store()
    stage_upload(s3, landing, "upload-high", PHOTO, bucket="photos", sensitivity="high")
    stage_upload(s3, landing, "upload-normal", INVOICE, bucket="docs", sensitivity="normal")
    stage_upload(s3, landing, "upload-broken", INVOICE + b"x", bucket="docs", sensitivity="normal",
                 claimed_sha256="0" * 64)
    # A manifest whose field holds a sentinel: ManifestError's text quotes it.
    s3.put_object(Bucket=landing, Key=promote_mod._object_key("upload-badfield"), Body=b"x")
    s3.put_object(
        Bucket=landing, Key=promote_mod._manifest_key("upload-badfield"),
        Body=json.dumps({
            "claimed_sha256": "SENTINEL-MANIFEST-VALUE-12233", "bucket": "docs",
            "sensitivity": "normal", "source_filename": "upload-badfield.bin",
            "mime": "application/octet-stream", "size_bytes": 1,
            "upload_time": "2026-11-09T00:00:00Z",
        }).encode("utf-8"),
    )

    seen = {}
    real = {name: getattr(promote_mod, name) for name in
            ("load_kek_from_file", "load_kek_from_env", "promote", "_connect_lake", "_connect_drive")}
    real_client = boto3.client

    def refuse_loader(*_a, **_k):
        seen["loader_called"] = True
        raise AssertionError("a key loader ran in the normal-only mode")

    def run_promote(**kwargs):
        seen["kek"] = kwargs.get("kek")
        seen["normal_only"] = kwargs.get("normal_only")
        kwargs.update(s3=s3, landing_bucket=landing, bucket=raw_bucket, store=store)
        return real["promote"](**kwargs)

    env_before = dict(os.environ)
    os.environ.update({
        "LAKE_KEK_HEX": "00" * 32, "LAKE_S3_ENDPOINT": "garage.invalid:3900", "LAKE_S3_REGION": "us-east-1",
        **layer_bucket_env(landing=landing, raw=raw_bucket),
        "AWS_ACCESS_KEY_ID": "testing", "AWS_SECRET_ACCESS_KEY": "testing",
        "LAKE_CATALOG_DSN": "postgresql://unused.invalid/none",
    })
    promote_mod.load_kek_from_file = refuse_loader
    promote_mod.load_kek_from_env = refuse_loader
    promote_mod.promote = run_promote
    promote_mod._connect_lake = lambda *_a: store.con
    promote_mod._connect_drive = lambda *_a: promote_mod.NoDriveRecords()
    # The catalog lock (#14737): a recording stand-in, no Postgres here.
    real_lock = promote_mod.catalog_lock.CatalogLock

    def stand_in_lock(dsn, **kwargs):
        seen["lock_wait_s"] = kwargs.get("wait_s")
        return contextlib.nullcontext()

    promote_mod.catalog_lock.CatalogLock = stand_in_lock
    out, err = io.StringIO(), io.StringIO()
    try:
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = promote_mod.main(["--normal-only"])
    finally:
        promote_mod.catalog_lock.CatalogLock = real_lock
        for name, value in real.items():
            setattr(promote_mod, name, value)
        boto3.client = real_client
        os.environ.clear()
        os.environ.update(env_before)

    check("no key loader ran", "loader_called" not in seen)
    check("the run was handed no key, in the normal-only mode",
          seen.get("kek") is None and seen.get("normal_only") is True, str(seen))
    check("the normal-only run asks for the catalog lock without waiting (#14737)",
          seen.get("lock_wait_s") == 0, str(seen.get("lock_wait_s")))
    check("a run with failed uploads exits 1", rc == 1, str(rc))
    lines = out.getvalue().splitlines()
    check("stdout is one line", len(lines) == 1, out.getvalue())
    check("the line has the counts",
          lines and "1 promoted" in lines[0] and "1 waiting for the key" in lines[0]
          and "2 failed" in lines[0], out.getvalue())
    check("a manifest value never reaches the output",
          "SENTINEL-MANIFEST-VALUE-12233" not in out.getvalue() + err.getvalue(), err.getvalue())
    check("each failure line is <upload_id>: <ExceptionClass>",
          sorted(l.strip() for l in err.getvalue().splitlines())
          == ["[FAILED] upload-badfield: ManifestError", "[FAILED] upload-broken: ValueError"],
          err.getvalue())
    check("the failure is named by its upload id on stderr",
          "upload-broken" in err.getvalue(), err.getvalue())
    everything = out.getvalue() + err.getvalue()
    check("no file name is printed",
          ".bin" not in everything, everything)
    check("the line starts with the run's UTC time",
          bool(lines) and lines[0][:4].isdigit() and lines[0][19:20] == "Z", out.getvalue())


def test_normal_only_failure_outside_the_loop_is_one_fixed_line():
    """Security c80736 C3 on #12233: `_connect_lake` builds DuckDB statements
    from the S3 secret and the owner DSN, and a driver's message can quote
    either. In the normal-only mode such a failure is one line naming its
    class: no text, no traceback, no secret."""
    import contextlib
    import io

    password, secret = "SENTINEL-DSN-PASSWORD-12233", "SENTINEL-S3-SECRET-12233"
    dsn = f"postgresql://ducklake:{password}@[malformed"
    env_before = dict(os.environ)
    real_connect = promote_mod._connect_lake
    results = {}
    os.environ.update({
        "LAKE_S3_ENDPOINT": "garage.invalid:3900", "LAKE_S3_REGION": "us-east-1",
        **layer_bucket_env(landing="s", raw="b"), "AWS_ACCESS_KEY_ID": "testing",
        "AWS_SECRET_ACCESS_KEY": secret, "LAKE_CATALOG_DSN": dsn,
    })
    try:
        # 1. The real connect, on a malformed DSN: whatever DuckDB raises.
        # 2. A connect whose message quotes both, as libpq did in #12921.
        def quoting_connect(_bucket, _endpoint, _region, the_dsn):
            raise RuntimeError(f"invalid connection string {the_dsn!r} with secret {secret!r}")

        for label, connect in (("real", real_connect), ("quoting", quoting_connect)):
            promote_mod._connect_lake = connect
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                rc = promote_mod.main(["--normal-only"])
            results[label] = (rc, out.getvalue(), err.getvalue())
    finally:
        promote_mod._connect_lake = real_connect
        os.environ.clear()
        os.environ.update(env_before)

    for label, (rc, out, err) in results.items():
        everything = out + err
        check(f"{label} connect failure: exits non-zero", rc != 0, str(rc))
        check(f"{label} connect failure: neither the password nor the secret is printed",
              password not in everything and secret not in everything, everything)
        lines = everything.splitlines()
        check(f"{label} connect failure: one fixed line naming the class, no traceback",
              len(lines) == 1 and " promote --normal-only: failed: " in lines[0]
              and "Traceback" not in everything, everything)


def test_main_refuses_the_single_bucket_layout():
    """#12991: a run.env still in the single-bucket layout names the old pair
    and no layer bucket. main() refuses with exit 2 before any S3 or catalog
    call, and the message names the verb that moves the lake."""
    import contextlib
    import io

    env_before = dict(os.environ)
    real_client, real_connect = boto3.client, promote_mod._connect_lake
    reached = []
    for name in layout_names():
        os.environ.pop(name, None)
    os.environ.update({
        "LAKE_S3_BUCKET": "lake-skeleton-bronze", "LAKE_S3_STAGING_BUCKET": "lake-skeleton-staging",
        "LAKE_S3_ENDPOINT": "garage.invalid:3900", "LAKE_S3_REGION": "us-east-1",
        "AWS_ACCESS_KEY_ID": "testing", "AWS_SECRET_ACCESS_KEY": "testing",
        "LAKE_CATALOG_DSN": "postgresql://unused.invalid/none",
    })
    boto3.client = lambda *a, **k: reached.append("s3")
    promote_mod._connect_lake = lambda *a: reached.append("catalog")
    err = io.StringIO()
    try:
        with contextlib.redirect_stderr(err), contextlib.redirect_stdout(io.StringIO()):
            rc = promote_mod.main(["--normal-only"])
    finally:
        boto3.client, promote_mod._connect_lake = real_client, real_connect
        os.environ.clear()
        os.environ.update(env_before)
    check("main exits 2 on the single-bucket layout", rc == 2, str(rc))
    check("before any S3 or catalog call", reached == [], str(reached))
    check("and the refusal names move-layers", "move-layers" in err.getvalue(), err.getvalue())


def test_keyed_run_checks_and_never_creates_the_tables(kek):
    """#14737 (the binding condition in c95660 on #14737): promote_keyed reads the catalog's tables and
    creates none. On a real DuckDB with no tables it raises CatalogSchemaError
    before any S3 call; on one whose table lacks a contract column, likewise;
    once the owner has made them, it promotes the high upload and leaves the
    normal one staged for the normal run."""
    import contextlib

    from lake_ingest import CatalogSchemaError

    s3, raw_bucket, landing = fresh_buckets()
    stage_upload(s3, landing, "upload-high", PHOTO, bucket="photos", sensitivity="high")
    stage_upload(s3, landing, "upload-normal", INVOICE, bucket="docs", sensitivity="normal")
    before = sorted(o["Key"] for o in s3.list_objects_v2(Bucket=landing).get("Contents", []))

    def keyed(store):
        return promote_mod.promote_keyed(
            s3=s3, landing_bucket=landing, bucket=raw_bucket, store=store, kek=kek,
            expected_fingerprint=promote_mod.fingerprint(kek),
            catalog_lock=contextlib.nullcontext(), spool_dir=tempfile.mkdtemp(),
            drive=promote_mod.NoDriveRecords())

    bare = promote_mod.DuckDBCatalogStore(duckdb.connect())
    try:
        keyed(bare)
        check("no tables: the keyed run refuses", False, "it ran")
    except CatalogSchemaError as exc:
        check("no tables: the keyed run raises CatalogSchemaError", "does not create" in str(exc), str(exc))
    tables = {r[0] for r in bare.con.execute("SELECT table_name FROM information_schema.tables").fetchall()}
    check("no tables: and creates none", not ({"asset_inventory", "ingest_runs"} & tables), str(tables))
    after = sorted(o["Key"] for o in s3.list_objects_v2(Bucket=landing).get("Contents", []))
    check("no tables: no staged object moved", after == before, str(after))
    check("no tables: nothing written to raw",
          not s3.list_objects_v2(Bucket=raw_bucket).get("Contents"))

    short = fresh_store()
    short.ensure_tables()
    short.con.execute(f"ALTER TABLE ingest_runs DROP COLUMN {promote_mod.catalog.INGEST_RUNS_FIELDS[-1]}")
    try:
        keyed(short)
        check("a table short of the contract: the keyed run refuses", False, "it ran")
    except CatalogSchemaError:
        check("a table short of the contract: the keyed run raises CatalogSchemaError", True)

    made = fresh_store()
    made.ensure_tables()
    summary = keyed(made)
    check("tables made by the owner: the keyed run promotes the high upload",
          summary["written_high"] == 1 and summary["left_for_normal_run"] == 1, str(summary))
    left = sorted(o["Key"] for o in s3.list_objects_v2(Bucket=landing).get("Contents", []))
    check("and the normal upload is still staged, untouched",
          any("upload-normal" in k for k in left) and not any("upload-high" in k for k in left), str(left))


def layout_names():
    return list(layer_bucket_env(landing="", raw=""))


@mock_aws
def main():
    kek = os.urandom(32)  # ephemeral, synthetic, never persisted

    print("normal + high promotion:")
    test_normal_and_high_promotion(kek)
    print("\nhash mismatch is refused, leaves the upload staged:")
    test_hash_mismatch_is_refused_and_left_staged(kek)
    print("\nan unreadable manifest does not abort the run:")
    test_unreadable_manifest_is_refused_without_aborting_the_run(kek)
    print("\nfail-closed KEK refusal:")
    test_refuses_high_without_kek()
    print("\nre-run skips and cleans up a leftover staged duplicate:")
    test_rerun_skips_and_cleans_up_a_leftover_staged_duplicate(kek)
    print("\na staged object has no catalog row before promotion:")
    test_staged_object_has_no_catalog_row_before_promotion()
    print("\nlisting + manifest validation:")
    test_listing_and_manifest_validation()
    print("\nP1: a staged object swapped between verify and copy is caught:")
    test_overwrite_between_verify_and_copy_is_caught(kek)
    print("\nP2: malformed manifest fields are refused without aborting the run:")
    test_malformed_manifest_fields_are_refused_without_aborting_the_run(kek)
    print("\nP2: a missing staged object does not abort the run:")
    test_missing_staged_object_does_not_abort_the_run(kek)
    print("\nP2: sensitivity is the stricter of declared and the bucket map:")
    test_sensitivity_is_the_stricter_of_declared_and_bucket_map(kek)
    print("\n#12233: the normal-only mode promotes normal, leaves high unread:")
    test_normal_only_promotes_normal_and_leaves_high_unread()
    print("\n#12233: the normal-only mode with only high uploads writes nothing:")
    test_normal_only_with_only_high_writes_nothing()
    print("\n#12233: the normal-only mode leaves a high duplicate staged:")
    test_normal_only_leaves_a_high_duplicate_staged(kek)
    print("\n#12233: the normal-only mode refuses a key:")
    test_normal_only_refuses_a_key(kek)
    print("\n#12233: main --normal-only loads no key and names no file:")
    test_normal_only_main_loads_no_key_and_names_no_file()
    print("\n#12233: a failure outside the loop is one fixed line:")
    test_normal_only_failure_outside_the_loop_is_one_fixed_line()
    print("\n#12991: main refuses a lake still in the single-bucket layout:")
    test_main_refuses_the_single_bucket_layout()
    print("\n#14737: the keyed run checks the tables and never creates them:")
    test_keyed_run_checks_and_never_creates_the_tables(kek)

    print()
    if FAILED:
        print(f"FAILED: {FAILED} failed, {PASSED} passed")
        return 1
    print(f"{PASSED} passed, 0 failed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
