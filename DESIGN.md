# Data Schema Design — Managed Coding-Agents Platform

Target stack: **AWS ECS** (control plane + Sandcastle-powered sandboxes) and **RDS PostgreSQL**. The companion `schema.sql` is a complete, runnable DDL that was applied and smoke-tested against PostgreSQL 16 (session creation, event sequencing, `SKIP LOCKED` queue claiming, and dedupe constraints all verified).

---

## 1. Research findings

### 1.1 Multica (multica-ai/multica) — schema deep-dive

I applied all 215 of multica's migrations to a live Postgres and dumped the resulting schema (73 tables, included as `multica_schema_reference.sql`). Multica is Go + sqlc + PostgreSQL 17, and its schema encodes several years' worth of production lessons. The patterns worth adopting:

**Postgres is the queue.** `agent_task_queue` is a full work queue inside Postgres: workers claim rows with `FOR UPDATE SKIP LOCKED`, a `prepare_lease_expires_at` lease protects dispatched tasks while a daemon initializes, a sweeper reclaims stale dispatches with a CTE that re-checks status at apply time so it can never clobber an in-flight task, and `attempt`/`max_attempts` drive retries. Every hot query path has a matching **partial index** (`WHERE status = 'queued'`, `WHERE status = 'dispatched' AND started_at IS NULL`, deferred tasks by `fire_at`), which keeps claim indexes tiny no matter how large the table's history grows. A partial **unique** index (`idx_one_pending_task_per_issue_agent`) enforces "at most one pending task per issue+agent" in the database rather than in application code.

**Hybrid relational/JSONB config.** Columns exist for anything filtered, joined, or constrained (`model`, `status`, `permission_mode`, `visibility` — all with named CHECK constraints); provider-specific shapes live in jsonb (`runtime_config`, `mcp_config`, `custom_env`, `custom_args`). Multica uses `text + CHECK` everywhere instead of native enums, because adding a value to a CHECK constraint is a metadata-only migration while altering enums historically caused pain.

**Folder-based skills.** `skill` (identity + main content) plus `skill_file` (`UNIQUE(skill_id, path)`) — a skill is literally a folder of files. `agent_skill` joins agents to skills with an `enabled` flag. This is exactly the shape you asked for; the gap in multica's version is that skills are mutated in place, so you can't know what content a past run used.

**Sessions split from transcripts.** `chat_session` holds mutable state including the provider-native `session_id` (text) used for CLI resume and a `work_dir`; `chat_message` and `task_message` (seq-ordered, with `type`, `tool`, `input`, `output` columns) hold the transcript.

**Metering done right.** `task_usage` keys on `UNIQUE(task_id, provider, model)` with upsert-accumulate for input/output/cache-read/cache-write tokens, then an incremental hourly rollup (`task_usage_hourly` + a dirty-row queue fed by triggers + `pg_cron`) keeps dashboards cheap.

**Token hygiene.** Every credential table (`personal_access_token`, `daemon_token`, `task_token`) stores `token_hash` (unique) plus a display `token_prefix`, expiry, and revocation — never the raw token. `task_token` is a narrowly-scoped credential minted per task so a runner can only touch its own task.

Patterns I deliberately did **not** copy: multica has significant accretion scar tissue (three parallel `lark_*`/`channel_*` integration table families, `legacy_daemon_id` columns, numbered index-rename migrations). Its agents are also mutated in place rather than versioned, and its issue-tracker layer (issues, comments, reactions, inbox) is a product decision you don't need.

### 1.2 Claude Managed Agents — the reference resource model

Anthropic's Managed Agents is the closest thing to a canonical architecture for exactly your product. Its resource model: an **agent** defines model, system prompt, tools, MCP servers, and skills, is created once and referenced by ID across sessions; an **environment** configures where the agent runs; a **session** references agent + environment, receives user events, streams agent events back, and persists the full event history server-side. Agents are **versioned resources** — sessions pin a version or take per-session **overrides** that never propagate back to the agent. Sessions are explicit **state machines** with rules like "a running session cannot be archived; interrupt it first."

Anthropic's engineering account of the system distills to three virtualized components: the **session** (append-only log of everything that happened), the **harness** (stateless loop that calls the model and routes tool calls), and the **sandbox** (disposable container). Crash recovery is `wake(sessionId)` — reread the log, resume. Credentials follow the **vault** pattern: OAuth tokens live outside the sandbox and are injected via a proxy; git tokens are wired into the repo remote at sandbox init so the agent never handles them. These choices are what make the system horizontally scalable and debuggable, and they map directly onto schema decisions (see §2).

### 1.3 Sandcastle (mattpocock/sandcastle)

Sandcastle orchestrates coding agents in pluggable sandboxes (Docker, Podman, Vercel built-in; you'll implement an ECS provider). Two facts constrain the schema: (1) **session resumption is provider-dependent** — claudeCode, codex, and pi can resume; cursor, opencode, and copilot cannot, and retry-with-resume throws for non-resumable providers. So provider capabilities must be *data* the dispatcher consults (`agent_provider.supports_session_resume`), and the provider-native session id must be persisted (`session.harness_session_id`). (2) Sandcastle merges env from agent provider, sandbox provider, and `.env` resolution with conflict detection — so agent-level env (`agent_version.env`) and environment-level env/secrets must be stored separately, not pre-merged.

### 1.4 Sandbox platforms (E2B, Daytona, sandbox0, k8s agent-sandbox)

Every serious sandbox platform converged on the same nouns: a **template** (image, resources, warm pool, network policy — the reproducible blueprint), a **sandbox** (an isolated instance created from a template, one per task), **snapshots/volumes** for pause–resume and durable state, **warm pools** to hide cold starts, and **network policy with destination-scoped credential injection**. The k8s agent-sandbox SIG adds the useful framing of sandboxes as *stateful singletons with stable identity and explicit lifecycle* (create, pause, resume, scheduled deletion). The schema mirrors this exactly: `environment` (template) → `sandbox` (instance, ECS task) with `idle_expires_at` / `hard_expires_at` TTLs, heartbeats, and an optional `snapshot_uri`.

---

## 2. The recommended model, and why it's the best fit

The schema is organized around one central split — **immutable, versioned definitions** vs. **mutable runtime state machines** — connected by an **append-only event log** and a **Postgres-native job queue**.

```
DEFINITIONS (immutable, versioned)          RUNTIME (mutable state machines)
────────────────────────────────           ─────────────────────────────────
agent ──▶ agent_version ─┐                  session ──▶ session_event (append-only,
             │           │  pinned by           │            partitioned monthly)
             ├─▶ agent_version_skill ──▶        ├──▶ sandbox (ECS task, TTL+heartbeat)
             │        skill_version ─▶ skill_file
             └─▶ agent_version_mcp_server ─▶ mcp_server
environment ──▶ environment_secret ─▶ secret (KMS envelope)

CONTROL PLANE: job (SKIP LOCKED queue) · approval_request · usage_record/usage_hourly · audit_log
```

**Why versioned agent definitions.** Your monitoring page must answer "what configuration produced this transcript?" — forever. If agents are edited in place (multica's weakness), that question becomes unanswerable the moment someone tweaks a system prompt mid-incident. Versioning also gives you staged rollouts, one-click rollback (a head-pointer update), and safe session-local experimentation via `session.overrides` — the exact semantics Anthropic chose for Managed Agents. Skills get the same treatment (`skill_version` + `skill_file`), and agent versions pin *skill versions*, so an agent version is a fully reproducible closure. The cost is a copy-on-write insert instead of an UPDATE — trivial next to the value.

**Why an append-only event log instead of a mutable messages table.** A single `session_event` table with `(session_id, seq)` ordering and `{domain}.{action}` types is simultaneously your transcript, your monitoring feed, your interrupt/resume audit trail, and your crash-recovery mechanism (Anthropic's `wake(sessionId)` pattern: reread the log, resume from the last event). Interruption and resumption become *events and status transitions*, never destructive updates — which is what makes "interrupting, resuming agent sessions" trustworthy in the UI. It's insert-only (no vacuum churn, no lock contention on hot rows), and monthly range partitioning means retention is `DROP PARTITION` instead of a multi-day `DELETE`. The per-session `seq` is allocated by bumping `session.last_event_seq` in the same transaction as the insert, which also serializes writers per session for free.

**Why Postgres-as-queue instead of SQS/Redis.** You have ECS and RDS — nothing else. A `job` table with `FOR UPDATE SKIP LOCKED`, leases, retries, `fire_at` scheduling, and a partial-unique dedupe index gives you everything SQS would, plus two things SQS cannot: **transactional enqueue** (create session + enqueue provision job atomically, no outbox pattern needed) and **queryability** (the monitoring page can show queue depth and stuck jobs with a SELECT). Multica runs this pattern in production at 19k-star scale; its comments document the exact race conditions the lease/CAS discipline closes. At your throughput (agent tasks are seconds-to-hours long, not microsecond-scale), a partial index over queued rows is nowhere near Postgres's limits. If you ever outgrow it, the `job` table's semantics port 1:1 to SQS.

**Why environment/sandbox split.** `environment` is the reusable blueprint (ECR image, cpu/mem, network policy, setup script, warm-pool size — everything an ECS `RunTask` call needs); `sandbox` is one disposable ECS task with its ARNs, IP, heartbeat, and TTLs. Sessions point at their *current* sandbox but survive its death: because the transcript lives in `session_event` and the provider session id lives in `session.harness_session_id`, a replacement sandbox can resume a resumable provider exactly where it left off. That is the "decouple the brain from the hands" lesson, encoded as foreign keys.

**Why secrets as first-class rows with KMS envelope encryption.** MCP servers and environments both need credentials, and the single worst failure mode of an agent platform is an agent exfiltrating a token. Storing ciphertext + KMS key reference in a `secret` table, referenced by id (`{"$secret": "<uuid>"}`) from MCP configs and mapped to env vars per environment, means raw tokens exist only transiently in the provisioner's memory — never in the DB, never in agent context, mirroring Managed Agents' vault design.

**Why text + CHECK, UUIDv7, denormalized workspace_id.** CHECK constraints make status-value migrations metadata-only. UUIDv7 keeps globally-unique ids while preserving insert locality in every index (a real problem with v4 UUIDs at event-log volumes); the provided function is dropped when you move to PG 18's native `uuidv7()`. `workspace_id` on every tenant-owned row makes every query tenant-scoped by construction, makes composite tenant-safe indexes possible, and leaves the door open to Row-Level Security later without a data migration.

### Alternatives considered and rejected

**One giant `config` jsonb per agent** — maximally flexible, but you lose CHECK-constraint validation, per-field indexing, and any ability to query "all agents on model X". The hybrid approach costs nothing and keeps both.

**Separate tables per event type** (tool_calls, messages, status_changes) — forces N-way UNION for the timeline the monitoring UI renders 99% of the time. Type-specific payloads are jsonb with a `type` discriminator; add typed materialized projections later *if* an analytical need appears.

**SQS/Step Functions for orchestration** — adds infrastructure you don't have, and loses transactional enqueue with the rows it relates to. Revisit only at throughput you're unlikely to hit.

**Storing skill files / transcripts in S3 only** — folder-of-text-files skills are small and version-controlled; keeping them in Postgres (multica does the same) makes the skills editor page a plain CRUD UI with transactional versioning. The escape hatch exists: `skill_file.is_external` for large/binary assets, `sandbox.snapshot_uri` for filesystem snapshots.

---

## 3. Table inventory (24 relations + partitions)

| Area | Tables | Notes |
|---|---|---|
| Reference | `agent_provider` | Provider capabilities as data (resume support, config JSON Schema for dynamic forms) |
| Tenancy | `user_account`, `workspace`, `workspace_member`, `api_key` | Hashed tokens + display prefix |
| Secrets | `secret` | KMS envelope ciphertext only |
| Agents | `agent`, `agent_version`, `agent_version_skill`, `agent_version_mcp_server` | Immutable versions; head pointer on `agent` |
| Skills | `skill`, `skill_version`, `skill_file` | Folder model; one `SKILL.md` entry enforced by partial unique index |
| MCP | `mcp_server` | stdio/http/sse; secret refs by id |
| Sandboxing | `environment`, `environment_secret`, `sandbox` | Template/instance split; TTL + heartbeat sweeps |
| Sessions | `session`, `session_event` (partitioned), `approval_request` | Event-sourced transcript; interactive permission gates |
| Control plane | `job` | SKIP LOCKED queue, leases, `fire_at`, dedupe |
| Metering | `usage_record`, `usage_hourly` | Upsert-accumulate + pg_cron rollup |
| Audit | `audit_log` (partitioned) | Who did what |

Key state machines:

- `session.status`: created → provisioning → queued → running ⇄ awaiting_input / interrupted / paused → completed | failed → archived
- `sandbox.status`: pending → provisioning → ready → running ⇄ idle → paused | draining → terminated | failed
- `job.status`: queued → leased → running → completed | failed | cancelled (lease expiry ⇒ back to queued while attempts remain)

---

## 4. Operational best practices on RDS

**Migrations.** Sequential numbered up/down SQL files (golang-migrate, dbmate, or Atlas), applied by a one-shot ECS task before deploy. Never edit an applied migration. Generate typed data access from the schema (sqlc for Go, Drizzle/Kysely for TypeScript) so queries are compile-time-checked against these tables.

**Connection pooling.** Agent runners + API nodes on ECS will exhaust RDS connections fast. Put RDS Proxy (or PgBouncer in transaction mode) in front of everything *except* the LISTEN/NOTIFY subscribers, which need direct long-lived connections (session-level features don't survive transaction pooling).

**Realtime.** The `session_event` insert trigger emits `pg_notify` with a `(session_id, seq, type)` pointer; API nodes LISTEN and push over WebSocket/SSE, fetching payloads by key. Clients reconnect with their last seen `seq` and backfill from the table — the event log makes resumable streams free. If notify volume ever becomes a bottleneck, switch subscribers to polling `WHERE session_id = $1 AND seq > $2` — same schema, no migration.

**Partition maintenance.** Enable `pg_partman` (supported on RDS) for `session_event` and `audit_log`: monthly partitions, `premake = 3`, retention by dropping partitions. Keep the DEFAULT partitions as a safety net.

**Scheduled work.** `pg_cron` (supported on RDS) runs `rollup_usage_hourly()` every 5 minutes plus the sweepers: requeue expired job leases, terminate sandboxes past `idle_expires_at`/`hard_expires_at`, expire stale `approval_request` rows.

**Backups & safety.** PITR on (it's the recovery story for a bad migration), `deletion protection` on, and because `session_event` is append-only, logical replication to an analytics store later is trivial.

**Indexing discipline.** Every status-driven scan already has a partial index; keep that rule as you add queries. BRIN on `session_event.created_at` gives near-free time-range scans on the log. `pg_trgm` GIN indexes power fuzzy search over agent/skill/session names (multica's exact search approach).

**Security.** RLS policies are sketched (commented) in the DDL — enable them if anything besides the trusted backend ever reads the DB. Rotate `secret` rows by bumping `version`; scope per-sandbox credentials the way multica's `task_token` does if sandboxes call back to your API (mint a hashed, task-scoped, short-expiry token at provision time).
