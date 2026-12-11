#!/usr/bin/env bash
set -euo pipefail

# Unit tests for scripts/lake/layout.py, the lake's one-bucket-per-layer
# layout (system_3 #12991, #13782). layout.py is stdlib-only, like catalog.py,
# so this runs on the host's bare python with no docker.
#
# What it pins:
#   - buckets_from_env refuses unless all five layer buckets are named and
#     distinct, and a single-bucket env names move-layers;
#   - raw keys are <source>/<yyyy>/<mm>/<dd>/<sha256>, dated by ingestion;
#   - ensure_layer_schemas writes a schema's path only while it holds no
#     table, and refuses otherwise (a fake connection stands in for DuckDB;
#     the real catalog rows were exercised by the spike, #13782 c87524).
#
# Usage: ./tests/lake_layout_unit.sh

cd "$(dirname "${BASH_SOURCE[0]}")/.."

"${PYTHON:-python3}" - <<'PY'
import sys
from datetime import datetime

sys.path.insert(0, "scripts/lake")
import layout  # noqa: E402

passed = failed = 0


def check(label, cond, detail=""):
    global passed, failed
    if cond:
        passed += 1
        print(f"[PASS] {label}")
    else:
        failed += 1
        print(f"[FAIL] {label}" + (f": {detail}" if detail else ""))


def raises(fn, exc):
    try:
        fn()
    except exc as e:
        return str(e)
    return None


FULL = {
    "LAKE_S3_LANDING_BUCKET": "lake-landing",
    "LAKE_S3_RAW_BUCKET": "lake-raw",
    "LAKE_S3_STAGING_LAYER_BUCKET": "lake-staging",
    "LAKE_S3_INTERMEDIATE_BUCKET": "lake-intermediate",
    "LAKE_S3_CURATED_BUCKET": "lake-curated",
}

print("buckets_from_env:")
got = layout.buckets_from_env(FULL)
check("all five named: each layer maps to its bucket",
      got == {"landing": "lake-landing", "raw": "lake-raw", "staging": "lake-staging",
              "intermediate": "lake-intermediate", "curated": "lake-curated"}, str(got))
legacy = {"LAKE_S3_BUCKET": "lake-skeleton-bronze", "LAKE_S3_STAGING_BUCKET": "lake-skeleton-staging"}
msg = raises(lambda: layout.buckets_from_env(legacy), layout.LegacyLayoutError)
check("a single-bucket env is refused", msg is not None)
check("and the refusal names move-layers and the old names",
      msg is not None and "move-layers" in msg and "LAKE_S3_BUCKET" in msg, msg or "")
msg = raises(lambda: layout.buckets_from_env({}), layout.LegacyLayoutError)
check("an empty env is refused, with no move hint",
      msg is not None and "move-layers" not in msg, msg or "")
partial = dict(FULL)
del partial["LAKE_S3_CURATED_BUCKET"]
msg = raises(lambda: layout.buckets_from_env(partial), layout.LegacyLayoutError)
check("one missing layer is refused and named",
      msg is not None and "LAKE_S3_CURATED_BUCKET" in msg and "LAKE_S3_RAW_BUCKET" not in msg, msg or "")
check("an empty value counts as missing",
      raises(lambda: layout.buckets_from_env({**FULL, "LAKE_S3_RAW_BUCKET": ""}),
             layout.LegacyLayoutError) is not None)
check("the old names never stand in for a new one (no default from LAKE_S3_STAGING_BUCKET)",
      raises(lambda: layout.buckets_from_env({**partial, **legacy}), layout.LegacyLayoutError) is not None)
for layer, env_name in (("landing", "LAKE_S3_LANDING_BUCKET"), ("curated", "LAKE_S3_CURATED_BUCKET")):
    msg = raises(lambda: layout.buckets_from_env({**FULL, env_name: "lake-raw"}), layout.LegacyLayoutError)
    check(f"{layer} on the raw bucket is refused", msg is not None and "share" in msg, msg or "")

print("raw keys:")
digest = "ab" * 32
day = datetime(2026, 3, 7, 23, 59, 59)
check("gmail lands under gmail/<yyyy>/<mm>/<dd>/<sha256>",
      layout.raw_key("gmail", day, digest) == f"gmail/2026/03/07/{digest}",
      layout.raw_key("gmail", day, digest))
check("an explorer dataset id becomes a lowercase slug",
      layout.raw_key("explorer-upload:Documents", day, digest)
      == f"explorer-upload-documents/2026/03/07/{digest}")
check("the synthetic dataset id slugs to a safe folder",
      layout.source_folder("SYNTHETIC — FAKE-DATASET-000") == "synthetic-fake-dataset-000",
      layout.source_folder("SYNTHETIC — FAKE-DATASET-000"))
check("a dataset id with no usable character is refused",
      raises(lambda: layout.source_folder(" :: "), ValueError) is not None)
for bad in ("AB" * 32, "ab" * 31, "../" + "ab" * 32, ""):
    check(f"a digest that is not lowercase sha256 hex is refused ({bad[:6]!r}...)",
          raises(lambda: layout.raw_key("gmail", day, bad), ValueError) is not None)
check("landing keys sit under uploads/<upload_id>/",
      layout.landing_object_key("up-1", "manifest.json") == "uploads/up-1/manifest.json")
check("data and schema paths are the bucket root",
      layout.data_path("lake-staging") == "s3://lake-staging/"
      and layout.schema_path("lake-curated") == "s3://lake-curated/")


class FakeCon:
    """Just enough of a DuckDB connection for ensure_layer_schemas: one
    ducklake_schema row and a table count per schema."""

    def __init__(self, schemas):
        self.schemas = schemas  # name -> {"id", "path", "relative", "tables"}
        self.updates = []
        self._row = None

    def execute(self, sql, params=()):
        if sql.startswith("CREATE SCHEMA"):
            name = sql.rsplit(".", 1)[1]
            self.schemas.setdefault(name, {"id": len(self.schemas) + 10, "path": f"{name}/",
                                           "relative": True, "tables": 0})
        elif "FROM __ducklake_metadata_lake.ducklake_schema" in sql:
            s = self.schemas[params[0]]
            self._row = (s["id"], s["path"], s["relative"])
        elif "FROM __ducklake_metadata_lake.ducklake_table" in sql:
            s = next(v for v in self.schemas.values() if v["id"] == params[0])
            self._row = (s["tables"],)
        elif sql.startswith("UPDATE"):
            self.updates.append(tuple(params))
            s = next(v for v in self.schemas.values() if v["id"] == params[1])
            s["path"], s["relative"] = params[0], False
        return self

    def fetchone(self):
        return self._row


buckets = layout.buckets_from_env(FULL)
print("ensure_layer_schemas:")
con = FakeCon({})
changed = layout.ensure_layer_schemas(con, buckets)
check("a fresh catalog: both layer schemas get their bucket as path",
      con.schemas["intermediate"]["path"] == "s3://lake-intermediate/"
      and con.schemas["curated"]["path"] == "s3://lake-curated/"
      and not con.schemas["curated"]["relative"], str(con.schemas))
check("and it says what it changed", len(changed) == 2, str(changed))
again = layout.ensure_layer_schemas(con, buckets)
check("a second run changes nothing", again == [] and len(con.updates) == 2, str(again))
con = FakeCon({"curated": {"id": 3, "path": "curated/", "relative": True, "tables": 2}})
msg = raises(lambda: layout.ensure_layer_schemas(con, buckets), layout.SchemaPathError)
check("a schema holding tables under another path is refused",
      msg is not None and "move-layers" in msg, msg or "")
check("and its path is not rewritten",
      not any(p[1] == 3 for p in con.updates), str(con.updates))

print()
if failed:
    print(f"FAILED: {failed} failed, {passed} passed")
    sys.exit(1)
print(f"{passed} passed, 0 failed")
PY
