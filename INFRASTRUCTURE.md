# Infrastructure Inventory

Current state of everything deployed across projects following these standards. Each project section documents its services, tables, ports, and volumes. Update the relevant section whenever infrastructure changes.

When adding a new service, also follow the naming and contract standards in [CONVENTIONS.md](CONVENTIONS.md). For architectural rationale, see [DECISIONS.md](DECISIONS.md).

*Last updated: 2026-06-22*

---

## aspirant platform

Full-stack web platform (Go + Vue.js + Python microservices) running on a single home server. Each service lives in its own GitHub repository with its own CI/CD pipeline (polyrepo architecture).

---

## System Overview

```
                        ┌─────────────────────────────┐
                        │        Cloudflare DNS        │
                        │                              │
                        │  the-aspirant.com  (proxied) │
                        │  home.the-aspirant.com (DNS) │
                        └──────┬──────────────┬────────┘
                               │              │
                 ┌─────────────▼──┐     ┌─────▼─────────────┐
                 │  Cloudflare    │     │  Direct DNS        │
                 │  Proxy (CDN)   │     │  (no proxy)        │
                 │  HTTP/HTTPS    │     │  SSH :41922        │
                 └───────┬────────┘     └─────┬─────────────┘
                         │                    │
                         ▼                    ▼
  ┌──────────────────────────────────────────────────────────────────┐
  │                        Home Server (aspirant-cell)               │
  │                                                                  │
  │  ┌────────┐  ┌────────┐  ┌──────────┐  ┌─────────┐  ┌────────┐ │
  │  │ Client │  │ Server │  │Transcribe│  │Commander│  │Translat│ │
  │  │ B / G  │  │ Go/Gin │  │ FastAPI  │  │ FastAPI │  │ FastAPI│ │
  │  │ :80    │  │ :8081  │  │ :8082    │  │ :8083   │  │ :8084  │ │
  │  └────────┘  └───┬────┘  └────┬─────┘  └────┬────┘  └────────┘ │
  │                  │            │              │                   │
  │  ┌────────┐  ┌───┴────┐  ┌───┴──────────────┴──┐               │
  │  │Monitor │  │Remarkab│  │     PostgreSQL       │               │
  │  │ FastAPI│  │ FastAPI│  │       :5432          │               │
  │  │ :8085  │  │ :8086  │  └──┬───────────┬───────┘               │
  │  └────────┘  └────────┘     │           │                       │
  │                              │           │                       │
  │              ┌────────┐     │    ┌──────┴───┐                   │
  │              │Advisor │─────┘    │  Ollama  │                   │
  │              │ FastAPI│──────────│  :11434  │                   │
  │              │ :8088  │          │ (intern) │                   │
  │              └────────┘          └──────────┘                   │
  │                                                                  │
  │  Storage: /data/aspirant/ (RAID1 bind mounts)                    │
  └──────────────────────────────────────────────────────────────────┘
```

---

## Services

| Service | Repository | Tech | Container Image | Host Port | Container Port | Memory Limit |
|---------|-----------|------|----------------|-----------|---------------|-------------|
| **PostgreSQL** | — | pgvector/pgvector:pg16 | — (pgvector image) | 127.0.0.1:5432 | 5432 | — |
| **Server** | aspirant-server | Go 1.23 + Gin + GORM | `ghcr.io/.../aspirant-server` | 127.0.0.1:8081 | 8080 | — |
| **Client (blue/green)** | aspirant-client | Vue 3 + Vuetify + Nginx | `ghcr.io/.../aspirant-client` | blue 127.0.0.1:8999, 127.0.0.1:8098; green 127.0.0.1:8997, 127.0.0.1:8096 | 80, 8098 | — |
| **Transcriber** | aspirant-transcriber | Python 3.11 + FastAPI + Whisper | `ghcr.io/.../aspirant-transcriber` | 127.0.0.1:8082 | 8000 | 2 GB |
| **Commander** | aspirant-commander | Python 3.11 + FastAPI + SQLAlchemy + dateparser | `ghcr.io/.../aspirant-commander` | 127.0.0.1:8083 | 8000 | — |
| **Translator** | aspirant-translator | Python 3.11 + FastAPI + Argos Translate | `ghcr.io/.../aspirant-translator` | 127.0.0.1:8084 | 8000 | 2 GB |
| **Monitor** | aspirant-monitor | Python 3.11 + FastAPI + Docker SDK | `ghcr.io/.../aspirant-monitor` | 127.0.0.1:8085 | 8000 | — |
| **Advisor** | aspirant-advisor | Python 3.11 + FastAPI + sentence-transformers + pgvector | `ghcr.io/.../aspirant-advisor` | 127.0.0.1:8088 | 8000 | 2 GB |
| **Browser** | aspirant-browser | Python 3.11 + FastAPI + Selenium + Chromium | `ghcr.io/.../aspirant-browser` | — (internal) | 8000 | 2 GB |
| **Tor** | — | Tor SOCKS5 proxy (egress anonymisation for Browser) | `osminogin/tor-simple` (digest-pinned) | — (internal) | 9050 | 256 MB |
| **Ollama** | — | Ollama (LLM inference) | `ollama/ollama` | — (internal) | 11434 | 6 GB |

**Host-port bindings.** No container port is published on `0.0.0.0`. Public traffic reaches the client through the Cloudflare Tunnel, which `cloudflared` dials out to (system_3 #10829), so the `:80` publish and its Cloudflare-only `DOCKER-USER` filter are retired (system_3 #13608). Every listed host port, including the server's 8081 and the client's second port 8999 (both loopback-only since system_3 #8801; 8081 used to be the one path to the server around nginx and Cloudflare), the client's break-glass listener 8098 (system_3 #8798; see OPERATIONS.md, break-glass), is bound to `127.0.0.1` so it is reachable to on-cell debug shells (localhost) and to compose peers via internal DNS, but never from the LAN or WAN. See system_3 #1379 for the container-escape / weak-DB-credential attack chain this closes; the aspirant-server `/api/*` proxy remains the single authenticated ingress for downstream microservices. `browser` is un-published entirely per #1375.

### Service Dependencies

```
Client (blue/green) ──(standalone, no backend dependency; port 80 via override)

Server ──depends on──▶ PostgreSQL (health check)
       ──proxies to──▶ Transcriber, Commander, Translator, Monitor, Remarkable

Transcriber ──depends on──▶ PostgreSQL (health check)

Commander ──depends on──▶ PostgreSQL (health check)
          ──reads from──▶ voice_messages table (owned by Transcriber)

Translator ──(standalone, no database)

Monitor ──queries Docker API via──▶ docker-socket-proxy (internal net only)
        ──reads──▶ /data volume (disk usage)
        ──reads──▶ /proc, /sys (host CPU, memory, temperature)
        ──sends──▶ SMTP (daily health report email, if configured)

docker-socket-proxy ──bind-mounts (read-only)──▶ /var/run/docker.sock
        (tecnativa/docker-socket-proxy; attached to `docker_proxy_net` —
         an `internal: true` bridge with no host port publish, so the
         socket is unreachable from anything outside the compose graph.
         Allowlist: CONTAINERS + SYSTEM + PING; POST verbs denied. See
         system_3 #1378 for the container-escape rationale.)

Remarkable ──(standalone, no database)
           ──connects to──▶ reMarkable Paper Pro (SSH/rsync over LAN)

Advisor ──depends on──▶ PostgreSQL (health check)
        ──connects to──▶ Ollama (LLM generation)

Browser ──depends on──▶ PostgreSQL (health check)
        ──connects to──▶ Tor SOCKS5 sidecar (egress anonymisation)
        ──connects to──▶ Ollama (LLM-authored flow generation)
        ──writes to──▶ /data/aspirant/browser_flows (per-run screenshots, DOM, HAR)

Ollama ──(standalone, serves LLM models)

```

---

## Database

**Engine:** PostgreSQL 16 (pgvector/pgvector:pg16)
**Database name:** `aspirant_online_db`
**Connection:** `DB_HOST=postgres` (Docker networking)

### Tables

#### Owned by Server (Go/GORM)

| Table | Primary Key | Description | Key Columns |
|-------|------------|-------------|-------------|
| `users` | `id` (int, auto) | User accounts | username, email, password, role_id (FK) |
| `roles` | `id` (int, auto) | Access roles | role_name (unique), role_description |
| `game_scores` | `id` (int, auto) | Universal game leaderboard | user_id (FK), game, mode, score, metadata (JSONB) |
| `messages` | `id` (int, auto) | Message board posts | content, sender_id, sent_at, deleted_at (soft delete) |
| `ludde_feeding_times` | `id` (int, auto) | Pet feeding tracker | timestamp, comment |
| `templates` | `id` (int, auto) | Template/demo model | unique_not_null_field |
| `goal_trees` | `id` (int, auto) | Goal Mapper trees (user-scoped) | user_id (FK), name, root_node_id, editing_session_id, deleted_at (soft delete) |
| `goal_nodes` | `id` (int, auto) | Goal graph nodes | tree_id (FK), parent_id (self-FK), name, node_type (root/goal/milestone/step), color, body (text), sort_order, planned_start, planned_end, completed_at, manual_complete, deleted_at (soft delete) |
| `goal_edges` | `id` (int, auto) | Directed edges between nodes | tree_id (FK), from_id (FK), to_id (FK, unique) |
| `goal_comments` | `id` (int, auto) | Comments on goal nodes | node_id (FK), user_id (FK), body (text), deleted_at (soft delete) |

#### Owned by Transcriber (Python/SQLAlchemy)

| Table | Primary Key | Description | Key Columns |
|-------|------------|-------------|-------------|
| `voice_messages` | `id` (UUID) | Audio transcriptions | filename, status, transcription, language, whisper_model, duration_seconds |

#### Owned by Commander (Python/SQLAlchemy)

| Table | Primary Key | Description | Key Columns |
|-------|------------|-------------|-------------|
| `commander_tasks` | `id` (UUID) | Parsed task commands | title, due_date, status, source_message_id |
| `commander_processed` | `id` (UUID) | Tracking of processed transcriptions | voice_message_id, processed_at |

#### Owned by Finance (RETIRED — pending data deletion, system_3 #4613)

> The Finance service was retired by system_3 #4612. These tables still exist
> and are scheduled for deletion by #4613 (#4508-D1). Removed here once dropped.

| Table | Primary Key | Description | Key Columns |
|-------|------------|-------------|-------------|
| `finance_transactions` | `id` (UUID) | Financial transactions | transaction_hash (UNIQUE), transaction_date, payee, normalized_payee, amount, currency, transaction_type, reference, source_bank, source_file, account_id, category, flow_direction, absolute_amount, created_at, updated_at |
| `finance_categories` | `id` (UUID) | Category mapping rules | payee_pattern, category |
| `finance_payee_normalizations` | `id` (UUID) | Payee normalization rules | payee_pattern, canonical_payee |
| `finance_accounts` | `account_id` (PK) | Bank account definitions | account_name, bank, account_type |

#### Owned by Advisor (Python/SQLAlchemy)

| Table | Primary Key | Description | Key Columns |
|-------|------------|-------------|-------------|
| `advisor_domains` | `id` (UUID) | Knowledge domains (insurance, employment, etc.) | name (UNIQUE), display_name, description, icon, sort_order |
| `advisor_documents` | `id` (UUID) | Uploaded documents and law codes | title, filename, domain (FK), doc_type, language, access_level, tier, file_hash, effective_from/to |
| `advisor_chunks` | `id` (UUID) | Embedded text chunks with metadata | document_id (FK), content, embedding (VECTOR 384), section_id, section_title, page_number, line_start/end, chunk_index |

### Roles (seeded)

| Role | Description |
|------|-------------|
| Admin | Full access + user management |
| Trusted | Family/trusted content access |
| User | Authenticated standard access |
| Gamer | Game-specific access |
| Guest | Public/read-only access |
| Deleted | Soft-deleted users |

---

## API Endpoints (Server)

### Goal Mapper (`/trusted/goals/...`)

Requires JWT authentication (Trusted role or above). All endpoints are user-scoped — users can only access their own trees/nodes.

#### Trees

| Method | Path | Description |
|--------|------|-------------|
| POST | `/trusted/goals/trees` | Create a new tree |
| GET | `/trusted/goals/trees` | List user's trees |
| GET | `/trusted/goals/trees/:id` | Get single tree |
| PATCH | `/trusted/goals/trees/:id` | Rename tree |
| DELETE | `/trusted/goals/trees/:id` | Soft-delete tree |

#### Session Lock

| Method | Path | Description |
|--------|------|-------------|
| POST | `/trusted/goals/trees/:id/open` | Acquire editing session |
| POST | `/trusted/goals/trees/:id/take-over` | Force-acquire (bumps other session) |
| POST | `/trusted/goals/trees/:id/release` | Release editing session |

#### Nodes

| Method | Path | Description |
|--------|------|-------------|
| POST | `/trusted/goals/trees/:tree_id/nodes` | Create node (types: root, goal, milestone, step) |
| GET | `/trusted/goals/trees/:tree_id/nodes` | List nodes (supports timeline filter query params) |
| GET | `/trusted/goals/trees/:tree_id/nodes/:id` | Get single node |
| PATCH | `/trusted/goals/trees/:tree_id/nodes/:id` | Update node |
| DELETE | `/trusted/goals/trees/:tree_id/nodes/:id` | Soft-delete node (edges reconnect: parent inherits children) |
| POST | `/trusted/goals/trees/:tree_id/nodes/:id/complete` | Mark node completed (triggers auto-rollup to ancestors) |
| POST | `/trusted/goals/trees/:tree_id/nodes/:id/uncomplete` | Revert completion |

**Timeline filter query params** (on GET `/nodes`): `period` (day/week/month/quarter/year/custom), `mode` (planned/achieved/combined), `value` (ISO date or range).

#### Comments

| Method | Path | Description |
|--------|------|-------------|
| POST | `/trusted/goals/nodes/:node_id/comments` | Add comment to node |
| GET | `/trusted/goals/nodes/:node_id/comments` | List comments on node |
| PATCH | `/trusted/goals/comments/:id` | Edit comment |
| DELETE | `/trusted/goals/comments/:id` | Delete comment |

---

## Storage

### Docker Volumes

| Volume | Mount Path | Owner | Contents |
|--------|-----------|-------|----------|
| `pgdata` | `/var/lib/postgresql/data` | PostgreSQL | Database files |
| `filedata` | `/data/files` | Server | User uploads (My Files + Shared Files, 50 GB limits) |
| `audiodata` | `/data/audio` | Transcriber | Voice message audio files |
| `translatordata` | `/data/models` | Translator | Argos translation language models (re-downloadable) |
| `remarkabledata` | `/data/remarkable` | *(service retired 2026-08-17; host data retained pending operator decision)* | Synced reMarkable notebook files + to-device staging |
| `advisordata` | `/data/advisor` | Advisor | Uploaded documents (contracts, policies, law) |
| `browserdata` | `/data/aspirant/browser_flows` | Browser | Per-run browser-flow assets (screenshots, DOM snapshots, HAR files), keyed by `run_id` |
| `/data/aspirant/import-failures` (bind) | `/data/import-failures` | Server only | Copies of failed invoice-import uploads, deleted after 168 h at most; in no backup; mode 0700, uid 1000 (see docs/OPERATIONS.md, "Failed-import copies") |
| `ollamadata` | `/root/.ollama` | Ollama | LLM model weights (re-downloadable) |

### Lake Skeleton (phase 0, disposable)

Separate compose project `aspirant-lake-skeleton` — **not** part of the production
stack. See [docs/LAKE_SKELETON.md](docs/LAKE_SKELETON.md).

| Path | Owner | Contents |
|------|-------|----------|
| `/data/lake-skeleton/garage-data` (`LAKE_SKELETON_DATA_DIR`) | Garage | S3 objects (the lake's blocks) |
| `/lake/lake-skeleton/garage/meta` | Garage | Cluster metadata |
| `/lake/lake-skeleton/catalog` | PostgreSQL 16 | DuckLake catalog `lake_catalog_skeleton` |
| `/lake/lake-skeleton/config` | — | Generated `garage.toml` |
| `/lake/lake-skeleton/lake-skeleton.env` | — | Generated credentials (mode 600) |

Bind mounts, not named volumes, so the whole stack is one path to delete.
**Publishes no host ports** — the S3 API and catalog are reachable only from the
project's own bridge network, which is deliberately not attached to
`aspirant-online_default`. Until system_3 #12472's move everything lived under
`/scratch/lake-skeleton`. Since it, the blocks are on `/data` and the rest on
`/lake` (`LAKE_SKELETON_ROOT`), which is never on `/data`.

### Local Asset Storage

Assets (images, audio, dictionary files) are served from `/data/aspirant/assets/` on the host, mounted into the server container. The server builds an in-memory MD5 index at startup for O(1) lookups via `GET /fetch-object/:hash`.

AWS S3 was previously used for assets but has been fully replaced by local storage.

---

## Networking

### DNS Records (Cloudflare)

| Record | Type | Proxied | Purpose |
|--------|------|---------|---------|
| `the-aspirant.com` | A | Yes | Web traffic (HTTP/HTTPS via Cloudflare CDN) |
| `home.the-aspirant.com` | A | No | Direct access (SSH on port 41922) |

DNS is updated every 5 minutes by a cron job (`scripts/update-dns.sh`, plus an `@reboot` entry) in the `aspirant` user's crontab, to handle the dynamic IP. Both records are updated on every IP change and each response is checked independently — a failed update of `home.the-aspirant.com` takes SSH to the cell with it, so it is never folded into the root record's result.

The Cloudflare token is read from `~/.config/aspirant/ddns.env` (owner `aspirant`, mode 0600); the script holds no credential and refuses to run without the file. See `docs/OPERATIONS.md` §Cloudflare DDNS credential for installation and rotation.

### Port Map

| Port | Service | Access |
|------|---------|--------|
| 22 (→41922) | SSH | Direct via `home.the-aspirant.com` |
| 80 | Client (blue/green) | Via Cloudflare proxy |
| 5432 | PostgreSQL | Internal only (localhost) |
| 8081 | Server API | Localhost only; the public path is nginx `/api/` behind Cloudflare |
| 8082 | Transcriber API | Local network only |
| 8083 | Commander API | Local network only |
| 8084 | Translator API | Local network only |
| 8085 | Monitor API | Local network only |
| 8086 | Remarkable API | Local network only |
| 8088 | Advisor API | Local network only |
| 8089 | Browser API | Local network only |
| 8999 / 8997 | Client web, blue / green slot | Localhost only (post-deploy smoke checks) |
| 8098 / 8096 | Client break-glass listener, blue / green slot | Localhost only, over SSH (OPERATIONS.md, break-glass) |
| — | Lake skeleton (Garage S3, catalog) | **No host port.** Docker network only (§4 of the data-lake design forbids new public ports) |

### Internal Docker Network

Services communicate by container name. The Go server acts as API gateway, proxying requests to microservices:

- `postgres` — database hostname
- `server` — Go API gateway
- `client-blue` / `client-green` — frontend slots (one active at a time, port 80 via override)
- `transcriber` — transcription API (proxied by server via `TRANSCRIBER_URL`, default `http://transcriber:8000`)
- `commander` — voice command parser (proxied by server via `COMMANDER_URL`, default `http://commander:8000`)
- `translator` — text translation (proxied by server via `TRANSLATOR_URL`, default `http://translator:8000`)
- `monitor` — system metrics (proxied by server via `MONITOR_URL`, default `http://monitor:8000`)
- `advisor` — document RAG assistant (proxied by server via `ADVISOR_URL`, default `http://advisor:8000`)
- `browser` — agentic browser-automation runner (host port 8089; reachable internally as `http://browser:8000`; egresses via the Tor SOCKS5 sidecar)
- `tor` — Tor SOCKS5 sidecar (internal only; reachable from `browser` as `socks5://tor:9050` via `TOR_SOCKS_URL`; no host port exposed)
- `ollama` — local LLM inference (internal only, accessed by advisor via `OLLAMA_URL`, default `http://ollama:11434`)

### Device Mesh

Personal devices connect to aspirant-cell via SSH for shell access, file sync, or tunneling. Each device has its own Ed25519 key with per-device restrictions. Configuration and public keys are tracked in the `mesh/` directory.

| Device | Key Name | Access Level | Connection |
|--------|----------|-------------|------------|
| Laptop | `laptop` | Full shell + tunnel | On-demand SSH, persistent reverse tunnel on :2200 |
| Phone (Android) | `phone` | Full shell | On-demand SSH via Termux |
| reMarkable Paper Pro | `remarkable` | rsync only | Daily systemd timer |

**Reverse tunnel ports (reserved: 2200-2299):** 2200 = laptop.

See [mesh/README.md](mesh/README.md) for setup instructions, adding devices, and extending with reverse tunnels.

---

## CI/CD

### Polyrepo Pipelines

Each service has its own GitHub repository with an independent CI pipeline (`.github/workflows/ci.yml`).

**Trigger:** Push to `main` or PR to `main`

```
Per-repo: Checkout → Test → Login to GHCR → Build & push Docker image
```

**Images built (one per repo):**

| Repository | Image |
|-----------|-------|
| aspirant-server | `ghcr.io/the-anonymous-aspirant/aspirant-server:latest` |
| aspirant-client | `ghcr.io/the-anonymous-aspirant/aspirant-client:latest` |
| aspirant-transcriber | `ghcr.io/the-anonymous-aspirant/aspirant-transcriber:latest` |
| aspirant-commander | `ghcr.io/the-anonymous-aspirant/aspirant-commander:latest` |
| aspirant-translator | `ghcr.io/the-anonymous-aspirant/aspirant-translator:latest` |
| aspirant-monitor | `ghcr.io/the-anonymous-aspirant/aspirant-monitor:latest` |
| aspirant-advisor | `ghcr.io/the-anonymous-aspirant/aspirant-advisor:latest` |
| aspirant-browser | `ghcr.io/the-anonymous-aspirant/aspirant-browser:latest` |

**Retention:** 3 most recent versions kept, older versions deleted.

### Deployment Process

```bash
ssh cell
cd ~/aspirant-deploy

# Backend services: every service but the two client slots
SERVICES="$(docker compose config --services | grep -vxE 'client-(blue|green)')"
docker compose pull $SERVICES && docker compose up -d --force-recreate $SERVICES

# Client (blue-green flip, no tunnel gap)
./scripts/deploy-client.sh          # pull latest + flip to the standby slot
./scripts/deploy-client.sh status   # show the live slot and its loopback ports
./scripts/deploy-client.sh swap     # flip without pulling (instant rollback)
```

The SSH alias `cell` is configured in `~/.ssh/config`. Some older docs may reference `ssh aspirant` — both work but `cell` is preferred.

No automated deployment — manual pull after CI builds complete.

**Important:** Always use `--force-recreate` to pick up new images, and never on the client slots. Use `./scripts/deploy-client.sh` for the frontend: it health-checks the new slot before it joins the tunnel, and recreates nothing that is serving (system_3 #13082; docs/OPERATIONS.md, Client slots).

---

## Authentication

| Component | Method | Details |
|-----------|--------|---------|
| Server API | JWT (24h expiry) | Bearer token in Authorization header |
| Transcriber API | None (v1) | Local network only, no auth |
| Commander API | None (v1) | Local network only, no auth |
| Translator API | None (v1) | Local network only, no auth |
| Monitor API | None (v1) | Local network only, no auth |
| Remarkable API | None (v1) | Local network only, no auth |
| Advisor API | None (v1) | Local network only, no auth |
| Browser API | None (v1) | Local network only, no auth |
| Ollama API | None | Internal only, accessed by advisor |
| SSH | Key-based | Port 41922, `~/.ssh/the_aspirant_git` |
| GHCR | GitHub PAT | `read:packages` scope, stored on server |

---

## Secrets & Configuration

### Runtime (`.env` file on server)

| Variable | Services | Sensitivity |
|----------|----------|-------------|
| `DB_USER` | Server, Transcriber, Commander | Low |
| `DB_PASSWORD` | Server, Transcriber, Commander | High |
| `DB_NAME` | Server, Transcriber, Commander | Low |
| `DB_HOST` | Server, Transcriber, Commander | Low |
| `AWS_ACCESS_KEY_ID` | Server | High |
| `AWS_SECRET_ACCESS_KEY` | Server | High |
| `AWS_REGION` | Server | Low |
| `S3_BUCKET_NAME` | Server | Low |
| `WHISPER_MODEL` | Transcriber | Low |
| `AUDIO_STORAGE_PATH` | Transcriber | Low |
| `TRANSCRIBER_URL` | Server | Low |
| `COMMANDER_URL` | Server | Low |
| `TRANSLATOR_URL` | Server | Low |
| `MONITOR_URL` | Server | Low |
| `ADVISOR_URL` | Server | Low |
| `OLLAMA_URL` | Advisor | Low |
| `OLLAMA_MODEL` | Advisor | Low |
| `TOR_SOCKS_URL` | Browser | Low |
| `SMTP_HOST` | Monitor | Low |
| `SMTP_PORT` | Monitor | Low |
| `SMTP_USER` | Monitor | Low |
| `SMTP_PASSWORD` | Monitor | High |
| `ALERT_EMAIL_TO` | Monitor | Low |
| `ALERT_EMAIL_FROM` | Monitor | Low |
| `DAILY_REPORT_HOUR` | Monitor | Low |

### Build-time (GitHub Secrets)

Same DB and AWS variables are passed as build args for the Server image.

---

## Monitoring

The **monitor** service provides container status, disk usage, and system metrics via API. Additionally:

| Check | Command |
|-------|---------|
| Container status | `docker compose ps` |
| Container logs | `docker compose logs -f {service}` |
| Resource usage | `docker stats` |
| Disk usage | `df -h` |
| Server health | `curl http://localhost:8081/health` |
| Transcriber health | `curl http://localhost:8082/health` |
| Commander health | `curl http://localhost:8083/health` |
| Translator health | `curl http://localhost:8084/health` |
| Monitor health | `curl http://localhost:8085/health` |
| Remarkable health | `curl http://localhost:8086/health` |
| Advisor health | `curl http://localhost:8088/health` |
| Browser health | `curl http://localhost:8089/health` |
| DB connectivity | `pg_isready -U $DB_USER -d $DB_NAME` |
| Integration tests | `./tests/integration.sh` (in aspirant-deploy) |
