# The staging promotion runner

Task #9758 (`#9546-A2`), child E2 of the explorer-upload epic #4121 (`#9546`,
child E). Implemented by `scripts/lake_promote_staging.py`; tested by
`tests/lake_promote_staging_unit.sh`.

DATA_LAKE_DESIGN.md §2 (raw blobs + blob catalog), §8.6 (connector ledger),
§9 (layer 2 envelope encryption). Reads the catalog contract from
`scripts/lake/catalog.py` (#4270, `REAL_DATA_CATALOG.md`) and the object
crypto from `scripts/kek/` (#4133/#4134/#9546-A1, `KEK_CEREMONY.md`). It
re-derives neither, and `tests/lake_promote_staging_unit.sh` asserts that it
still does not.

**This document is the authoritative contract until #9547 (child C, the
uploader) lands.** #9547 is not yet built; this task's own design decision
(#9546 c59561 finding 2) was that the promoter writes the contract down first
and the uploader builds its `complete` step against it. If #9547's
implementation needs a field this document does not have, amend this document
in that task's PR rather than inventing an undocumented one.

## Why this is a second writer, not a flag on `lake_ingest.py`

A staged upload is not a real-data manifest: its digest is a *claim* made by a
network caller, not a declaration an operator typed into a local manifest
file, and it can be gigabytes, where `lake_ingest.py`'s one-shot in-memory
encrypt is bounded by what fits in RAM twice over. Both differences are
security-relevant (an untrusted claim must be re-verified; a large `high`
object must never require more memory than the box has), so this is its own
runner rather than a mode flag on the first one. It shares what must not
fork — the catalog contract and the envelope crypto — and owns what is
staging-specific: reading the claim back off storage, re-verifying it, and
cleaning up after itself.

## The staged-object layout

The upload area is the landing bucket since system_3 #12991; it was the
staging bucket, under `bronze/staging/`, before. This document keeps
"staging" in its name and in "staged upload", which mean a file waiting in
landing.

```
<landing bucket>/uploads/<upload_id>/object         the assembled bytes, as uploaded
<landing bucket>/uploads/<upload_id>/manifest.json   the claim about those bytes
```

`upload_id` is allocated by #9547's `init` endpoint and is otherwise opaque to
this runner — it only needs to be unique and to group one `object` with one
`manifest.json`. Both objects under an `upload_id` prefix are deleted together
once promotion succeeds; neither is ever read or written again after that.

## The manifest

```json
{
  "claimed_sha256": "3b2e...a91f",
  "bucket": "photos",
  "sensitivity": "high",
  "source_filename": "vacation.jpg",
  "mime": "image/jpeg",
  "size_bytes": 4812345,
  "upload_time": "2026-11-09T00:00:00Z"
}
```

| field | required | meaning |
|---|---|---|
| `claimed_sha256` | yes | What #9547's `complete` step computed over the assembled bytes. **Untrusted** — §2 below re-verifies it with an independent streamed read before anything is promoted. |
| `bucket` | yes | The intake bucket the operator uploaded into (one of the five #9547 defines: `photos`, `docs`, `finance`, `medical`, `general`). Recorded on the promoted row as `dataset_id = "explorer-upload:<bucket>"` (see "Dataset id" below). |
| `sensitivity` | yes | `high` / `normal`, per #9547's bucket→sensitivity map (`photos`/`finance`/`medical` → `high`, `docs`/`general` → `normal`). **Not trusted on its own** (security review c63351): the runner keeps its own copy of the same map and promotes under the STRICTER of this declared value and the map's — a manifest claiming `normal` for a `medical` upload still promotes `high`. Passed through `catalog.resolve_sensitivity` first, so a missing or malformed value also fails closed to `high`, the same as a real-data manifest. |
| `source_filename` | yes | The name the operator gave the file. Recorded as `asset_inventory.source_path`. |
| `mime` | yes | The sniffed content type (#9547 validates this against `bucket`, not this runner). Also used to derive `asset_inventory.kind`. |
| `size_bytes` | yes | The claimed size. **Not trusted for the catalog row** — the row's `size_bytes` is the byte count actually observed on the streamed re-read (§2), the same "size is of the bytes actually handled" property `lake_ingest.py` keeps. Kept in the manifest as part of the upload's own record, and available for a future cross-check. |
| `upload_time` | yes | When #9547 finished assembling the upload. Not copied onto the catalog row (`ingested_at` is the *promotion* time, a separate event); kept for #9547's own audit trail. |

All seven fields are required; a manifest missing any of them is refused for
that upload only (§3) — the run does not abort over one bad manifest.

## The three properties worth knowing

### 1. The claimed digest is re-verified, not trusted

A GET of `.../object` is streamed through an incremental SHA-256 and compared
against `claimed_sha256` **before** any promotion step runs. A mismatch
refuses that upload — it is left staged, named in the failure list, and
nothing is written for it. This is the one property `lake_ingest.py` does not
need: a local manifest path is something the operator already trusted by
writing it down; an upload is a claim made over the network by whatever client
called #9547, worth exactly as much as the server-side check that confirms it.

Every promotion path re-verifies a *second* time, independently, after the
first check — not an optimisation away from it, because the object sits in a
bucket this runner's own key can read and write, and nothing guarantees the
bytes did not change between the first check and the write that follows it
(security review c63351 on #9758 found this gap on the `normal` path before
merge):

- `sensitivity=high`: the streamed encrypt pass (§2 below) hashes the
  plaintext it reads and confirms it still matches `claimed_sha256` before
  the spooled ciphertext is trusted enough to PUT.
- `sensitivity=normal`: after the server-side `copy_object`, the runner
  re-hashes the **destination** — the raw object — and refuses (deleting
  the bad raw object) on a mismatch. This is the authoritative check: the
  uploader's key cannot write raw, so a hash of what actually landed there
  cannot be raced the way a second read of the staging-side object could be.

### 2. `normal` is a server-side copy; `high` is a streamed `/scratch` spool

- **`normal`**: `copy_object` from the landing bucket straight to
  `explorer-upload-<bucket>/<yyyy>/<mm>/<dd>/<hash>` in the raw bucket. The bytes never pass through this process —
  Garage copies them server-side.
- **`high`**: streamed through `encrypt_for_storage_stream` (#9546-A1 +
  `envelope_store.py`) into a temp file under a `/scratch`-backed spool
  directory (LUKS at rest, per `KEK_CEREMONY.md`), then that spool file is PUT
  to raw in one request and deleted. Plaintext never touches an
  unencrypted disk and never sits fully in memory — the encryptor holds one
  chunk (8 MiB) at a time, the same bound #9546-A1 established for the
  in-memory writer it replaces.

A single `put_object` of the spooled ciphertext, not true S3 multipart: Garage
and S3 both allow a single PUT up to several GB, which covers #4121's own
5 GB upload ceiling. True multipart would only matter past that, which this
epic does not admit.

### 3. The catalog row is the commit marker; cleanup is separate

Per upload: promote (copy or encrypt-and-PUT), **then** write the
`asset_inventory` row, **then** delete the staged `object` and `manifest.json`.
A crash between any two steps is recoverable on the next run:

- between promote and the row: an orphan raw object. A re-promote the same
  day writes the same key and overwrites it harmlessly; one on a later day
  writes under its own day's folder, and the orphan stays, an object no row
  names (`verify-at-rest` check 7 lists it);
- between the row and the delete: a staged duplicate whose `claimed_sha256`
  is already in the catalog's skip set. The next run recognises this (it is
  the one case where a known digest is *not* simply skipped) and finishes the
  delete that the crashed run did not reach.

Each upload's verify-promote-row-delete sequence runs inside one exception
guard: ANY failure in it — a hash mismatch, a malformed manifest field a
format check let through, a backend error, anything this runner did not
specifically anticipate — is recorded against that `upload_id` and the run
continues to the next one, ending `partial`. Earlier versions of this runner
caught only the two or three failure shapes its own tests exercised, which
meant an uploader-shaped edge case (a missing `object`, a non-string
`claimed_sha256`) could abort the whole run with no ledger row at all
(security review c63351).

A `high` upload's fail-closed KEK refusal is checked in a pre-flight pass over
every staged manifest, before a single object GET — the same reasoning as
`lake_ingest.py`'s own pre-flight, and for the same cost asymmetry: finding
"no KEK" after promoting nine of ten staged uploads is a worse place to
discover it than before the first one.

## Dataset id: the sweep's own id vs. each row's provenance

A single promotion run can promote uploads from several intake buckets in one
pass — there is no one "dataset" a sweep belongs to the way a real-data load
belongs to the manifest that named it. So the two id fields are deliberately
different:

- **`ingest_runs.dataset_id`** (the sweep's own ledger row) is the constant
  `"explorer-staging"` — it names the promotion mechanism, not any one source.
- **`asset_inventory.dataset_id`** (each promoted row) is
  `"explorer-upload:<bucket>"`, e.g. `explorer-upload:photos` —
  per-object provenance, matching how the explorer's own `dataset_id` facet
  already reads (`app/routes.py::list_assets`, filtered per row, not per run).

This is a design decision made by this task in the absence of an upstream
spec for it (#9546 c59561 did not fix a dataset-id scheme), stated here so a
later reader does not mistake it for an oversight. Open to revision once
#9547 exists and a real upload is dogfooded end to end.

## Running it

With only `normal` uploads staged, no key is needed:

```
scripts/lake-skeleton.sh promote              # promote
scripts/lake-skeleton.sh promote --dry-run     # report only
```

**Without a key, every 5 minutes (system_3 #12233).** Cron runs
`scripts/lake-skeleton.sh promote --normal-only`. It promotes the `normal`
uploads and steps over each `high` one before any read of its object, leaving
it staged for the keyed run below. It loads no key and runs in the
`promoter-normal` service, which has none to load; it writes a ledger row only
when it promoted an upload or cleaned a staged duplicate, and prints one line
of counts. `docs/LAKE_SKELETON.md` ("Promoting uploads that need no key") has
the whole contract. The two modes share one lock, so a keyed run never
overlaps a cron fire: it waits up to 10 minutes for one to end.

With a `high` upload staged, the run needs the KEK. An upload is `high` if it
went to `photos`, `finance` or `medical`, declares `high`, has no sensitivity,
or names a bucket the runner does not know (`resolve_upload_sensitivity`
always takes the stricter of the two). Type it in a
subshell, so it leaves no trace in your shell:

```bash
( read -rs LAKE_KEK_HEX; export LAKE_KEK_HEX
  export LAKE_KEK_FINGERPRINT=<ceremony fingerprint, sha256(KEK)[:16]>
  scripts/lake-skeleton.sh promote --dry-run   # then again without --dry-run
)
```

`lake-skeleton.sh` never passes the key as a container environment variable.
Before any verb but `seed` it runs `stage_real_kek`, which writes the key to a
0600 file on tmpfs, unsets `LAKE_KEK_HEX`, mounts the file read-only into the
container as `LAKE_KEK_FILE`, and deletes it on exit.

**Set the fingerprint.** The loader checks the key against
`LAKE_KEK_FINGERPRINT` only when it is set. Without it, a mistyped but
well-formed 64-hex key is accepted, and the run encrypts under a key that
nobody holds.

With no key at all, the run refuses before writing anything. A real run
records the refusal in the ledger as a failed run; a `--dry-run` records
nothing.

Directly, outside compose: `python scripts/lake_promote_staging.py [--dry-run] [--normal-only]`.
It needs these in the environment: `LAKE_S3_*`, the five layer bucket names
(`LAKE_S3_LANDING_BUCKET`, `LAKE_S3_RAW_BUCKET` and the rest; see
`LAKE_SKELETON.md`),
`AWS_*`, `LAKE_CATALOG_DSN` and `LAKE_SPOOL_DIR` (default `/scratch-spool`).
For a staged `high` upload it also needs the key, as `LAKE_KEK_FILE` (preferred)
or `LAKE_KEK_HEX`, plus `LAKE_KEK_FINGERPRINT`. Only the spool directory is
new over `lake_ingest.py`'s own variables.

The runner key (`lake-skeleton-rw` on the skeleton; the prod grant is noted on
#9601 per #9546 c59561 finding 3) needs read, write and delete on the landing
bucket and its existing read/write on raw — no new provisioning beyond
what `lake-skeleton.sh`'s `bootstrap_garage` already grants it.

## What this subtask did NOT do

Promote a real upload. When this runner was written, nothing had been staged by
the real path, so it was tested only against synthetic staged objects written
straight to a test bucket. That has changed: the uploader (#9547) is built, and
a real upload is staged (system_3 #11558). The first real promotion is the
operator's keyed step, run as in "Running it" above.

## Testing

`./tests/lake_promote_staging_unit.sh` — two suites, mirroring
`lake_ingest_unit.sh`.

The **host** suite needs no docker: it asserts the structural property the
round-trip cannot — that the runner imports the catalog contract and the
envelope gate rather than growing its own copy, that the compose mounts and
spool volume it depends on are present, that `lake-skeleton.sh` exposes
`promote`, and that this document exists.

The **container** suite (`python:3.11-slim` + `cryptography boto3 moto
duckdb`, versions pinned to `Dockerfile-LakeDuckDB`'s `LAKE_REQUIREMENTS`)
drives the runner end to end against `moto` S3 and a real in-memory DuckDB
running `catalog.py`'s real DDL: a `normal` promotion, a `high` promotion and
its round-trip through `decrypt_from_storage`, a claimed-digest mismatch, the
no-KEK refusal, an idempotent re-run that cleans up a leftover staged
duplicate, and a direct catalog read proving a staged-but-unpromoted object
has no row (so the explorer's catalog-only read path cannot serve it — proven
by reading the catalog, not by re-deriving the explorer's own logic). For the
`--normal-only` mode (#12233): `normal` and `high` staged together with no
key, where `normal` promotes and no `high` object is read; only `high`
staged, where nothing is written and no ledger row; a keyed run afterwards
that promotes what was left; a `high` duplicate left staged; and `main()`
with a key in the environment, calling no loader and printing no file name.

Every KEK exercised is an ephemeral synthetic key generated in-process; every
fixture byte is obviously fake. No production key material is touched.
