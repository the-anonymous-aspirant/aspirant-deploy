# Lake Skeleton — Garage + DuckLake on scratch storage

Phase-0 substrate for the walkable data-lake interface
(`docs/data-lake-design/DATA_LAKE_DESIGN.md` §11.1 phase 0).

This stack exists so the operator can click through `aspirant-explorer` and
disagree with it while disagreement is still cheap. It holds **only
obviously-synthetic fixtures**, and it is built to be thrown away.

---

## Why it is safe to run this before encryption exists

§11.0 binds: *real personal data must not land on unencrypted storage*, and a
populated disk cannot be encrypted in place. The skeleton is exempt not by
permission but by construction — three properties, each one structural rather
than a matter of discipline:

| Guardrail | How it is enforced |
|---|---|
| Storage is a scratch path expected to be destroyed | Everything lived under `/scratch/lake-skeleton/`. Since the operator's split (system_3 #11565, moved by #12472), Garage's blocks are in `LAKE_SKELETON_DATA_DIR` (`/data/lake-skeleton/garage-data`) and the rest under `LAKE_SKELETON_ROOT` (`/lake/lake-skeleton`). `lake-skeleton.sh` **still refuses to start** if `LAKE_SKELETON_ROOT` points at `/data`, and `destroy` never deletes a directory outside ROOT. See [Where it lives](#where-it-lives-and-the-move-system_3-12472). |
| Nothing real can arrive quietly | Fixtures are self-labelling (`SYNTHETIC — Ada Notarealperson`, dates in 2999, `FAKE-RECORD-00n`). The acceptance check fails if any fixture row stops looking fake. |
| The skeleton cannot outlive itself | Separate compose project (`aspirant-lake-skeleton`), so the `*/5` auto-pull cron that re-ups the production project can neither upgrade it nor resurrect it after teardown. `destroy` removes containers, volumes, and the scratch tree. |

**The moment you want to demo with a real medical PDF, phase 0b is due** — that
is §11.0's stated trigger, not an exception to be made once.

---

## Shape

Three services on a project-local bridge network, **no host ports** (§4 — the
cell's 80 is already internet-exposed, 8081 and 8999 were until system_3 #8801, and the lake must not join
them):

| Service | Image | Role |
|---|---|---|
| `garage` | `ghcr.io/the-anonymous-aspirant/garage:v2.3.0` | S3 object store. Its blocks in `LAKE_SKELETON_DATA_DIR`, its metadata under `LAKE_SKELETON_ROOT`. |
| `catalog` | `ghcr.io/the-anonymous-aspirant/lake-catalog-postgres:16-alpine` | DuckLake catalog database (`lake_catalog_skeleton`). |
| `duckdb` | built locally from `Dockerfile-LakeDuckDB` → `aspirant-lake-duckdb:local` | On-demand DuckDB client (`client` profile); the query engine, not a server. |

**Two are mirrors we pull; the third is ours, so we build it.** `garage` and
`catalog` come from GHCR pinned by digest — the cell cannot reach Docker Hub
(its Wi-Fi dongle TLS-times-out against `registry-1.docker.io` while GHCR answers
in under a second), so those upstream images are staged from the dev box and
pinned, which also keeps the stack off the surprise-upgrade path §4 warns about.
Upgrading either means re-mirroring.

`aspirant-lake-duckdb` is **built from this repo's `Dockerfile-LakeDuckDB`** on
the next `lake-skeleton.sh` run (#4475) — the one image here whose source can
change under a normal PR, so it is the one we build rather than pin. Editing that
Dockerfile takes effect immediately, with no push-to-GHCR-and-repin step: the
running image is always the current Dockerfile. That closes the gap that made
`seed`/`ingest` die for three days behind an un-republished digest (#4134/#4290).
No consumer outside this skeleton pulls it from GHCR, so the publish lane was
retired (system_3 #10808): see § The client image is built locally.

### Versions and why these ones

| Component | Pin | Source |
|---|---|---|
| Garage | `v2.3.0` | Current stable per the [Garage quick-start](https://garagehq.deuxfleurs.fr/documentation/quick-start/); latest semver tag on Docker Hub. |
| DuckDB | `1.5.4` | Current stable. DuckLake v1.0 requires ≥ 1.5.2. |
| DuckLake | v1.0 | [ducklake.select](https://ducklake.select/) stable. |
| Catalog Postgres | `16-alpine` | Matches the fleet's existing Postgres major. |

### The client image is built locally (#4475)

`docker-compose.lake-skeleton.yml` builds `Dockerfile-LakeDuckDB` locally, so a
change to the Dockerfile (a pip pin, a baked extension, the base tag) takes
effect on the next `lake-skeleton.sh` run with no republish. The GHCR republish
lane, `scripts/publish-lake-client.sh` (#4441), was retired by system_3
#10808. Nothing pulls the image from GHCR any more, and its repin wrote the
pin that `tests/lake_client_image_unit.sh` now refuses.

`tests/lake_client_image_unit.sh` builds the client image and probes it, failing
when the built image is missing something the Dockerfile declares. It went in
after the omission that motivated all this (#4290) — #4134 added
`cryptography==46.0.3` on 2026-08-24 and did not repin, so `seed` and `ingest`
both died at `import` inside the container for three days while every suite in
`tests/` stayed green. None of them had ever run the pinned image; they all
pip-install their dependencies into `python:3.11-slim` at test time.

### Two deliberate divergences from the design spec

1. **Separate compose file, not a `lake` service group in `docker-compose.yml`**
   (§4 says the latter). Teardown becomes `compose down -v` instead of a diff
   against the production stack, and the auto-pull cron cannot touch it. §4's
   substantive requirements — pinned images, docker-network only, no new public
   ports — are all honoured. When the *real* lake ships, it should follow §4 and
   live in the production compose; this divergence is skeleton-only.

2. **Garage metadata on the scratch spindle, not the SSD LV** (§4 wants the LV,
   because metadata is hot random I/O and the `/data` disks are 2010-era WD
   Greens). Carving an LV for a stack whose purpose is to be destroyed would
   leave state outside the one path we intend to delete. Performance is
   irrelevant at fixture scale. The real lake should take §4's advice.

## Where it lives, and the move (system_3 #12472)

| Path | Default | Volume | Holds |
|---|---|---|---|
| `LAKE_SKELETON_ROOT` | `/lake/lake-skeleton` | `/lake`, `lake_crypt` beneath LVM | `config`, `lake-skeleton.env`, `garage/meta`, `catalog`, `promote-spool` |
| `LAKE_SKELETON_DATA_DIR` | `/data/lake-skeleton/garage-data` | `/data`, `data_crypt` over RAID1 | Garage's blocks |

Both defaults apply when neither variable is set, as for the cron's
`promote --normal-only`. A `LAKE_SKELETON_ROOT` given without a
`LAKE_SKELETON_DATA_DIR` keeps the one-tree layout, the blocks in
`$LAKE_SKELETON_ROOT/garage/data`; the tests use it. `lake-skeleton.sh` passes
both paths to compose itself, so the mounts are the paths it checked.

Every verb but `move` refuses, before it stops, stages or locks anything:

- a data directory that is a mount point, fewer than two levels deep, ROOT,
  above ROOT, or inside ROOT anywhere but `garage/data`;
- the default ROOT when it does not exist but `/scratch/lake-skeleton` does:
  the lake has not been moved yet, and a run would start an empty one.
  `LAKE_SKELETON_ROOT=/scratch/lake-skeleton` reaches the old tree;
- a ROOT holding `.move-in-progress`: a move into it did not finish;
- an env file naming another ROOT or data directory than the run's;
- `garage/meta` with content while the data directory is missing, as on a
  `/data` that is not mounted.

**`move`** is run by hand, only in a stop window the operator has approved on
#11565. It refuses unless the old tree is a skeleton and both targets are
missing or empty. Then it:

1. takes the promotion lock, so no promotion run is half-way and the cron's
   fires skip;
2. stops the stack and checks that none of its containers still runs;
3. writes `.move-in-progress` into the new ROOT and copies with
   `rsync -aHAX --numeric-ids`: the old tree but `garage/data` to ROOT, and
   `garage/data` to the data directory;
4. compares the copy with the old tree by file count, byte total, and a
   sha256 manifest of every file and every symlink's target;
5. starts the stack only when all three match: it points the copied env file
   at the new paths, removes the marker, and starts `garage` and `catalog`.

On any difference the stack stays down and the marker stays, so no verb runs
on the copy. The old tree is never changed or deleted, by a failed move or a
good one. Afterwards: `verify-at-rest`, `verify`, and one Explorer page load.
`tests/lake_skeleton_move_unit.sh` covers the guards and the move, with a
planted corrupt and a planted missing file.

---

## The layers and their buckets (system_3 #12991)

The lake has five layers, each in a bucket of its own. These are the
operator's names (system_3 #12991). They replace bronze, silver and gold.

| layer | bucket (fresh stack) | env name | holds | written by |
|---|---|---|---|---|
| landing | `lake-landing` | `LAKE_S3_LANDING_BUCKET` | uploads waiting to come in, at `uploads/<upload_id>/` | `explorer-api` (write-only key) |
| raw | `lake-raw` | `LAKE_S3_RAW_BUCKET` | the original files, as they are, at `<source>/<yyyy>/<mm>/<dd>/<sha256>` | the ingest and promotion runners |
| staging | `lake-staging` | `LAKE_S3_STAGING_LAYER_BUCKET` | one cleaned table per modelled source: the DuckLake `main` schema | the runners |
| intermediate | `lake-intermediate` | `LAKE_S3_INTERMEDIATE_BUCKET` | joins and enrichment across sources: the `intermediate` schema | later work (#12989's mail tables) |
| curated | `lake-curated` | `LAKE_S3_CURATED_BUCKET` | what a page or a question reads: the `curated` schema | the fixtures today |

- **Why a bucket per layer.** Garage grants a key per bucket, with no prefix
  ACL, so a bucket is the only fence a key respects. The explorer's upload key
  reaches landing and nothing else, so it cannot overwrite a raw file.
- **Raw keys.** `<source>` is a slug of the dataset id (`gmail`,
  `explorer-upload-documents`), and the date is the day the file was ingested
  (`scripts/lake/layout.py`).
  - The file name is still the plaintext's sha256. A reader can check what it
    fetched against its key, and promotion re-hashes every copy.
  - Dedup is the catalog's sha256 lookup before any write, as it was before. A
    file the lake already holds is skipped.
  - A run that dies between the PUT and the catalog row leaves an orphan under
    that day's folder. A later day's run writes its own copy, and the orphan
    stays. `verify-at-rest` check 7 lists it, since no catalog row names it.
- **Tables.** One DuckLake catalog. The `main` schema, today's tables, is the
  staging layer and writes under the attach's `DATA_PATH`, the staging
  bucket. The `intermediate` and `curated` schemas each carry their own bucket
  as an absolute path in the catalog's `ducklake_schema` row.
  - DuckLake 1.5.4 has no option for a schema's data path, so `up` writes that
    row (`layout.py ensure-schemas`), and only on a schema with no table yet.
  - `verify` checks every schema's path after each `up`. A DuckLake upgrade
    that changed the column would show there.
- **Stored names that keep the old words.** The Garage keys
  `lake-skeleton-explorer-staging-wo` and `lake-skeleton-staging-lister`, their
  env names (`EXPLORER_S3_STAGING_*`, `LAKE_S3_STAGING_LISTER_*`), the catalog
  role `staging_lister` and its tables `staged_uploads*` keep "staging" for
  what is now landing. Renaming them would re-issue keys and touch the
  explorer's reads, with no change in what each can reach. So when "staging"
  appears in a key's or role's name, it means landing.
- **A lake from before the split** names `LAKE_S3_BUCKET` in its env file and no
  layer bucket. Every verb that reaches the lake refuses on it (`layout_check`)
  until `move-layers` has moved it in a stop window (#12991-A2). `status`,
  `down` and `destroy` still work.

### Moving a lake into the layers: `move-layers` (system_3 #12991-A2)

`move-layers` moves a lake from the single-bucket layout into the five
buckets. It is run by hand in a stop window the operator has approved, and
nothing schedules it. `scripts/lake/move_layers.py` does the moving, in the
duckdb client; the verb fences it.

**What it moves:**

| from | to |
|---|---|
| a raw file at `bronze/blobs/sha256/<ab>/<cd>/<sha256>` | `lake-raw`, at `layout.raw_key(dataset_id, ingested_at, sha256)`; a row with no dataset goes under `unlabelled/` |
| a table file under the old data path `bronze/` | the same relative path in `lake-staging` |
| an upload waiting at `bronze/staging/<id>/…` in the old upload bucket | `uploads/<id>/…` in `lake-landing` |
| a `gold_<name>` table | `curated.<name>` |

Encrypted files are copied byte for byte. Their sha256 is of the stored
bytes, so no key is loaded.

**In order:**
1. It refuses unless the env file is in the old layout (`LAKE_S3_BUCKET`, no
   raw bucket) or a marker, `$ROOT/move-layers.in-progress`, says an earlier
   run did not finish.
2. It takes the promotion lock, so the 5-minute promotion fires skip.
3. It writes the marker, holding the two old bucket names. From then on every
   other lake verb refuses (`layout_check`), the 5-minute `list-staged`
   included.
4. It starts garage and the catalog, and creates the five buckets and their
   grants. The bucket names are not written to the env file yet.
5. It refuses while a lake writer runs: the duckdb client, the promoter, the
   lister, the Gmail linker, or `explorer-api`, which writes landing. A marker
   this run wrote is then taken back.
6. `move_layers.py` writes a move list to `$ROOT/move-layers/moves.tsv`: every
   object's old and new key, and the sha256 of the bytes as they are read.
   It copies each object server side, then re-reads every copy against its
   hash. One mismatch stops the run here, with the catalog and the env file
   untouched, and names the key.
7. It commits the catalog in order: (a) the data path becomes
   `s3://lake-staging/`; (b) the `intermediate` and `curated` schemas get their
   paths; (c) one DuckLake transaction rewrites `asset_inventory.object_key`
   and moves the `gold_` tables to `curated`. DuckDB cannot write the metadata
   catalog and the lake in one transaction, so these are separate steps, each
   safe to run again.
8. Every key the bootstrap issues loses read, write and owner on both old
   buckets. Without this the upload key would still write the old upload
   bucket, and the runner and read-only keys would still reach the old lake
   (security, #13785). `garage bucket info` must then list no key on either
   bucket; a key still listed is named, and the run stops.
9. It writes the five bucket names into the env file and syncs the explorer's
   copy into the deploy `.env`. It then moves the marker to
   `$ROOT/move-layers/moved-from.env`, which keeps the old names.
10. It runs `up`, then `verify`. `verify` now also attempts a lister write on
    each layer bucket, and requires it to be refused.

**If it stops**, read its last lines, fix what they name, and run it again.
A second run reads the move list and skips every object already copied with a
matching hash. It carries on from the step that failed. Until a run finishes,
the env file names the old buckets, and every reader still finds the old
files.

**The old buckets** are only read, and are kept, with no key granted on them.
Removing them is a separate verb, after #12991-V1.

**The operator's commands**, from the aspirant-deploy checkout:

```bash
docker compose --profile explorer stop explorer-api   # it writes landing
scripts/lake-skeleton.sh move-layers                  # prints each step and the counts per kind
# then deploy the explorer that reads LAKE_S3_LANDING_BUCKET (#12991-A3), and start it:
docker compose --profile explorer up -d explorer-api  # or explorer-decrypt-up if it decrypts
```

### Putting a dataset's rows back after the move: `restore-rows` (system_3 #12526)

`restore-rows DATASET VERSION` puts a dataset's catalog rows back as they were
at catalog snapshot `VERSION`, with their raw files. It was written for
DS-2026-0001. A fixture reseed on 2026-11-02 dropped its six
`asset_inventory` rows (system_3 #10513). Its six raw files were not deleted,
and the rows can still be read at snapshot 10. `move-layers` moved only the
files that live rows name, so the six files stayed in the old bucket, where
no key may read them. `scripts/lake/restore_rows.py` does the work in the
duckdb client, and the verb fences it.

**In order:**
1. It refuses unless the arguments have their shapes (`DS-YYYY-NNNN`, a
   snapshot id above 0), the env file names the layer buckets, and
   `$ROOT/move-layers/moved-from.env` names the old bucket.
2. It takes the promotion lock, starts garage and the catalog, and refuses
   while a lake writer runs. These are the same writers `move-layers` checks
   for, `explorer-api` included.
3. It grants the lake key read on the old bucket. From then on an EXIT trap
   takes the grant back, so a failure or a Ctrl-C does not leave it in place.
4. `restore_rows.py`:
   - It reads the dataset's rows at `VERSION` whose sha256 is not live now.
     It refuses if there are none, or if any row's key is not the old
     `bronze/blobs/sha256/` shape.
   - It works out each row's raw key, the same rewrite `move-layers` gave
     every live row.
   - It hashes each file's stored bytes in the old bucket and writes
     `$ROOT/restore-rows/<dataset>-v<version>/restore.tsv`.
   - It refuses if a raw key already holds other bytes, unless an earlier run
     of this restore listed that key.
   - It copies the files server side and re-reads every copy against its
     hash. One mismatch stops the run before the catalog is touched.
   - Then ONE DuckLake transaction inserts the rows, field for field as they
     were with only `object_key` rewritten, and the `ingest_runs` rows at
     `VERSION` that those rows name and that are not live now. It counts
     every lake table before and after, and rolls back unless the only change
     is those two tables growing by what was planned. It prints the counts.
   - No key is loaded: the files are copied as ciphertext.
5. `old_buckets_revoke` takes the grant back and proves, with
   `garage bucket info`, that no key holds one. Last, it says to run
   `verify-at-rest`.

Nothing is deleted, in either bucket. A second run finds the rows live and
does nothing.

**The operator's commands**, from the aspirant-deploy checkout:

```bash
docker compose --profile explorer stop explorer-api   # a lake writer
scripts/lake-skeleton.sh restore-rows DS-2026-0001 10 # prints each step and the row counts
scripts/lake-skeleton.sh verify-at-rest
docker compose --profile explorer up -d explorer-api  # or explorer-decrypt-up if it decrypts
```

### Removing the old buckets: `remove-old-buckets` (system_3 #13808)

`remove-old-buckets` deletes the two buckets `move-layers` left behind. They
are read-only leftovers until this runs: no key has a grant on either
(`old_buckets_revoke`, above), but their bytes are still on disk, and the old
upload bucket can still hold a `sensitivity=high` upload as plaintext, waiting
there since before the move. `scripts/lake/remove_old_buckets.py` does the
checking and the object deletes, in the duckdb client; the verb fences it and
does the rest, which needs the host: the throwaway key and the bucket-level
deletes.

**In order:**
1. It refuses unless `$ROOT/move-layers/moved-from.env` names both old
   buckets, and neither is also a current layer bucket.
2. It takes the promotion lock, starts garage and the catalog, takes the
   catalog lock, and refuses while a lake writer runs — the same checks
   `move-layers` and `restore-rows` take.
3. It refuses if `garage key list` names a key `lake-skeleton-remover`
   already, or cannot be read: the trap below cannot fire on a kill past it,
   so a dead run can leave one. The refusal gives `garage key delete --yes
   <id>` for each. By the list, not `garage key info <name>`: on Garage
   v2.3.0 key names are not unique (a second `key create` with a name in use
   succeeds), and `key info <name>` fails once two keys share the name,
   which would read as no key at all (measured in
   `tests/lake_remove_old_buckets_garage_unit.sh`).
4. It creates that key, with **read and write on the two old buckets only**
   — never `--owner`, since the key only has to delete objects, not the
   buckets themselves — granted to the key's id. No standing key is ever
   granted here. The id and the secret are read once, from `key create`'s
   own output, and the secret goes straight to a 0600 file in a 0700 scratch
   directory; the shell variable is blanked. From before the key exists an
   EXIT/INT/TERM trap deletes the scratch directory and the key by its id,
   which takes every grant of it with it, whatever the run ends with.
5. `remove_old_buckets.py` checks every object in both old buckets against
   `move-layers/moves.tsv` and every `restore-rows/*/restore.tsv`: a plain
   union of what a move or a restore copied, keyed by the old bucket's own
   key, to the sha256 it hashed before copying. An object not in that
   record, or whose stored bytes no longer hash to what the record says, is
   printed with its key and size, and **nothing is deleted, in either
   bucket.** There is no override: an operator who wants such an object gone
   deletes it by name, as a separate act (analyst c89744 on #13808: an
   uncatalogued blob, such as DS-2026-0001's six before #12526 restored their
   rows, is exactly this case).
   Only once both check clean does it delete, the old upload bucket first:
   every object, in batches, re-listing each bucket afterward to confirm
   nothing is left.
   The credentials reach this run as that one file, mounted read-only and
   read by the script, never through the container's environment or an argv
   (security c98129 on #14251, applied here by c101180 on #13808):
   `docker inspect` and `/proc/<pid>/environ` show nothing. The container is
   `--rm`.
6. The key is deleted by its id and proven gone: `garage key list` is read
   and names no `lake-skeleton-remover`. A delete that fails, or a list that
   cannot be read, is not taken as gone: the run stops, exits non-zero, and
   prints the delete to run by hand. Then `old_buckets_revoke` runs on both
   old buckets: every standing key's grant re-denied, and `garage bucket
   info` must list no key at all on either.
7. The old upload bucket's unfinished multipart uploads are cleared
   (`garage bucket cleanup-incomplete-uploads`), then the bucket is deleted
   and proven gone — `garage bucket info` fails **and** `garage bucket list`
   does not name it; an empty bucket that still exists is not gone. Then the
   old lake bucket, the same way.
8. `$ROOT/move-layers/removed.env` is written, naming both old buckets and
   when. A second run reads it and does nothing.

**If it stops**, read its last lines, fix what they name (most likely: an
uncatalogued object in one of the old buckets), and run it again. Nothing
already deleted is re-deleted; nothing already checked clean is re-checked
from a different starting point, since a bucket either way loses nothing
until both check clean.
A run killed past its trap (SIGKILL, an OOM kill, a host crash) can leave the
throwaway key, and `move-layers/remove-scratch/creds` (0600) beside it, until
the next run: step 3 refuses on the key and names its delete, and once it is
deleted the next run's `rm -rf` clears the scratch directory first. Security
waived a check in `verify` for this (c101236 on #13808): the key is of no use
to the one user who could read it, who can already drive Garage's admin CLI.

**What "gone" does not cover.** Garage frees the data blocks a deleted bucket
held through its own block garbage collection, not at `bucket delete`.
Measured on v2.3.0 (`tests/lake_remove_old_buckets_garage_unit.sh`, which
prints both): just after the verb finishes, `garage stats` counts no bucket
and no object of the old pair, but the block manager's RC entries and the
data directory's size are unchanged, and the `block_ref` row's `GcTodo`
column holds every block the objects used. So the blocks are queued for
Garage's GC, not yet freed; when the GC frees them is Garage's schedule,
not measured here. This does not block the verb: its requirement is that the
buckets are removed, which Garage's own commands confirm. The old upload
bucket's plaintext stops existing on disk only once that GC has run; until
then it is unreachable through any key or bucket, and stays on `/data`'s
dm-crypt volume (`data_crypt`, layer 1).

**The operator's commands**, from the aspirant-deploy checkout, once V1
(#13786) and #12526's restore (if it applies to this lake) are done:

```bash
scripts/lake-skeleton.sh remove-old-buckets   # prints each step and the object counts
```

## Backup (system_3 #14250)

`scripts/lake-skeleton.sh backup` takes one restic snapshot of the whole lake.
A cron runs it every night (system_3 #14252), and it can be run by hand at any
time. One snapshot holds three things, taken in this order:

1. **The catalog**: `pg_dump -Fc` of `lake_catalog_skeleton`, which holds the
   wrapped keys and never the KEK.
2. **Garage's metadata**: a `garage meta snapshot`, copied out of Garage's
   own snapshot directory.
3. **Garage's blocks**: `$LAKE_SKELETON_DATA_DIR`. A `high` object is only
   ever ciphertext here.

The catalog is dumped first and the blocks are read last. Lake objects are
only added, so everything the dump names is in the metadata snapshot, and
everything that snapshot names is on disk before restic reads the blocks. The
dump and the metadata copy are staged in `$LAKE_SKELETON_ROOT/backup-stage`
(0700, on `/lake`) and removed when the run ends. They have the same paths
every night, so restic finds the previous snapshot and skips unchanged files.
An unchanged lake adds a few KiB, and a new 400 kB block adds about 400 kB
(`tests/lake_backup_unit.sh`).

**Targets** (`lake_backup_targets` in `scripts/lake-skeleton.sh`):

| Target | Repository | When |
|---|---|---|
| `data` | `/data/aspirant/backups/lake` (`LAKE_BACKUP_DATA_REPO`) | always; a failed write fails the run |
| `ssd` | `<mount>/lake-restic`, mount `/mnt/lake-backup` (`LAKE_BACKUP_SSD_MOUNT`) | only while `findmnt` shows a filesystem mounted exactly there; otherwise the run prints `skipped: /mnt/lake-backup not mounted` |

To add the SSD, mount it at `/mnt/lake-backup` (or set
`LAKE_BACKUP_SSD_MOUNT`) and give this user write access to it. The next run creates
its repository. No code changes. Every target is tried, even after one fails,
and the run fails if any did.

**Retention**: 14 daily, 8 weekly and 12 monthly snapshots, by `restic forget
--prune` after each backup. restic also keeps the oldest snapshot while a rule
has buckets it cannot yet fill, so a young repository keeps its first one.

**The password.** restic always encrypts. The password is in
`$LAKE_BACKUP_PASSWORD_FILE`, by default `/lake/lake-backup/lake-backup.pass`,
mode 0600 (security c91076 and c91081 on system_3 #14250). The first run makes
it from 32 random bytes, and it reaches restic only as `RESTIC_PASSWORD_FILE`,
a path. It is never in an argv, an environment value or the output. It lives
outside `$LAKE_SKELETON_ROOT`, so `destroy` never deletes the key along with
the lake it backs up. It is also off `/data`, so losing `/data` does not take
the key with the first repository. A `LAKE_BACKUP_PASSWORD_FILE` under either
is refused. If a repository already exists, a missing password file is
refused, not remade, because a new password cannot open the old repository.

**The operator's two steps, once, before the first backup:**

1. Make the password's directory. `backup` stops and prints this command
   while the directory is missing, and never falls back to another place:

   ```bash
   sudo install -d -o aspirant -g aspirant -m 700 /lake/lake-backup
   ```

2. After the first backup, take the offline copy. Read the file once, from
   your own machine, and keep what it prints off the cell:

   ```bash
   ssh <cell> cat /lake/lake-backup/lake-backup.pass
   ```

   Never print it inside tmux on the cell: the fleet's agents read pane
   scrollback with `tmux capture-pane`.

   Keep it apart from the KEK, and never on the SSD or inside a repository.
   Until this copy exists, no snapshot can be recovered once the cell is lost.

**Reading a backup**, from the cell:

```bash
export RESTIC_PASSWORD_FILE=/lake/lake-backup/lake-backup.pass
restic -r /data/aspirant/backups/lake snapshots
restic -r /data/aspirant/backups/lake restore latest --target /scratch/restore-check
```

A restore needs two things that are not on the cell's disks: this password,
to open the snapshot, and the KEK, to read a `high` object in it.

### The restore test (system_3 #14251)

`scripts/lake-skeleton.sh restore-test [data|ssd]` restores the newest snapshot
of one target (default `data`) and compares it with the live lake. A monthly
cron runs it (system_3 #14252), and it can be run by hand. It only reads the
live lake. It prints one verdict line and exits with its code:

| Exit | Verdict line | Meaning |
|---|---|---|
| 0 | `restore-test: PASS - snapshot <id> (<time>, <target>): N object(s) hashed (...)` | every check below held |
| 1 | `restore-test: FAIL - ...` | a check failed, or a restore step did; the findings above the line name each one |
| 2 | `restore-test: REFUSED - ...` | a precondition failed and nothing was restored |

It refuses while the backup lock is held, while the password file is missing
or not 0600, while the target has no repository or no snapshot, while
`$LAKE_SKELETON_ROOT` is not on dm-crypt, while there is less room there than
the snapshot's restore size plus 10% and 1 GiB, while the live lake is down,
and while `lake-skeleton.env` has no read-only credentials.

What it does:

1. `restic restore` of the newest `lake-nightly` snapshot into
   `$LAKE_SKELETON_ROOT/restore-test` (0700, on dm-crypt). The traps delete
   that directory, the throwaway containers and their network on every way
   out, including INT and TERM. A run killed past the traps leaves the
   directory, and `destroy` refuses the unknown entry rather than delete
   around it. The next run empties it first.
2. A throwaway Garage started on the restored `db.lmdb` (as
   `meta/db.lmdb/data.mdb`), the restored blocks and a fresh config, with no
   admin API. It gets a new node id, a layout and one new `--read` key. The
   restored metadata holds every live key's secret, and none of them is used.
   This answers the question above: a restored `db.lmdb` serves its objects
   under a new node and layout (shown on a throwaway Garage v2.3.0, c98122 on
   system_3 #14251).
3. A throwaway Postgres with every catalog role made NOLOGIN, and the dump
   loaded by `pg_restore --exit-on-error --single-transaction --no-owner
   --no-acl`.
4. Both containers run as this user, on an `--internal` network, and publish
   no port.
5. `scripts/lake_restore_compare.py`, in the lake client image, runs three
   times and never on two networks: `restored` on the throwaway network,
   `live` on the live lake's network with the explorer's read-only key and
   `explorer_ro`, and `compare` with no network. Each run's credentials are a
   0600 file mounted read-only and read by the script, never through the
   container's environment (security c98129 on system_3 #14251). An error
   text, such as a failed attach that quotes its DSN, has every credential
   replaced with `<redacted>` before it is stored, printed or cut to length,
   and nothing reaches the output as a raw traceback (security c98200).

The checks, each a named finding:

- **rows**: the restored catalog has at least one `asset_inventory` row.
- **snapshot**: the live catalog has the restored catalog's newest snapshot
  version S, with the same time.
- **catalog**: `asset_inventory` at S is the same set of rows restored and
  live, and every DuckLake table has the same row count at S. The live catalog
  is read at S, so writes after the backup do not count. Plain Postgres tables
  (`staged_uploads` and the like) cannot be read at S and are not counted.
- **objects**: every catalogued object is read in full from the restored
  Garage and hashed. A `normal` object must hash to its row's `sha256`. A
  `high` object is ciphertext and the KEK is not used, so it must hash the
  same as the live stored bytes. A listing alone proves nothing: a Garage
  with its metadata and none of its blocks still lists every object.
- **uncatalogued**: every object in the restored raw bucket has a row.

Two cases are named, not failed. An object restored with no row in the dump is
named "catalogued after the dump" when the live catalog has its row now. The
writers put the object before the row, and the backup dumps the catalog
before it snapshots Garage. A `high` object gone from the live lake is named
when the live catalog no longer lists it. If the live catalog still lists it,
the live object is lost and the backup is its only copy, so the run FAILs. A
run that compared no object at all FAILs.

**What a snapshot does not hold.** From Garage's metadata directory it holds
only the `garage meta snapshot` copy, one `db.lmdb` file (checked on a
throwaway Garage v2.3.0 from the pinned image, 2026-12-14). It does not hold
Garage's `node_key`, `cluster_layout`, `data_layout` or `peer_list`, nor
`config/garage.toml`, nor `lake-skeleton.env` with the S3 keys and catalog
passwords. On a rebuilt cell, `up` makes all of these again: new credentials
(then `explorer-env sync`), a new node key and a new layout. A restored
`db.lmdb` serves its objects under a new node and layout, and the restore test
(above) shows it on every run.

**Why restic.** It was compared with two other ways of keeping nightly copies:

- *borg* also deduplicates and encrypts. It is not installed on the cell
  (`command -v borg` finds nothing), and borg 2 repositories cannot be read
  by borg 1, so a copy read years from now depends on the borg major version
  at hand.
- *rsync into hard-linked daily directories* needs nothing new, but it stores
  a changed file again in full and does not encrypt, so the SSD would need
  LUKS of its own before it could leave the box.

restic 0.16.4 is already installed on the cell from Ubuntu's archive
(`dpkg -l restic`: `0.16.4-2ubuntu0.24.04.3`). It deduplicates by content
chunk and encrypts every repository, so the SSD is safe to carry off the box.
Its repository is plain files, so one format serves `/data` and the SSD.

## Operating it

Run from a checkout on the cell (`~/aspirant-deploy` post-merge):

```bash
scripts/lake-skeleton.sh up       # start + bootstrap bucket, key, catalog
scripts/lake-skeleton.sh verify   # acceptance checks
scripts/lake-skeleton.sh explorer-env sync  # copy the explorer's credentials into .env
scripts/lake-skeleton.sh rotate-explorer-ro  # new explorer_ro password (see "Rotating")
LAKE_KEK_FINGERPRINT=<fp> scripts/lake-skeleton.sh explorer-decrypt-up  # decrypt on; asks for the KEK
LAKE_KEK_FINGERPRINT=<fp> scripts/lake-skeleton.sh lake-key-load  # after a restart: the KEK, once, to every holder awaiting it
LAKE_KEK_FINGERPRINT=<fp> scripts/lake-skeleton.sh gmail-holder-up  # build and start the Gmail holder; it then awaits the KEK
scripts/lake-skeleton.sh status   # containers, published ports, disk use
scripts/lake-skeleton.sh down     # stop, keep data
scripts/lake-skeleton.sh destroy  # stop and delete every byte it owns; refuses real data (see Teardown)
scripts/lake-skeleton.sh move     # by hand, in a stop window: move to the split placement (see Where it lives)
scripts/lake-skeleton.sh backup   # one restic snapshot of the lake in every target (see Backup)
```

`up` is idempotent: it generates `garage.toml` and the credentials env-file only
when absent, assigns a Garage cluster layout only when the node has no role yet,
and creates the bucket and access key only when they do not already exist.

A rebuild from an empty `$LAKE_SKELETON_ROOT` issues **new** explorer
credentials. The explorer reads them from this checkout's `.env`, not from the
skeleton's env file, so `up` ends by comparing the two. When they differ, run
`explorer-env sync` and recreate `explorer-api` (system_3 #9074).

### The explorer's read-only credentials

`up` issues **four** Garage keys, over the five buckets, and the catalog identities below:

| identity | grant | used by |
|---|---|---|
| `lake-skeleton-rw` | `RW` on all five buckets | fixtures, verify, the skeleton itself, the ingest and promotion runners (#4121-E) |
| `lake-skeleton-explorer-ro` | `R` only, on raw, staging, intermediate and curated; nothing on landing | `explorer-api` (the mediated bridge, #2409-D2) |
| `lake-skeleton-explorer-staging-wo` | `W` only, on landing | `explorer-api`'s upload path (#4121-B) |
| `lake-skeleton-staging-lister` | `R` only, on landing | the landing lister (#11615) |
| `ducklake` | catalog owner | the skeleton |
| `explorer_ro` | `SELECT` only | `explorer-api` |

The read-only pair is what makes the lake bridge a mediated **read** path rather
than a mediated read-write one. That distinction is the basis on which the
bridge was authorised, so it is issued here rather than by hand.

It is issued here for a specific reason: both credentials once existed only as
manual artifacts on a single host. `destroy` and `up` is an acceptance
criterion of this skeleton — rebuilding is how its correctness is shown — so a
bound that lives in one machine's memory disappears on exactly the operation
this document tells you to perform, and nothing would have reported it.

`verify` proves the bound rather than restating it: it attempts a `PUT` with the
read-only key and a `CREATE TABLE` with the read-only role, and **fails if
either succeeds**. It also checks each can still read, because a credential that
can do nothing is a broken explorer wearing the costume of a working guardrail.

### The landing bucket and the explorer's write-only key

Uploads (#4121) need a key that can write. Garage grants a key per **bucket**,
with no prefix ACL, so a write key on raw could overwrite any sealed blob.
The fence is therefore a bucket of its own, landing
(`LAKE_S3_LANDING_BUCKET`; called the staging bucket before #12991). The
explorer's upload key can write there and nowhere else. The runners stay the
only writers to the layer buckets; the promoter reads, promotes and deletes
out of landing.

The key is write-only, not read-write, on purpose: `sensitivity=high` uploads
wait in landing, unwrapped, until the operator-attended promotion run, and a
key that cannot read landing cannot hand them back out of a compromised
`explorer-api`. The cost, measured on this Garage version (2026-11-02): such a
key can create, upload, complete and abort a multipart upload, but is denied
`ListParts` and `ListMultipartUploads`, so resume keeps its own ledger of part
ETags rather than asking Garage.

**Write-only is not append-only.** The same measurement found the key can
`DeleteObject` (and so overwrite) an object it wrote in landing. Confidentiality
holds, but a compromised `explorer-api` could replace or delete a staged upload
between completion and promotion. The integrity of a staged object therefore
rests on the upload ledger's per-part SHA-256 and on promotion re-verifying the
whole object against it before it enters raw (#4121-C/E). `verify` prints
this as a `[measured]` line on every run, so a Garage upgrade that changes it
shows up there.

`up` refuses outright if two layers name the same bucket.

`up` re-asserts the grants in both directions on every run, and `verify` proves
each one by attempting it: a multipart upload into landing must succeed;
reading or listing landing, and reading or writing any layer bucket, must be
denied; the runner must be able to read and delete the probe. `explorer-env
sync` copies the five `LAKE_S3_*_BUCKET` names and `EXPLORER_S3_STAGING_*`
into the deploy `.env` with the read-only pair, all or nothing.

Credentials (Garage access keys, catalog passwords) are generated at `up` and
written to `$LAKE_SKELETON_ROOT/lake-skeleton.env`, mode 600. They live under
ROOT with everything else, so `destroy` takes them too — a fresh
`up` mints new ones. The stack has held real records since the first ingest
(#4271), so these are live credentials. Never pass one on a command line or print
one, and rotate any that leaks.

### The landing lister: what waits in landing, in the catalog (system_3 #11615)

Its names still say "staging", which since #12991 means landing (see the
layer table above).

A `high` upload waits in landing until an attended, keyed promotion run moves
it into raw, and a `normal` one until the next no-key run (below). Until
then no explorer page could show it: the explorer reads the
catalog, and the catalog knew only promoted files. `lake-skeleton.sh
list-staged` mirrors staging into two catalog tables the explorer's read-only
role can read:

- `staged_uploads`: one row per staged upload, from its `manifest.json` only:
  `upload_id`, `bucket`, `sensitivity`, `source_filename`, `mime`,
  `size_bytes`, `upload_time`.
- `staged_uploads_read`: one row, `read_at`, `interval_seconds`,
  `upload_count` and `skipped_count`, so the page can say when staging was
  last read and show the list as out of date when a run has failed.
  `skipped_count` is how many uploads the run found but could not read (no
  manifest, or one that does not parse): the page counts them as waiting
  rather than showing nothing (design c75275 on system_3 #12113). The run's
  log names their upload ids only. `up` adds the column to a catalog made
  before it, nullable with no default, so a row an older lister wrote reads
  `NULL`, "not recorded". **Deploy order:** run `up` on the cell before
  deploying a lister that writes the column. The other order makes each
  run's write fail, so `read_at` ages and the page says "out of date" until
  `up` runs (security c75284 on system_3 #12113).

Security's conditions (c71659 on #11611, c71693 on #11615), and how they are
met:

- **A key of its own,** `lake-skeleton-staging-lister`: read on landing only.
  `up` re-asserts `deny --write` on landing and `deny --read --write` on each
  layer bucket every run. It never uses the promotion runner's key, which can write the
  whole lake.
- **Listings and manifests only, never a payload object.** A staged `high`
  upload is plaintext.
- **A catalog role of its own,** `staging_lister`: `SELECT, INSERT, DELETE` on
  `staged_uploads`, `SELECT, INSERT, UPDATE` on `staged_uploads_read`, nothing
  else. `up` creates both tables as `ducklake`, the catalog owner, so the role
  owns neither and `explorer_ro` can read both.
- **One transaction per run, after a listing that succeeded:** every row
  deleted (`DELETE`, not `TRUNCATE`), the new rows inserted, the stamp
  updated. A failed run writes nothing, so `read_at` ages. An upload promoted
  or removed by hand drops out at the next run. A manifest that cannot be read
  is left out, by id.
- **Logs carry counts and upload ids, never a file name.** Errors are logged by
  type only, since an error's text can quote an object key.
- **Fail closed:** with its key or its role missing, it writes nothing, says so
  in one line and exits 2.

It runs in its own compose service, `staging-lister`, which holds only those
two credentials. It is meant to run every 5 minutes (`INTERVAL_SECONDS = 300`
in `scripts/lake_list_staged.py`), but as of 2026-11-30 that line is in
neither system_3's `cron/crontab.manifest` nor the cell's crontab, so
`read_at` is only as new as the last `list-staged` run by hand. Installing it
is system_3 #12936.

The service has no network of its own (system_3 #12936, as #14289 did for
`promoter-normal`). It runs in garage's network namespace
(`network_mode: service:garage`), so it reaches `garage` and `catalog` by
name but adds no interface to the `lake` bridge. On the bridge, each
5-minute run would add and then remove a veth, and every Chromium on the host
takes that as a network change and aborts its requests in flight
(`net::ERR_NETWORK_CHANGED`). To check it, watch
`docker events --filter type=network` across a run: it shows no `connect` or
`disconnect` on `aspirant-lake-skeleton_lake`.

`verify` proves the bounds by attempt:

- the key can list landing, and is refused a write there and any read of a
  layer bucket;
- the role is refused an insert into another catalog table;
- `explorer_ro` can read both tables;
- the role owns neither.

### Promoting uploads that need no key, every 5 minutes (system_3 #12233)

`lake-skeleton.sh promote --normal-only` promotes every staged `normal`
upload, a `docs` or `general` one that declares `normal`, and leaves each
`high` one staged for the keyed run. Cron runs it every 5 minutes, so a
`docs` upload reaches Documents within about 5 minutes of its upload. The
line is in system_3's `cron/crontab.manifest`, and the operator adds it to
the cell's crontab. How it holds no key, and what it writes:

- **Its own service,** `promoter-normal`: the runner's read-write key and
  the owner's DSN, since promoting a `normal` upload is the runner's work
  (copy into raw, delete from landing, write the row). It has no KEK
  mount, no KEK variable, no spool, and no other service's credentials. The
  runner, run with `--normal-only`, calls neither key loader and refuses a
  key passed to it.
- **A `high` upload is not read.** The runner reads its manifest, as it
  must to learn the sensitivity, counts it as waiting for the key and steps
  over it before any read of its object. It stays staged, object and
  manifest, and a staged duplicate of a `high` upload is left for the keyed
  run to clean up. An upload from a bucket the runner does not know is `high`
  by the fail-closed map, so it waits too.
- **One run at a time.** Both modes take `lake-promote.lock` on the runtime
  tmpfs. A cron fire that finds it held prints one line and exits 0. A keyed
  run waits up to 10 minutes for a cron fire to end, then refuses.
- **The ledger gets a row only when the run changed something:** an upload
  promoted, or a staged duplicate cleaned. A run that found nothing, only
  uploads waiting for the key, or only uploads that failed writes none, so
  `ingest_runs` is not buried under a row every 5 minutes. The cron log
  keeps every run.
- **One line per run,** with its UTC start time: how many uploads were
  staged, promoted, cleaned, waiting for the key and failed, and the run id
  when it wrote a ledger row. Never a file name. A failure is named on stderr
  by upload id and error type only. It exits 0 when nothing failed, even with
  `high` uploads waiting, and 1 when an upload failed.
- **No network of its own** (system_3 #14289). `promoter-normal` runs in
  garage's network namespace (`network_mode: service:garage`), so it reaches
  `garage` and `catalog` by name as before but adds no interface to the
  `lake` bridge. When it joined the bridge, each 5-minute run added and then
  removed a veth, and every Chromium on the host took that as a network
  change and aborted its requests in flight (`net::ERR_NETWORK_CHANGED`),
  which failed the fleet's browser tests at each firing. To check it, watch
  `docker events --filter type=network` across a firing: it shows no
  `connect` or `disconnect` on `aspirant-lake-skeleton_lake`.

### The Gmail attachment linker (system_3 #11557)

A Gmail run pulled with `--attachments` (`docs/GMAIL_INGEST.md`) stores each
attachment part as its own `message_attachment` object under
`attachments/<sha256>`. Which message and part a blob came from is written
separately, after a fully successful ingest, into one table:

- `gmail_attachment_links`: `message_id`, `part_id`, `sha256`, and nothing
  else. It holds no file name, type or size. Each column is CHECKed to its
  shape, and the key is `(message_id, part_id)`.

Security's A6 (c75385 on #11557, amended in c75393), and how it is met:

- **A catalog role of its own,** `gmail_linker`: `INSERT` on
  `gmail_attachment_links` and nothing else, not even `SELECT`. `up` creates
  the table as `ducklake`, so the role owns nothing and `explorer_ro` can read
  it. The ingest itself still attaches as `ducklake`; moving it off the owner
  is not part of this.
- **Its own step and its own service,** `gmail-linker`, which holds only that
  role's DSN: `lake-skeleton.sh link-gmail <run>/links.json`. Only that file
  is mounted, read-only, at `/source/links.json`. The run's directory, with
  the export and the attachment blobs, never is.
- **Writes are `INSERT ... ON CONFLICT DO NOTHING`, with no conflict target,**
  in one transaction, so a re-run is a no-op. A conflict target would need
  `SELECT` on its columns: measured on Postgres 16, it is refused without it.
- **A link row only for a part the pull wrote and hashed** (A6b). Parts refused
  at fetch are listed apart in `links.json` and get no row.
- **The run directory goes only after both steps succeed** (A6a). See
  `scripts/gmail/gmail_pull_and_ingest.sh`; `--link-run=<run id>` repeats the
  link step for a kept run.

`verify` proves the role's bounds as the role itself (A6c): an insert of an
existing key with `ON CONFLICT DO NOTHING` succeeds; `SELECT`, `UPDATE` and
`DELETE` on the table, and an `INSERT` into another catalog table, are
refused; the role owns no relation and has no superuser, create or bypass
flag. Every write it attempts is rolled back. `explorer_ro` can read the
table. `tests/lake_gmail_link_unit.sh` runs the same probes, and the job,
against a throwaway Postgres 16 with `up`'s own bootstrap.

### The Gmail key holder's grants (system_3 #14169)

The Gmail key holder (#14104) runs the pull, the ingest and the link once a
day, as plain processes in a service with no docker socket. So it cannot
borrow the owner's credentials the way `lake-skeleton.sh ingest` does. Security's
condition 3 (c83518 on system_3 #12990) gives it its own key and its own
catalog role, each as narrow as those steps need. `up` makes both, only when
missing, and re-asserts every grant on each run:

- **The key,** `lake-skeleton-gmail-holder`: **write** on the raw bucket, and
  no read or list there, because the ingest PUTs each encrypted object and
  reads none back. **Read and write** on the staging layer, DuckLake's
  `DATA_PATH`, because the ingest reads `asset_inventory` to skip what it has
  already loaded. Nothing on landing, intermediate or curated. Its pair is
  `LAKE_S3_GMAIL_HOLDER_ACCESS_KEY` / `_SECRET_KEY`.
- **The role,** `gmail_ingest`: it may **append** rows to the lake's existing
  tables, and nothing more. A DuckLake append, read off Postgres's own
  statement log on a scratch catalog, needs `SELECT` on the `ducklake_*`
  metadata tables, `INSERT` on `ducklake_snapshot`, `ducklake_snapshot_changes`,
  `ducklake_data_file` and `ducklake_file_column_stats`, and `INSERT` (the
  first append to an empty table) and `UPDATE` (every later one) on
  `ducklake_table_stats` and `ducklake_table_column_stats`. Those are its
  grants. Creating, altering or dropping a lake table writes
  `ducklake_table`, `ducklake_column` or `ducklake_schema`, and deleting rows
  writes `ducklake_delete_file`. The role can only read those four, so it
  cannot change the lake's shape. When the ingest's contract grows a column,
  the owner migrates the table first; until then the holder's ingest is
  refused. The role owns nothing, has no `CREATE` on the schema, and cannot
  read `staged_uploads`, `staged_uploads_read` or `gmail_attachment_links`.
  Its DSN is `LAKE_CATALOG_GMAIL_INGEST_DSN`.
- **The role's rows stay on the Gmail tables** (system_3 #14215). The grants
  are per catalog table, so on their own they let the role add a data file to
  *any* lake table. #14186 showed this on a throwaway stack. The holder's key
  wrote a parquet file to staging, and its role alone then added a data file
  row for a curated table, by that file's absolute path. The owner and the
  explorer's read-only key both read the grafted row. Row-level security
  closes this. It is on for `ducklake_data_file`, `ducklake_file_column_stats`,
  `ducklake_table_stats` and `ducklake_table_column_stats`, the four that
  carry a `table_id`, and it has four kinds of policy:
  - `read_all` lets every role read every row, as before;
  - `gmail_ingest_insert` lets `gmail_ingest` insert only for the tables
    `public.gmail_ingest_tables()` returns;
  - `gmail_ingest_update` does the same for updates of the two stats tables;
  - the restrictive `gmail_ingest_relative` on `ducklake_data_file` admits
    only a path relative to its table's own.

  The function is `SECURITY DEFINER`, with its `search_path` pinned, and only
  `gmail_ingest` may run it. It returns the live tables named in
  `lake-skeleton.sh`'s `GMAIL_INGEST_LAKE_TABLES`, in schema `main`, which
  today are `asset_inventory` and `ingest_runs`. A table the holder starts to
  write goes on that list. A name with no live table returns nothing, so the
  role can write nothing for it. RLS is not `FORCE`d, so the tables' owner,
  `ducklake`, is not subject to it.
- **The role's snapshot must be exactly the next one.** `ducklake_snapshot`
  carries no `table_id`, but each row carries the counters that the owner's
  next commit builds on: `schema_version`, `next_catalog_id` and
  `next_file_id`.
  - **Without a limit,** the role could add a snapshot that stops every lake
    write. `tests/lake_gmail_ingest_grants_unit.sh` measures three such
    snapshots with the policy off: low counters, a `snapshot_id` of 2^63-1,
    and a `next_file_id` of 2^63-1. Each forged snapshot commits, and the
    owner's next write then fails ("Failed to commit DuckLake transaction").
    Writes stay stopped until someone deletes the forged row by hand.
  - **So row-level security is on here too.** An append makes no catalog
    entries, so the restrictive `gmail_ingest_forward` admits a snapshot from
    the role only on these terms:
    - its `snapshot_id` is the latest's plus one;
    - its `schema_version` and `next_catalog_id` are the latest's;
    - its `next_file_id` is no lower than the latest's, and at most
      `GMAIL_INGEST_FILE_ID_STEP` (10000) above it.

    The real ingest passes under it. A create of a table moves
    `schema_version`, so the policy refuses that too, as well as the table
    grants. The next snapshot leaves the owner's next write working.
- **What stays open.** The role can still add `ducklake_snapshot_changes`
  rows, and the next snapshot with no data in it, which moves `next_file_id`
  by at most 10000. Neither attaches data to a table outside the list.
  Two snapshots racing for the same id are settled by its primary key.

  One case was tried once and not tested further. #14186 accepted a
  `ducklake_file_column_stats` row with a Gmail `table_id` that named a
  curated file's `data_file_id`. The curated read was unchanged: DuckLake did
  not use the row.

  The key's delete on raw and staging is per bucket and cannot be narrowed
  below that. It is named as a residual in the holder's install notes
  (system_3 #14171).
- **The link keeps `gmail_linker`,** above, which is narrower than anything
  new would be.

`up` runs the role's bootstrap after `ensure-schemas`, whose `ATTACH` as the
owner creates the DuckLake tables the grants name.

`verify` proves both by attempt, as the key and the role themselves
(`scripts/lake_gmail_ingest_grants.py`). The key writes raw and is refused a
read there, reads and writes staging, and is refused every list, read and
write on the other three buckets. Each object it writes is a probe, deleted at
once. The role's write probes each match no row and are rolled back, so they
prove a grant without touching the catalog. `tests/lake_gmail_ingest_grants_unit.sh`
runs the same probes against a throwaway Garage and Postgres, with `up`'s own
bootstrap functions. It also runs the real ingest as the key and role, checks
that they cannot create a table, and widens or narrows one grant at a time, so
each probe is shown to go red.

The row-level security has probes of its own, each an attempt rolled back:
- a data file, file stats or table stats for a table outside the list;
- a data file by an absolute path;
- a snapshot other than exactly the next one, one limit at a time, from
  below and from above;
- a temp table that shadows `ducklake_table`, which must not widen the list;
- an `UPDATE` of another table's stats, whose row count must be 0;
- a replacement of the function.

Each must be refused by the policy itself, not by a missing privilege. Each
refusal has an accepted twin for a Gmail table, so the refusals cannot pass
because the role can do nothing at all. The twins are:
- a relative data file;
- stats rows;
- the next snapshot, at both ends of its `next_file_id` bound;
- an `UPDATE` that touches every Gmail stats row;
- reads of all four tables.

A probe that counts rows first reads that a row exists. If none does, verify
prints a named "not yet" FAIL, for example on a lake with no ingest yet. The
probes find "a table outside the list" by name, never through the function,
so they would see the function widened. The unit test also attempts the
#14186 graft end to end and sees it refused. It loosens each policy in turn
and sees its probe go red. With RLS off, the same graft lands and the owner
reads the holder's row, which shows the test can see what the policies stop.


### The Gmail key holder (system_3 #14171)

The holder (`scripts/gmail/gmail_key_holder.py`, #14170) is a long-running
service, `gmail-holder`. It holds the lake KEK in memory between restarts, and
once a day it runs the Gmail pull, the ingest and the link as plain processes,
with the key on fd 3 to the two that need it. It uses the key and the role
above. After a restart it awaits the key, and `lake-key-load` hands it over:
the holder is in `KEY_HOLDERS`, beside `explorer-api`. Its schedule comes from
`scripts/gmail/gmail_key_holder.json`: 03:00 UTC, `attachments: true`. With
`attachments: true`, the pull stores attachments and the link step runs
(#11557); with `false`, the pull keeps attachment metadata only. A full
export keeps metadata only either way: the holder never passes
`--attachments-on-full`, so a backfill of old mail stays the operator's run
(`GMAIL_INGEST.md`, "Backfill (A5)"). The image bakes in no source: the
service mounts `./scripts` read-only and reads this file when it starts, so
any restart picks up the checkout's value.

**It starts only on its own verb.** It is in the `gmail-holder` profile, so a
plain `up` never starts it. `lake-skeleton.sh gmail-holder-up` builds its image
and starts it as the invoking user, then waits until it reports
`awaiting_key` (or `loaded`). The verb refuses, starting nothing, when any of
these is missing:
- what the holder mounts: `$GMAIL_SECRETS_DIR/gmail` (default
  `~/secrets/gmail`), `$GMAIL_SECRETS_DIR/gmail-oauth-client.json`, and
  `$GMAIL_STAGING_DIR` (default `/data/gmail`). dockerd would otherwise create
  a missing bind source as an empty root-owned directory;
- a value it needs in the env file, or one still `pending`: its key pair and
  its two DSNs;
- `LAKE_KEK_FINGERPRINT` in the shell, 16 hex characters, as for
  `explorer-decrypt-up` and `lake-key-load`.

**The fingerprint is never kept in the env file** (system_3 #15332). Every
service that reads `${LAKE_KEK_FINGERPRINT:-}` would get a value from there,
the client included, and `seed`'s throwaway key would then be checked against
the real fingerprint. The holder does not need it stored: compose puts the
shell's value into the holder's container config, `restart: unless-stopped`
keeps that config across reboots, and only `gmail-holder-up` recreates the
holder.

**The image** is `Dockerfile-GmailHolder`: `python:3.12-slim` by digest, plus
the Gmail and lake-duckdb lock files, hash-checked. It is built on the cell and
never pushed.

**The hardening,** security's condition 4 (c83518 on system_3 #12990), item
for item in the compose service:
- `ulimits: core: 0`, so no core files;
- `cap_drop: [ALL]` and only `IPC_LOCK` back, for the key buffer's `mlock`;
- `no-new-privileges`;
- a read-only root, with two tmpfs mounts: the key socket's directory
  (`/run/gmail-holder`, 0700, `noexec`, the holder's own mount point, which
  it checks) and `/tmp`;
- `mem_limit: 2g`;
- the invoking user's uid and gid, never root;
- no docker socket, no published port, and no key file or key variable. The
  holder refuses to start if any `LAKE_KEK*` other than the fingerprint and
  the version is set, or `/run/secrets/lake_kek` exists.

The code is mounted read-only. The OAuth token's directory and the staging
directory are read-write, as for `gmail.sh`.

**Its network is a bridge of its own, `gmail_holder`.** garage and catalog
join it, so the holder reaches them by name. It is never on `lake`, because
`explorer-api` is on `lake` and `explorer_api` and has no auth of its own:
nginx's admin login is in front of it, and with decrypt on it serves decrypted
objects. The bridge is not `internal`, because the pull reaches Google.

`verify` proves the holder has no route to explorer-api, by attempt (security
c97148 on #14171):
1. The rendered `gmail-holder` service is on `gmail_holder` only, with no
   `network_mode` and no published port.
2. Every running `explorer-api` container is found by its compose label, and
   none publishes a port. If no container, or no IP, is found, the check
   FAILs: a check with nothing to try is not a pass.
3. A throwaway probe container runs the holder's image on `gmail_holder`,
   with no capabilities, no mounts and no key. It must first reach
   `garage:3900` and `catalog:5432`, the positive control, and then must fail
   to reach `:8000` on every explorer-api IP. If either control fails, the
   check FAILs and gives no explorer verdict.

The probe is never an exec into the holder, which may hold the key.
`tests/gmail_holder_service_unit.sh` checks the service's hardening and
network from `docker compose config --no-interpolate`, with one negative
control per rule. It also checks the network check's verdicts under a fake
`docker`, and runs the probe's own script against local listeners.

**Installing it (after the merge):**
1. **The merge restarts garage and catalog.** Adding `gmail_holder` to their
   networks changes their config. Within about 10 minutes of the merge, the
   cron's `auto-pull.sh` fast-forwards the checkout. The next `promote
   --normal-only` run's `compose run` then recreates both, because
   `promoter-normal` depends on garage. On a disposable project, `compose run`
   recreated a running dependency whose networks had changed, and nothing
   asked first. That run holds the promotion lock, so no promotion is cut
   half-way. explorer-api cannot read the lake until garage and the catalog
   are back.
2. `LAKE_KEK_FINGERPRINT=<fingerprint> lake-skeleton.sh gmail-holder-up`. It
   ends with `gmail-holder: awaiting_key`.
3. `LAKE_KEK_FINGERPRINT=<fingerprint> lake-skeleton.sh lake-key-load`, and
   type the key once. Each holder that awaits it gets it, explorer-api
   included when it runs with decrypt on.
4. `lake-skeleton.sh verify`. Its last section, the holder's network, must be
   all PASS.

From then on, each restart of the holder (a reboot, or a daemon restart)
leaves it awaiting the key. At the hour with no key, it writes one line and
runs nothing. A key loaded after the hour, on a day with no completed run,
runs once at load. Re-sending the same key answers `loaded` and starts no
run.

**The residual the operator accepts at install** (system_3 #14186, c90666 and
c90672):
- the holder's Garage key can delete and overwrite any object in `lake-raw`
  and `lake-staging`, other sources' objects included. #14186 showed this by
  attempt on a throwaway stack. Garage grants per bucket, so the key cannot be
  narrowed below a bucket;
- nothing restores those objects until #12473's nightly backup runs;
- the fix, if the operator declines, is a holder schema with its own bucket. A
  raw bucket of the holder's own would not be enough on its own, because every
  `main` table's data files live under `lake-staging`.

The role's open routes are under "What stays open" above. The row-level
security that keeps the role to the Gmail tables (#14215, PR 183) is merged.

### The keyed promoter's grants (system_3 #14736)

The keyed promoter (system_3 #12389) is a long-running service, built by
#14737 and #14738, that holds the lake KEK after the operator types it once
following a restart (`lake-key-load`). Every 5 minutes it promotes the `high`
uploads waiting in landing: medical, finance and photos. The no-key run (E1,
`promote --normal-only`) keeps the `normal` ones. Security agreed its own key
and catalog role in c76709 on system_3 #12234; the shape below is narrower
than that, from reading the keyed path itself (c95642 on #12389). `up` makes
both, only when missing, and re-asserts every grant on each run:

- **The key,** `lake-skeleton-promoter`:
  - **read and write** on landing: it reads each `high` upload and its
    manifest, and deletes both once promoted;
  - **write** on raw, and no read or list there: `promote_high` PUTs the
    encrypted object and reads none back (the read-back after a copy is
    `promote_normal`'s, which this service never runs);
  - **read and write** on the staging layer, DuckLake's `DATA_PATH`: each
    catalog row it commits is also a parquet file there;
  - nothing on intermediate or curated.

  Its pair is `LAKE_S3_PROMOTER_ACCESS_KEY` / `_SECRET_KEY`. Write is also
  delete in Garage, on each of the three buckets; security accepted that
  residual for promotion (c76709, item 5).
- **The role,** `lake_promoter`: the Gmail holder's append-only role, above,
  with its own function and policies. Promotion's catalog writes are
  `add_run` and `add_asset`, DuckLake appends to `ingest_runs` and
  `asset_inventory` through the same `DuckDBCatalogStore` as the Gmail
  ingest. So it has the same grants, and the same row-level security keeps
  its rows on those two tables (`public.lake_promoter_tables()`, the policies
  `lake_promoter_insert`, `_update`, `_forward` and `_relative`). That removes
  the residual c76709 accepted, that the role "can rewrite any DuckLake
  table's metadata". Every policy is `TO` its own role, so neither role's
  policies admit the other's rows. Its DSN is `LAKE_CATALOG_PROMOTER_DSN`.
- **Its state row,** `lake_promoter_state`: one row (`id` is `true`), made
  by the owner in the role's bootstrap. It holds whether a key is loaded, the
  key fingerprint's first 4 hex characters, the last run's time and outcome,
  the number of `high` uploads waiting, and when it was written. The
  promoter's role may read, insert and update it, never delete it. The
  explorer's `explorer_ro` reads it for the Upload page (#14739), and the
  /health row reads the service's healthcheck (#14740). The waiting count is
  the promoter's own resolution of each upload's sensitivity, the stricter of
  the manifest and the bucket map. It is not a count of
  `staged_uploads.sensitivity`, which is the manifest's declared value only.
  `last_outcome` admits one word (`ok`, `no_key`, `partial`, an exception's
  class name) and never a sentence: `explorer_ro` reads it, so error text,
  which can quote a manifest value or a row, must not fit there (security
  c95665 on #14736). The bound is in the `CREATE` itself, and `verify` tries
  both a sentence (refused) and a class name (accepted).
  The role reads no other table outside DuckLake: not `staged_uploads`,
  `staged_uploads_read` or `gmail_attachment_links`.

The two roles share one bootstrap, `bootstrap_append_role`, and one SQL
function, `append_role_rls_sql <role> <prefix>`. The Gmail role is called
with the prefix `gmail_ingest`, and its SQL renders byte for byte as it did
before the bootstrap was shared: `tests/lake_promoter_grants_unit.sh` pins
its digest. `up` runs the promoter's bootstrap right after the Gmail role's.

`verify` proves both by attempt, as the key and the role themselves, with the
Gmail holder's probes under the spec `PROMOTER`
(`scripts/lake_gmail_ingest_grants.py`). Until `up` has run once, it reports
"Keyed promoter is provisioned" as failing. `tests/lake_promoter_grants_unit.sh`
runs the same probes against a throwaway Garage and Postgres, with `up`'s
own functions. As the key and role only, it runs the real promote runner on
an invented `medical` upload with a synthetic KEK, and shows the #14186 graft
refused. It then widens one grant or policy at a time to turn each probe red,
and finally turns row-level security off to show the graft land.

### The explorer drive's records (system_3 #14178)

The explorer's Browse becomes a drive over the lake's buckets (§3.199 of
system_3's design conventions; build #14089). A bucket the operator makes is
a named place in the catalog, not a storage bucket, so the drive's state is
metadata only. `up` keeps it in schema `drive` of the catalog's Postgres,
created as `ducklake` from `scripts/lake/drive.sql`:

- `drive.buckets`: Landing and Raw, seeded once, and the operator's buckets.
  The three modelled layers have no rows.
- `drive.items`: folders and files in one table, so one place has one
  namespace. A filed file is named by its `sha256`, a waiting upload by its
  `upload_id`, with the place it will be filed in as its destination. There
  is no category or sensitivity column.
- `drive.events`: the durable record of who did what, append-only. Its
  columns are typed (ids, the place's kind, an opaque subject, an outcome, a
  reason code and counts), so no row can carry a name.

Security's conditions (c89672 on #14088, report 1380), and how they are met:

- **A role of its own, `explorer_drive`** (C1.2). It gets SELECT, INSERT and
  UPDATE on `drive.buckets` and `drive.items`, INSERT only on
  `drive.events`, no DELETE anywhere, and nothing in `public`, where
  DuckLake's own metadata is. Every `up` revokes before it grants. Its DSN
  is a second setting, `LAKE_DRIVE_DSN` in the deploy `.env`, which
  `explorer-env check|sync` carries. The DuckLake attach keeps `explorer_ro`
  and `READ_ONLY` (C1.3). `rotate-explorer-drive` gives it a new password,
  as `rotate-explorer-ro` does for `explorer_ro`, and the same three steps
  follow it.
- **Decision 2's limits hold in the database** (C3.2), as checks and
  triggers that `ducklake` owns and the role cannot switch off:
  - nothing in Raw is put in Trash, and nothing crosses Raw's boundary in
    either direction;
  - a waiting upload leaves Landing only by promotion, which runs as the
    owner. Only promotion places a file in Raw or in an operator bucket:
    the role inserts no file row outside Landing, so a file cannot cross
    Raw's boundary by an INSERT into Raw and a Trash mark where it was;
  - a bucket's kind never changes, and the role makes operator buckets
    only. The item foreign keys do not cascade, so even the owner cannot
    turn Raw into a bucket whose files could be put in Trash;
  - a parent is a folder in the same bucket, never the item itself or below
    it;
  - nothing in Trash, or under a folder in Trash, is written except by
    Restore, and Restore keeps Move's rules;
  - a Trash mark is dated by the database, so no writer shortens the 30 days;
  - a bucket is put in Trash only when nothing in it is out of Trash, and a
    layer bucket never is, nor renamed;
  - a destination is an open place in Raw or an operator bucket;
  - every update moves `version` on by one;
  - names follow C3.4: no empty name, `.`, `..`, `/` or `\`, no control or
    bidi character, no space at either end (U+00A0, U+1680, U+2007 and
    U+202F included, which `[[:space:]]` misses), at most 255 bytes. They are
    unique per place, outside Landing, on `drive.name_key(name)`: the
    Unicode full case fold under NFC, the key the explorer compares with.
    Postgres 16 has no `casefold()` and `lower()` is not a fold ("Straße"
    and "STRASSE", "traſh" and "trash"), so `drive.fold` carries the fold
    table as data, generated by `scripts/lake/drive_fold.py`. An operator
    bucket may not take a layer's name or "trash". The explorer checks the
    same rules first.

  A refusal names its limit in the error's DETAIL as `drive_limit:<name>`,
  or by the name of the constraint or index.

  No function is `SECURITY DEFINER`, so each runs as its caller, and each
  pins `search_path = pg_catalog, pg_temp` and names `pg_catalog`'s
  relations in full. With `pg_temp` left out of the path, Postgres searches
  it first for relations: a temp table named `pg_class`, made by
  `explorer_drive`, would answer the owner check and open every owner-only
  path (security c90441 on #14178, shown by attempt).

`verify`, section 11, proves the role's bounds as the role itself (C1.5): 35
probes. It can read and write the records and append an event. It cannot
delete a drive row, read the event record, read or write `ducklake_schema`,
`ducklake_data_file` or `ducklake_snapshot`, create a table, switch off or
drop a limit, drop a guard's trigger, replace a guard's function, or pass
as the owner behind a temp table named `pg_class`. It owns
nothing and has no role attribute. `explorer_ro` cannot write a drive record.
Every write is rolled back.

`tests/lake_drive_unit.sh` runs the same probes against a throwaway Postgres
with `up`'s own bootstrap. It also attempts every limit above in direct SQL
as `explorer_drive`, and, for each refusal, switches that one guard off in
the same rolled-back transaction to show the write then goes through. Each
grant probe has its own control: the privilege granted, the probe turns red.
It checks that a second `up` leaves the schema, grants, seeded rows, role
and password byte-identical, and compares `drive.fold` with Python's
`str.casefold()` on every code point that Python has assigned. The fold is
generated from the newest Unicode to hand (16.0, Python 3.14). Unicode's
stability policy fixes an assigned character's fold, so an older Python,
such as the explorer's 3.12, agrees on every character it knows. It fails, never skips,
without Docker.

### Rotating the explorer's credentials (system_3 #11381)

When a leak exposes the explorer's catalog password or its read-only key, the
new values must travel the way the old ones should have: never in an argv,
never on screen, never in a terminal's scrollback (security c69918 on system_3
#11368). `env_set` writes with bash builtins only, so neither
`rotate-explorer-ro` nor `explorer-env sync` puts a value in any process's
command line.

The catalog password, in one sitting, because explorer-api cannot open a new
catalog connection between the first step and the last:

All three steps are the **operator's**. `explorer-env sync` in particular is
operator only: it reads every line of the served `.env` into bash, and no
agent's process may read that file (security ruling C, system_3 c61658 on #9979).

```bash
scripts/lake-skeleton.sh rotate-explorer-ro   # new password: catalog + skeleton env
scripts/lake-skeleton.sh explorer-env sync    # operator only: copy it into this checkout's .env
LAKE_KEK_FINGERPRINT=<ceremony fingerprint> scripts/lake-skeleton.sh explorer-decrypt-up
                                              # recreate explorer-api, decrypt on; asks for the KEK
```

Without decrypt-on-read, the last step is
`docker compose --profile explorer up -d --force-recreate explorer-api`.
A plain recreate of a decrypting explorer-api turns decrypt off.

The read-only key has no verb. Garage keys are looked up by name, so first
rename the old key (`garage key rename <id> lake-skeleton-explorer-ro-retired-<date>`).
Then `garage key create lake-skeleton-explorer-ro > <0600 file> 2>&1`, because
create prints the secret. Grant the new key what the old one had (`R` on each
of the four layer buckets, deny `W`, nothing on landing), and write the pair into the skeleton env from that file in-process.
Then run the same `explorer-env sync` and recreate. Delete the old key only after
explorer-api is healthy on the new one, and run `verify`, which proves the new
key can read and cannot write.

### The explorer's decryption key (#10777)

`explorer-api` serves a `sensitivity=high` object's contents only while it
holds the lake KEK. Without it, it shows the object's metadata and refuses
`/content`. That is how every recreate brings it up. To turn decrypt-on-read
on, at a terminal on the host:

```bash
LAKE_KEK_FINGERPRINT=<ceremony fingerprint, sha256(KEK)[:16]> \
  scripts/lake-skeleton.sh explorer-decrypt-up
```

The verb asks for the key and reads it without echoing it. Type it as it is
written down, in 16 groups of 4; the spaces are dropped. The key is never in a
file, an environment variable or a command line, at any step (system_3
#12965, security c76709 on #12234):

1. It refuses before it asks if `LAKE_KEK_HEX`, `LAKE_KEK_FILE` or
   `LAKE_KEK_FILE_HOST` is set, if the fingerprint is missing, or if its stdin
   is not a terminal. It takes the key from no pipe and no file.
2. It checks the typed key: exactly 64 hex characters, and its sha256 must
   start with the fingerprint. A typo is refused here, before `explorer-api`
   is touched.
3. It recreates `explorer-api` from this checkout with decrypt on and **no
   key** (`EXPLORER_DECRYPT=1` on that one compose call), and waits for it to
   be healthy. Healthy here means up and awaiting its key: it serves
   everything but encrypted objects, which get a 503.
4. It pipes the key into `accept_key` inside the container
   (`docker compose exec -T`). `accept_key` hands it to the service over a
   socket on a container-private tmpfs (`/run/explorer-kek`). The service
   checks it again: 64 hex, the fingerprint, and, if a key is already loaded,
   that it is the same key.
5. It says `delivered` only when the service's `/health` reads `loaded` with
   the fingerprint's first 4 characters.

The verb turns tracing off while it holds the key, and unsets it on every way
out. If `accept_key` refuses, the container stays up and awaiting a key, and
nothing is recreated: run the verb again.

The container sees `LAKE_ENVELOPE_DECRYPT=1` and the fingerprint, and nothing
else of the key. No secret is mounted on `explorer-api` at all, and with
decrypt on it refuses to start if `LAKE_KEK_HEX` or `LAKE_KEK_FILE` is set or
`/run/secrets/lake_kek` exists. The key is never in the container's
environment: dockerd writes a container's environment to the unencrypted root
disk, and `docker inspect` shows it to the docker group (security c64754 on
system_3 #8814).

**Decrypt does not survive a recreate.** After the verb, the key is only in the
running process's memory, never on the cell's disks, which is the custody rule
of `docs/data-lake-design/KEK_CEREMONY.md` §3. Any `up` without the verb,
including an auto-pull of a new `explorer-api` image, recreates the service
with decrypt off: it keeps serving metadata and refusing contents. Turning
decrypt back on is always the operator running the verb again with the key.

**A restart keeps decrypt on, without the key.** The decrypt-on container has
restart policy `unless-stopped`, like every other: the verb passes no
`EXPLORER_API_RESTART`, and clears one inherited from your shell (system_3
#12965, security c83183 on #13250). After a crash, a daemon restart or a
reboot, explorer-api comes straight back decrypt-on and `awaiting_key`. It
holds no key and has no key source, serves everything but encrypted objects,
and answers those with a 503 until it gets the key again. The recovery is
`lake-key-load` (below), which hands it the key without a recreate. Running
this verb again works too, but it recreates the service. A health row goes red
when it has waited for its key for over an hour (system_3 #13259).

**After a restart: `lake-key-load`** (system_3 #14103). Each service that
holds the KEK in memory comes back from a crash, a daemon restart or a reboot
`awaiting_key`. The operator types the key once, and every one of them gets
it (security c83518, condition 2 on #12990: one entry, not one per holder):

```bash
LAKE_KEK_FINGERPRINT=<ceremony fingerprint> scripts/lake-skeleton.sh lake-key-load
```

It refuses and checks exactly as `explorer-decrypt-up` does: no key in the
environment, a terminal, the fingerprint required, the typed key checked
against it before anything is touched. It shares that code. It then goes
through `KEY_HOLDERS` in `scripts/lake-skeleton.sh`, which today is
`explorer-api` alone. The Gmail pull's holder (#14104) and the promoter
(#12389) each add a name there. For each holder, by its state:

| State | What the verb does |
|---|---|
| `awaiting_key` | pipes the key into the holder's stdin, and prints `delivered` only when the holder then reads `loaded` with the fingerprint's first 4 characters. For explorer-api, the delivery holds `explorer-api-decrypt.lock`. |
| `loaded`, this key | prints `already loaded`, and sends nothing |
| `loaded`, another key | names it, sends nothing and replaces nothing; exit 1 |
| `off` (decrypt off), or no answer | names it and skips it |

It recreates nothing and retries nothing. It exits 1 if a holder that was
awaiting the key does not end up with it (a held lock, a refusal, or no
confirmation), or if a holder holds another key. Run it again after fixing
whatever it named.

compose derives the label `aspirant.explorer.decrypt=on` from
`EXPLORER_DECRYPT`, the same variable that turns decrypt on. Every other
recreate gets an empty label. The verb holds
`$XDG_RUNTIME_DIR/explorer-api-decrypt.lock` for its whole run, and refuses
if something else holds it.

**Coming back with decrypt off on its own** (system_3 #12207). *Inert since
#12965:* nothing creates a container with policy `no` any more, so the
condition below no longer arises. The script stays installed until no older
explorer image can run, and is then retired.
`scripts/explorer-decrypt-off-recover.sh` runs every minute from the
operator's own crontab, on the host. It takes the verb's lock, and does
nothing while the verb holds it. It reads four fields of `explorer-api` with
`docker inspect --format`: status, exit code, restart policy and the label,
never its environment. It acts only when the container has exited, its policy
is `no` and its label is `on`. Then:
1. It appends one line, `<UTC time> exit=<the container's exit code>`, to
   `~/.local/state/aspirant/explorer-decrypt-off.log`, which the weekly
   cell-health review reads. If the line cannot be written, it stops there,
   so decrypt never goes off unrecorded.
2. It runs the plain recreate, with none of the key's variables, no
   `EXPLORER_DECRYPT` and no `EXPLORER_API_RESTART`, so the service comes
   back with decrypt off and `unless-stopped`.

It never reads, stages or names a key, never calls `docker logs`, and runs no
container of its own. Decrypt comes back only when the operator runs
`explorer-decrypt-up` again. After a reboot the first tick finds the exited
container. A tick that comes before dockerd or `/run/user/<uid>` is up exits
non-zero, and the next one retries.

A decrypt-on container stopped by hand (`docker stop`) stays stopped:
`unless-stopped` does not restart it, and its policy is not `no`, so this
script leaves it alone. `docker start` brings it back `awaiting_key`; a
recreate brings it back with decrypt off.

Install, as the `aspirant` user (an operator step, once):

```bash
mkdir -p ~/.local/state/aspirant
( crontab -l 2>/dev/null | grep -vF '/home/aspirant/aspirant-deploy/scripts/explorer-decrypt-off-recover.sh'; echo '* * * * * /home/aspirant/aspirant-deploy/scripts/explorer-decrypt-off-recover.sh >> /home/aspirant/.local/state/aspirant/explorer-decrypt-off-recover.cron.log 2>&1' ) | crontab -
```

Check: `crontab -l | grep -c explorer-decrypt-off-recover` prints `1`. The
install drops any copy already there before adding the line, so running it
again leaves one line, not two (system_3 #13272). An
idle tick prints nothing, so the cron log stays empty until a recovery or an
error.

Two side effects while decrypt is on, measured on the #10777 rig:
- The mounted file stays readable inside the container until it stops, because
  the mount holds the deleted tmpfs inode. Anyone who can `docker exec` into
  `explorer-api` can read the key. The docker group could already read the
  process's memory, so this adds no new reader.
- `docker cp` to or from `explorer-api` fails, because it re-mounts the
  container's binds and the host file is gone. Use `docker exec -i ... < file`
  instead.

### What `verify` proves

1. The Garage bucket round-trips an object byte-identically.
2. The DuckLake catalog is queryable via DuckDB through the Postgres catalog.
3. **Parquet actually landed in Garage** — asserted by listing the bucket, not
   inferred from a successful `SELECT`, which would not distinguish a real S3
   write from a local spill.
4. Catalog metadata really lives in Postgres (`ducklake_*` tables), which is
   what makes the lake multiplayer (§7) and what the explorer will attach to.
5. Snapshots are recorded — time-travel is the skeleton's stand-in for object
   versioning (§7).
6. Every fixture row is still self-labelling as synthetic (§11.0).
7. The Gmail key holder has no route to explorer-api, shown by attempt with a
   positive control; see "The Gmail key holder" above (#14171).

### What `verify-at-rest` proves (#4273)

`verify` above proves the skeleton is a working lake. `verify-at-rest` proves a
different, narrower thing: that what actually landed on disk is *encrypted*,
not merely that the pipeline that writes it claims to encrypt. It runs two
independently-executed checks and combines them into one verdict, because one
script cannot make both claims — see #4273-B1's task body for why the split is
by execution context, not tidiness:

**Layer 1 — is the volume itself encrypted?** Run on the **host**, as the
invoking user, via `findmnt`/`lsblk` against the device backing **each of the
three data directories** the compose file bind-mounts — the blocks'
`$LAKE_SKELETON_DATA_DIR`, and `garage/meta` and `catalog` under
`$LAKE_SKELETON_ROOT` — because they are
three mounts that can sit on three volumes, and a verdict resolved from the
root alone would call all three encrypted the day only the root is (#4525,
from #4301 F7). Each is resolved from its path, not from a hardcoded name
list, because the three-name list in `scripts/luks-layer1/postcheck.sh`
answers a different question (are the *real* lake's three ceremony volumes
mapped) that has no entry for this skeleton's root at all. The device's whole
dependency chain is walked (`lsblk -s`), so an LVM volume on a LUKS physical
volume — the real lake's ceremony shape — reads as engaged; the PASS/SKIP line
prints the chain it saw. Layer 1 is PASS only when all three directories are
on dm-crypt; one plain directory is a SKIP for the layer, and a directory that
does not exist or cannot be resolved is a FAIL.

**Layer 2 — is what's stored actually ciphertext, and does it agree with the
catalog?** Run **inside the client container** (`scripts/lake_verify_at_rest.py`,
#4299), against the catalog and Garage directly — never through the explorer's
decrypting read path, which would report a plaintext write as encrypted. The
checks, numbered as the report prints them: **0** the catalog is not empty —
zero rows is a FAIL, never a vacuous green (#4524); **1** every `high` row
declares an envelope, and a `sensitivity` outside the catalog vocabulary fails
here and is checked as `high` from then on, fail closed (#4524); **2** the
stored object is `AOBJ` ciphertext; **3/3b** no plaintext hides under a `high`
row, no `normal` row carries a wrapped DEK, and the content address is compared
twice — whole object and past the header — which catches a forged five-byte
header over *this row's* plaintext, but not a forged header over other bytes
(#4301 F3: that is what check 6 is for); **4** the row's `kek_version` agrees
with the envelope header; **5** the DEK actually unwraps under the KEK in
custody; **6** with that DEK the stored object decrypts to the row's content
address — the one exact check, which no forgery shape survives (#4524); **7**
every object in the raw bucket has a catalog row, listed from the bucket
itself, so a blob nobody catalogued cannot hide from the catalog-driven checks
(#4524). When `LAKE_KEK_FINGERPRINT` is set the supplied KEK is checked against
it first: a mismatch is reported as an input error and the run is NOT GREEN,
rather than every `high` row reading as data loss under a mistyped key.

**A SKIP is never a PASS, on either layer.** Layer 1 SKIPs (rather than
failing outright) when a data directory resolves but has no dm-crypt in its
chain, as for a root on a plain volume. Layer 2 SKIPs checks 5 and 6 when no KEK is in custody
for this run, and check 6 alone when a KEK is held but the image cannot
decrypt (#4290). Either SKIP keeps the combined verdict at NOT GREEN: the point of the
check is exactly to distinguish "provably encrypted" from "nobody looked", and
folding a SKIP into green would erase that distinction on the one surface that
exists to preserve it.

**Expected layer 1 after the move (#12472): `3 of 3 data directories on
dm-crypt`**: ROOT's two on `/lake` (`lake_crypt` beneath LVM) and the blocks
on `/data` (`data_crypt` over RAID1).

**Expected layer 2 on the fixtures: NOT GREEN**, and that is the harness
working, not a bug to chase — every `sensitivity=high` fixture is sealed under a throwaway KEK that no longer
exists anywhere: with no KEK supplied layer 2's checks 5 and 6 **SKIP** (not
fail — nothing was proven either way), and with any KEK supplied on an image
that can decrypt, check 5 **FAILs** those three rows as data loss. See #4301's
findings comment on #4273 for the live runs this predicts.

The verb builds the client image as its own step before layer 2 (#4475, was a
pinned-digest pull per #4525/#4301 F6): a build failure is reported as "the
image could not be built — the harness did not run", which is NOT GREEN but is
not a finding about the lake, rather than surfacing as a failed layer 2 with the
build noise mixed into the harness's report.

---

## The fixture set

`scripts/lake-skeleton.sh seed` regenerates everything in one command. It is
idempotent — blobs are content-addressed so they land at the same key every
time, and the tables are replaced rather than appended to.

Layout follows the layers above rather than approximating them: **binary
blobs live once in raw**, at `synthetic-fixtures/2999/01/<dd>/<sha256>`, and
only their *derived artifacts* appear in staging. A PDF is not copied three
times to "promote" it.

**Raw** — 8 blobs: 2 PDFs, 2 images plus their 2
thumbnails, 1 WAV, 1 JSON message export. They are real files, not stand-ins:
the PNGs decode, the PDFs open to a page of visible text. Both are synthesized
in pure Python (`zlib` + `struct` for PNG, hand-written object syntax for PDF)
so the client image needs no image-processing stack for three fixture pictures.

**Staging** (the `main` schema) — `asset_inventory` (one row per blob: hash, key, source path, mime,
size, kind, **sensitivity**, ingest timestamp, run id, plus the phase-1
provenance columns — dataset id, sensitivity source, retention class,
jurisdiction, KEK version), `extracted_text`,
`image_metadata` (dimensions, camera, thumbnail ref), `audio_transcripts`,
`messages` (unified across telegram/sms/email per §2, with an attachment blob
ref), `finance_transactions` (a typed table export standing in for a Postgres
source), and `ingest_runs` (the connector ledger §8.6's page reads).

The schema of `asset_inventory` and `ingest_runs`, and the rule that decides a
blob's sensitivity at intake, are **not** declared here — they live in
`scripts/lake/catalog.py` and are shared with the real ingest runner (#4271) and
the explorer's real-record views (#4272). The seed imports them like every other
writer, so seeding exercises the real contract rather than a copy of it. See
[data-lake-design/REAL_DATA_CATALOG.md](data-lake-design/REAL_DATA_CATALOG.md).

**Curated** (the `curated` schema, in the curated bucket) —
`curated.finance_monthly`, `curated.timeline`, `curated.source_freshness`
(green/amber/red, which is what the Overview page renders). These were the
`gold_` tables before #12991.

§2 is explicit that `sensitivity=high` is **a column, not a folder convention**,
so the one high-sensitivity fixture (a synthetic medical note) sits at the same
path layout as everything else and differs only in that column. That is
deliberately the harder case for the explorer to get right.

### How "obviously fake" is enforced

Not by discipline — by a check that fails closed. `verify` walks every VARCHAR
column of every fixture table and asserts each distinct value is self-labelling:
it carries `SYNTHETIC`, `FAKE-`, or the impossible year `2999`, or it is a
structural value (a hash, an object key, or a known enum like `image/png`).
Anything else is reported as a leak and fails the run.

This matters more than it looks. The guardrail's real failure mode is not
someone loading a real medical PDF on day one — it is realism creeping in one
column at a time until a screenshot becomes ambiguous. A check that fails on
unrecognised prose catches that; a code review of the fixture file does not.

`verify` also asserts that every blob is stored at its own content address. A
blob whose content does not match its content address would make provenance
(§8.5) a lie, and the check is cheap. A plaintext blob must hash to its key. An
encrypted blob is keyed by its *plaintext* digest but stored as ciphertext, so
it must be keyed by its digest and carry the encrypted-object (`AOBJ`) header;
`verify` reads only that header, and never decrypts.

Once a lake holds real data beside the fixtures, the fixture-shape checks (one
`sensitivity=high` row, dates in 2999) look only at the rows carrying the
fixtures' dataset id, `catalog.SYNTHETIC_DATASET_ID`. The free-text guardrail
cannot be scoped that way, because most of the tables it scans carry no
`dataset_id`. So on such a lake it is skipped, with the reason, and prints no
value (system_3 #12521). The checks live in `scripts/lake/skeleton_content.py`.

Running `verify` on an **unseeded** stack skips the coverage block rather than
failing it — the teardown drill exercises exactly that state.

---

## Finding: DuckLake inlines small writes into the catalog by default

Discovered while building this stack, and it matters well beyond it.

DuckLake's data inlining is **on by default with a row limit of 10**
([docs](https://ducklake.select/docs/stable/duckdb/advanced_features/data_inlining)).
Writes under that limit are stored as rows in the catalog database and never
reach the object store at all. The first run of the acceptance check caught it
exactly this way: three fixture rows queried back perfectly while
`ducklake_data_file` was empty and the bucket held no table files.

This stack therefore attaches with `DATA_INLINING_ROW_LIMIT 0`, and asserts the
result rather than trusting it.

**Why it matters for the real lake**, beyond making a test honest:

- §9's envelope encryption operates on objects the ingest-runner encrypts before
  `PUT`. Inlined rows never become objects, so with stock settings a small write
  of `sensitivity=high` data would land **unencrypted in the catalog Postgres**,
  bypassing layer 2 entirely. Crypto-erasure (destroy the wrapped DEK) would not
  reach it either.
- §6/§7 assume the catalog is small and the Postgres backup protects "the lake's
  brain", not its body. Inlining silently makes the catalog hold data.
- §9's exit story rests on data being parquet any engine can read. Inlined rows
  are DuckLake-internal tables.

None of this is a DuckLake defect — inlining is a sensible small-write
optimization. But the encryption design assumes object-store-or-nothing, so
whichever epic implements the real ingest path should set the inlining limit
explicitly and assert on `ducklake_data_file`, exactly as `verify` does here.

---

## A second copy beside the live lake: `LAKE_SKELETON_NAME` (system_3 #14078)

A verify can run its own skeleton on the same Docker daemon as the live one
(#13793). One variable names the copy, and every name follows it:

| | Unset (the live skeleton) | `LAKE_SKELETON_NAME=lscopy-1` |
|---|---|---|
| Compose project | `aspirant-lake-skeleton` | `aspirant-lscopy-1` |
| Network | `aspirant-lake-skeleton_lake` | `aspirant-lscopy-1_lake` |
| Containers | `lake-skeleton-garage`, `-catalog`, … | `lscopy-1-garage`, `-catalog`, … |
| Catalog DSN host | `lake-skeleton-catalog` | `lscopy-1-catalog` |
| Client image | `aspirant-lake-duckdb:local` | `aspirant-lake-duckdb:copy-lscopy-1` |
| Gmail holder image | `aspirant-gmail-holder:local` | `aspirant-gmail-holder:copy-lscopy-1` |
| Promotion lock | `$XDG_RUNTIME_DIR/lake-promote.lock` | `$XDG_RUNTIME_DIR/lake-promote-lscopy-1.lock` |

Unset or empty, every name is the live one, byte for byte.
`tests/lake_skeleton_unit.sh` checks that, and that no `docker exec` or DSN in
the script names a live container. The client image and the Gmail holder's
image take their own tags, so a copy that builds either (the holder's through
`verify`'s network probe, or a plain `docker compose build`) never retags the
image the live cron or the live holder runs (#15267). A copy is
driven through `scripts/lake-skeleton.sh`, which passes the name to compose
only for a copy.

Before anything else, a copy is refused (non-zero exit, nothing touched) when:
- the name is not lowercase letters, digits and `-`, starting with a letter,
  at most 31 characters;
- `LAKE_SKELETON_ROOT` is unset, or the root or Garage data dir is the live
  one (`/lake/lake-skeleton`, `/data/lake-skeleton/garage-data`), lies inside
  it, or contains it;
- the verb acts on the live deploy rather than on the copy's project:
  `explorer-env sync` (writes the deploy's `.env`), `explorer-decrypt-up` and
  `lake-key-load` (the deploy's explorer-api), `move-layers` (calls the env
  sync), `backup` (the live backup password, repositories and lock),
  `restore-test` (the live backups), `move` (the live lake's old root), and
  `gmail-holder-up` (the deploy's Gmail holder: its mounts are the deploy's,
  not the copy's; #15267).

`restore-rows` refuses by itself under a copy, because its writer probe sees
the deploy's explorer-api. The rotations act through the copy's catalog and
its own env file.

A round, as run on the cell on 2026-12-26: the live garage and catalog kept
their container id and `Created` time across it.

```bash
parent="$(mktemp -d)"
export LAKE_SKELETON_NAME=lscopy-1 LAKE_SKELETON_ROOT="$parent/root"
scripts/lake-skeleton.sh up
LAKE_KEK_HEX="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')" scripts/lake-skeleton.sh seed
scripts/lake-skeleton.sh destroy
```

Give the root a path that does not exist yet. `up` writes the fixtures-only
marker only into a root it creates, and `destroy` refuses a root without that
marker as possibly real data. `seed` takes a key made for the run (security
c87876 item 4), never the real one.

## Teardown, and why it is an acceptance criterion

The skeleton's safety argument is only as good as its disposability, so
disposability is tested rather than asserted:

```bash
scripts/lake-skeleton.sh destroy
ls "$LAKE_SKELETON_ROOT"           # must not exist
docker ps -a --filter name=lake-skeleton-   # must be empty
scripts/lake-skeleton.sh up && scripts/lake-skeleton.sh verify   # green again
```

A skeleton that cannot be recreated from an empty scratch path is one whose
state has quietly leaked somewhere else — which is exactly the failure §11.0
warns about. Run the destroy-and-recreate cycle whenever the stack's definition
changes, not only the first time.

`destroy` uses `sudo rm -rf` on the scratch tree: Postgres and Garage write as
their own container users, so the tree is not owned by the invoking user.

**`destroy` refuses real data (system_3 #12471).** Since 2026-10-30 this tree
holds the operator's real records (#11565), so the cycle above is for a
skeleton of fixtures only. `destroy` checks before it stops anything:

- The path must be the skeleton's own. It is resolved first, so a symlink
  cannot redirect the delete. It must be at least two levels deep and off
  `/data`, and it may hold only what the script creates (`catalog`, `config`,
  `garage`, `promote-spool`, `lake-skeleton.env`, `deploy-env.bak-*`, the
  marker below and `.move-in-progress`). Anything else is refused, with or
  without confirmation.
- The blocks must be inside it, in `garage/data` (system_3 #12472). With
  `LAKE_SKELETON_DATA_DIR` elsewhere, as in the split placement, `destroy`
  refuses: it never deletes a directory outside ROOT, so its `/data` stop
  holds for every path it could delete.
- The data must be disposable. Either `garage/data` and `catalog` are empty,
  or the tree carries `.fixtures-only`. `up` writes that marker only on a root
  that did not exist, and every verb that can bring real data (`ingest`,
  `promote`, `list-staged`, `link-gmail`, `explorer-env`,
  `rotate-explorer-ro`, `explorer-decrypt-up`, `lake-key-load`, and any verb
  added later)
  removes it before it runs.
- Otherwise it needs `LAKE_SKELETON_DESTROY_REAL_DATA=<the resolved path>`,
  the exact path, so that "1" or "yes" cannot stand in for reading what is
  about to go. Make a copy first.

`tests/lake_skeleton_destroy_unit.sh` covers each case with a fake `docker`
and a fake `sudo` that cannot delete outside its own temp directory.

---

## What this is not

- **No longer disposable.** Since 2026-10-30 it holds the operator's real
  records (system_3 #11565). It is backed up every night (see Backup), and
  `destroy` refuses a skeleton that may hold real data (see Teardown).
- **Not a persistence guarantee.** Treat every `up` as potentially starting from
  nothing. If a fixture matters enough to preserve, it belongs in the repo as
  seed code, not in the skeleton's storage.
- **Not reachable from production.** It is on its own bridge network,
  deliberately not attached to `aspirant-online_default` (§9 threat model).
