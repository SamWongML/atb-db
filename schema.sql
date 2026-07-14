-- ============================================================================
-- Managed Coding-Agents Platform — PostgreSQL schema (RDS-ready)
-- ============================================================================
-- Target: PostgreSQL 16/17 on Amazon RDS. Uses only RDS-supported extensions.
--
-- Design lineage (see DESIGN.md for full rationale):
--   * Resource model mirrors Claude Managed Agents:
--       agent (versioned definition) -> environment (where it runs)
--       -> session (stateful run) -> append-only event log -> sandbox (disposable)
--   * Operational patterns proven in multica (multica-ai/multica):
--       Postgres-as-queue with FOR UPDATE SKIP LOCKED + lease reclaim,
--       text + CHECK instead of enums, workspace_id denormalized everywhere,
--       hashed tokens with display prefix, folder-based skills (skill_file),
--       per-(run,provider,model) usage rows + hourly rollups.
--   * Sandcastle constraint: session resumability varies by provider
--     (claude_code/codex/pi resume; cursor/opencode/copilot do not),
--     so provider capabilities are data, not code.
--
-- Conventions:
--   * Primary keys: UUIDv7 (time-ordered => index-friendly inserts).
--   * All timestamps: timestamptz.
--   * Enum-like columns: text + named CHECK constraint (cheap to migrate).
--   * "Definition" tables are immutable & versioned; "runtime" tables are
--     mutable state machines. Sessions pin definition versions.
--   * workspace_id is denormalized onto every tenant-owned table.
-- ============================================================================

BEGIN;

CREATE EXTENSION IF NOT EXISTS pgcrypto;   -- gen_random_uuid, digest
CREATE EXTENSION IF NOT EXISTS pg_trgm;    -- fuzzy search on names/titles
-- On RDS also enable (require parameter-group changes / shared_preload_libraries):
--   CREATE EXTENSION pg_cron;      -- scheduled rollups & sweeps
--   CREATE EXTENSION pg_partman;   -- automatic partition maintenance

-- ----------------------------------------------------------------------------
-- UUIDv7 generator. PostgreSQL 18 ships native uuidv7(); until your RDS
-- instance is on 18, this pure-SQL implementation produces spec-compliant
-- time-ordered UUIDs. Drop it when you upgrade.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION uuidv7() RETURNS uuid
LANGUAGE sql VOLATILE PARALLEL SAFE AS $$
  SELECT encode(
    set_bit(
      set_bit(
        overlay(uuid_send(gen_random_uuid())
                PLACING substring(int8send(floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint) FROM 3)
                FROM 1 FOR 6),
        52, 1),
      53, 1),
    'hex')::uuid;
$$;

-- Generic updated_at maintenance.
CREATE OR REPLACE FUNCTION set_updated_at() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END $$;

-- ============================================================================
-- 1. REFERENCE DATA
-- ============================================================================

-- Provider registry: which agent CLIs/harnesses exist and what they can do.
-- Keeping this in data (not code) lets the frontend render provider pickers
-- and lets the dispatcher decide resume-vs-fresh without a deploy.
CREATE TABLE agent_provider (
  code                     text PRIMARY KEY,          -- 'claude_code', 'codex', 'opencode', ...
  display_name             text NOT NULL,
  supports_session_resume  boolean NOT NULL DEFAULT false, -- sandcastle: claude_code/codex/pi yes; cursor/opencode/copilot no
  supports_mcp             boolean NOT NULL DEFAULT true,
  supports_hooks           boolean NOT NULL DEFAULT false,
  default_model            text,
  models                   jsonb NOT NULL DEFAULT '[]'::jsonb,  -- selectable models for the UI
  config_schema            jsonb NOT NULL DEFAULT '{}'::jsonb,  -- JSON Schema for provider_config (drives dynamic forms)
  enabled                  boolean NOT NULL DEFAULT true,
  created_at               timestamptz NOT NULL DEFAULT now(),
  updated_at               timestamptz NOT NULL DEFAULT now()
);

INSERT INTO agent_provider (code, display_name, supports_session_resume, supports_hooks, default_model) VALUES
  ('claude_code', 'Claude Code',  true,  true,  'claude-opus-4-8'),
  ('codex',       'OpenAI Codex', true,  false, 'gpt-5.2-codex'),
  ('opencode',    'OpenCode',     false, false, NULL),
  ('cursor',      'Cursor Agent', false, false, NULL),
  ('pi',          'Pi',           true,  false, NULL);

-- ============================================================================
-- 2. IDENTITY & TENANCY
-- ============================================================================

CREATE TABLE user_account (              -- "user" is a reserved word; avoid it
  id          uuid PRIMARY KEY DEFAULT uuidv7(),
  email       text NOT NULL,
  name        text NOT NULL DEFAULT '',
  avatar_url  text,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX user_account_email_key ON user_account (lower(email));

CREATE TABLE workspace (
  id          uuid PRIMARY KEY DEFAULT uuidv7(),
  slug        text NOT NULL,
  name        text NOT NULL,
  settings    jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  deleted_at  timestamptz,
  CONSTRAINT workspace_slug_key UNIQUE (slug)
);

CREATE TABLE workspace_member (
  id            uuid PRIMARY KEY DEFAULT uuidv7(),
  workspace_id  uuid NOT NULL REFERENCES workspace(id) ON DELETE CASCADE,
  user_id       uuid NOT NULL REFERENCES user_account(id) ON DELETE CASCADE,
  role          text NOT NULL DEFAULT 'member',
  created_at    timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT workspace_member_role_check CHECK (role IN ('owner','admin','member')),
  CONSTRAINT workspace_member_unique UNIQUE (workspace_id, user_id)
);
CREATE INDEX idx_workspace_member_user ON workspace_member (user_id, workspace_id);

-- API keys / personal access tokens. NEVER store raw tokens: store a SHA-256
-- hash for lookup and a short display prefix ("mck_ab12…") for the UI.
CREATE TABLE api_key (
  id            uuid PRIMARY KEY DEFAULT uuidv7(),
  user_id       uuid NOT NULL REFERENCES user_account(id) ON DELETE CASCADE,
  workspace_id  uuid REFERENCES workspace(id) ON DELETE CASCADE,  -- NULL = user-global
  name          text NOT NULL,
  token_prefix  text NOT NULL,
  token_hash    text NOT NULL,
  scopes        text[] NOT NULL DEFAULT '{}',
  expires_at    timestamptz,
  last_used_at  timestamptz,
  revoked_at    timestamptz,
  created_at    timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT api_key_token_hash_key UNIQUE (token_hash)
);
CREATE INDEX idx_api_key_user ON api_key (user_id) WHERE revoked_at IS NULL;

-- ============================================================================
-- 3. SECRETS
-- ============================================================================
-- Envelope encryption: the app encrypts with a data key wrapped by AWS KMS;
-- Postgres stores only ciphertext + the KMS key reference. Never plaintext.
-- Secrets are referenced (by id) from environments and MCP server configs,
-- following the Managed Agents "vault" pattern: credentials live outside the
-- sandbox and are injected at provision time, never handled by the agent.

CREATE TABLE secret (
  id            uuid PRIMARY KEY DEFAULT uuidv7(),
  workspace_id  uuid NOT NULL REFERENCES workspace(id) ON DELETE CASCADE,
  name          text NOT NULL,                 -- e.g. 'GITHUB_TOKEN'
  description   text NOT NULL DEFAULT '',
  ciphertext    bytea NOT NULL,                -- AES-GCM ciphertext (nonce included)
  kms_key_id    text NOT NULL,                 -- wrapping key reference
  version       integer NOT NULL DEFAULT 1,    -- bump on rotation
  created_by    uuid REFERENCES user_account(id) ON DELETE SET NULL,
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT secret_name_key UNIQUE (workspace_id, name),
  CONSTRAINT secret_name_format CHECK (name ~ '^[A-Za-z_][A-Za-z0-9_]*$')
);

-- ============================================================================
-- 4. SKILLS — folder-based, versioned (the "modern style where a folder is
--    involved": SKILL.md entry file + arbitrary supporting files, like
--    Anthropic Agent Skills and multica's skill/skill_file split)
-- ============================================================================

CREATE TABLE skill (
  id              uuid PRIMARY KEY DEFAULT uuidv7(),
  workspace_id    uuid NOT NULL REFERENCES workspace(id) ON DELETE CASCADE,
  slug            text NOT NULL,               -- folder name: 'deploy-checklist'
  display_name    text NOT NULL,
  description     text NOT NULL DEFAULT '',
  latest_version  integer NOT NULL DEFAULT 0,  -- denormalized head pointer
  archived_at     timestamptz,
  created_by      uuid REFERENCES user_account(id) ON DELETE SET NULL,
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT skill_slug_key UNIQUE (workspace_id, slug),
  CONSTRAINT skill_slug_format CHECK (slug ~ '^[a-z0-9]([a-z0-9-]*[a-z0-9])?$')
);
CREATE INDEX idx_skill_name_trgm ON skill USING gin (lower(display_name) gin_trgm_ops);

-- Immutable snapshot of a skill folder. Editing = new version. This is what
-- makes "which skill content did that run actually use?" answerable forever.
CREATE TABLE skill_version (
  id            uuid PRIMARY KEY DEFAULT uuidv7(),
  skill_id      uuid NOT NULL REFERENCES skill(id) ON DELETE CASCADE,
  version       integer NOT NULL,
  description   text NOT NULL DEFAULT '',      -- frontmatter description at this version
  frontmatter   jsonb NOT NULL DEFAULT '{}'::jsonb, -- parsed SKILL.md YAML frontmatter
  content_hash  text NOT NULL,                 -- sha256 over sorted (path, sha256) pairs
  change_note   text NOT NULL DEFAULT '',
  created_by    uuid REFERENCES user_account(id) ON DELETE SET NULL,
  created_at    timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT skill_version_key UNIQUE (skill_id, version)
);

CREATE TABLE skill_file (
  id                uuid PRIMARY KEY DEFAULT uuidv7(),
  skill_version_id  uuid NOT NULL REFERENCES skill_version(id) ON DELETE CASCADE,
  path              text NOT NULL,             -- relative: 'SKILL.md', 'scripts/run.py'
  content           text NOT NULL,             -- text files inline; large/binary => S3, store uri in content as 's3://...' + is_external
  is_external       boolean NOT NULL DEFAULT false,
  size_bytes        bigint NOT NULL DEFAULT 0,
  sha256            text NOT NULL,
  is_entry          boolean NOT NULL DEFAULT false, -- exactly one SKILL.md per version (enforced below)
  created_at        timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT skill_file_path_key UNIQUE (skill_version_id, path),
  CONSTRAINT skill_file_path_safe CHECK (path !~ '^/' AND path !~ '(^|/)\.\.(/|$)')
);
CREATE UNIQUE INDEX skill_file_one_entry
  ON skill_file (skill_version_id) WHERE is_entry;

-- ============================================================================
-- 5. MCP SERVERS
-- ============================================================================
-- Workspace-level catalog; agents attach servers per agent-version with an
-- optional tool allowlist. Provider-specific shape lives in config jsonb;
-- secret material is referenced by id ({"$secret": "<uuid>"}) and resolved
-- server-side at sandbox provisioning — raw tokens never reach the DB row
-- or the agent's context.

CREATE TABLE mcp_server (
  id            uuid PRIMARY KEY DEFAULT uuidv7(),
  workspace_id  uuid NOT NULL REFERENCES workspace(id) ON DELETE CASCADE,
  name          text NOT NULL,                 -- key used in mcpServers maps: 'github'
  display_name  text NOT NULL DEFAULT '',
  description   text NOT NULL DEFAULT '',
  transport     text NOT NULL,
  -- stdio: {"command": "npx", "args": ["-y","@x/server"], "env": {"TOKEN": {"$secret": "<uuid>"}}}
  -- http/sse: {"url": "https://mcp.example.com/mcp", "headers": {"Authorization": {"$secret": "<uuid>"}}}
  config        jsonb NOT NULL DEFAULT '{}'::jsonb,
  auth_type     text NOT NULL DEFAULT 'none',
  enabled       boolean NOT NULL DEFAULT true,
  created_by    uuid REFERENCES user_account(id) ON DELETE SET NULL,
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT mcp_server_name_key UNIQUE (workspace_id, name),
  CONSTRAINT mcp_server_transport_check CHECK (transport IN ('stdio','http','sse')),
  CONSTRAINT mcp_server_auth_check CHECK (auth_type IN ('none','bearer','oauth','custom'))
);

-- ============================================================================
-- 6. AGENT DEFINITIONS — versioned, immutable versions
-- ============================================================================
-- agent = identity + head pointer; agent_version = the full immutable config
-- (Claude Managed Agents model). Sessions pin a version, so monitoring can
-- always show exactly what config produced a given transcript, and rollout /
-- rollback is a pointer update.

CREATE TABLE agent (
  id               uuid PRIMARY KEY DEFAULT uuidv7(),
  workspace_id     uuid NOT NULL REFERENCES workspace(id) ON DELETE CASCADE,
  slug             text NOT NULL,
  display_name     text NOT NULL,
  description      text NOT NULL DEFAULT '',
  avatar_url       text,
  current_version  integer NOT NULL DEFAULT 0,     -- head pointer; 0 = no version yet
  archived_at      timestamptz,
  created_by       uuid REFERENCES user_account(id) ON DELETE SET NULL,
  created_at       timestamptz NOT NULL DEFAULT now(),
  updated_at       timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT agent_slug_key UNIQUE (workspace_id, slug),
  CONSTRAINT agent_slug_format CHECK (slug ~ '^[a-z0-9]([a-z0-9-]*[a-z0-9])?$')
);
CREATE INDEX idx_agent_workspace ON agent (workspace_id) WHERE archived_at IS NULL;
CREATE INDEX idx_agent_name_trgm ON agent USING gin (lower(display_name) gin_trgm_ops);

CREATE TABLE agent_version (
  id               uuid PRIMARY KEY DEFAULT uuidv7(),
  agent_id         uuid NOT NULL REFERENCES agent(id) ON DELETE CASCADE,
  version          integer NOT NULL,
  provider_code    text NOT NULL REFERENCES agent_provider(code),
  model            text,                            -- NULL => provider default
  thinking_level   text,                            -- provider-specific ('high', 'medium', ...)
  system_prompt    text NOT NULL DEFAULT '',
  -- Coarse mode, provider-interpreted:
  --   claude_code: default | acceptEdits | plan | bypassPermissions
  --   codex:       read-only | workspace-write | danger-full-access
  permission_mode  text NOT NULL DEFAULT 'default',
  -- Fine-grained rules, Claude-Code-settings shaped where applicable:
  --   {"allow": ["Read","Bash(npm test:*)"], "ask": ["Bash(git push:*)"], "deny": ["WebFetch"]}
  permissions      jsonb NOT NULL DEFAULT '{}'::jsonb,
  -- Lifecycle hooks, provider-shaped. Claude Code example:
  --   {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "./guard.sh", "timeout": 30}]}]}
  hooks            jsonb NOT NULL DEFAULT '{}'::jsonb,
  env              jsonb NOT NULL DEFAULT '{}'::jsonb,  -- non-secret env; secrets go via environment_secret
  provider_config  jsonb NOT NULL DEFAULT '{}'::jsonb,  -- extra CLI flags etc., validated against agent_provider.config_schema
  max_turns        integer,
  max_budget_usd   numeric(12,4),
  created_by       uuid REFERENCES user_account(id) ON DELETE SET NULL,
  created_at       timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT agent_version_key UNIQUE (agent_id, version),
  CONSTRAINT agent_version_positive CHECK (version >= 1)
);

-- Skills attached to an agent version, pinned to a concrete skill version
-- (resolved from "latest" at agent-version creation, like Managed Agents
-- pins roster agents). Guarantees reproducibility.
CREATE TABLE agent_version_skill (
  agent_version_id  uuid NOT NULL REFERENCES agent_version(id) ON DELETE CASCADE,
  skill_id          uuid NOT NULL REFERENCES skill(id) ON DELETE RESTRICT,
  skill_version_id  uuid NOT NULL REFERENCES skill_version(id) ON DELETE RESTRICT,
  PRIMARY KEY (agent_version_id, skill_id)
);
CREATE INDEX idx_avs_skill ON agent_version_skill (skill_id);

CREATE TABLE agent_version_mcp_server (
  agent_version_id  uuid NOT NULL REFERENCES agent_version(id) ON DELETE CASCADE,
  mcp_server_id     uuid NOT NULL REFERENCES mcp_server(id) ON DELETE RESTRICT,
  tool_allowlist    text[],                    -- NULL = all tools
  enabled           boolean NOT NULL DEFAULT true,
  PRIMARY KEY (agent_version_id, mcp_server_id)
);
CREATE INDEX idx_avm_server ON agent_version_mcp_server (mcp_server_id);

-- ============================================================================
-- 7. ENVIRONMENTS & SANDBOXES (Sandcastle on ECS)
-- ============================================================================
-- environment = reusable blueprint ("what kind of box"); sandbox = one
-- disposable ECS task ("this box, right now"). Same template/instance split
-- E2B, Daytona, sandbox0 and k8s agent-sandbox all converged on.

CREATE TABLE environment (
  id                    uuid PRIMARY KEY DEFAULT uuidv7(),
  workspace_id          uuid NOT NULL REFERENCES workspace(id) ON DELETE CASCADE,
  name                  text NOT NULL,
  description           text NOT NULL DEFAULT '',
  image_uri             text NOT NULL,             -- ECR image with agent CLIs baked in
  cpu                   integer NOT NULL DEFAULT 1024,   -- ECS CPU units
  memory_mib            integer NOT NULL DEFAULT 4096,
  ephemeral_storage_gib integer NOT NULL DEFAULT 21,
  network_policy        jsonb NOT NULL DEFAULT '{}'::jsonb, -- {"egress": "allowlist", "allowed_domains": [...]}
  setup_script          text NOT NULL DEFAULT '',  -- runs at provision (clone repo, install deps)
  env                   jsonb NOT NULL DEFAULT '{}'::jsonb,
  idle_timeout_seconds  integer NOT NULL DEFAULT 900,
  max_lifetime_seconds  integer NOT NULL DEFAULT 14400,
  warm_pool_size        integer NOT NULL DEFAULT 0, -- pre-provisioned tasks to hide cold starts
  enabled               boolean NOT NULL DEFAULT true,
  created_by            uuid REFERENCES user_account(id) ON DELETE SET NULL,
  created_at            timestamptz NOT NULL DEFAULT now(),
  updated_at            timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT environment_name_key UNIQUE (workspace_id, name)
);

CREATE TABLE environment_secret (
  environment_id  uuid NOT NULL REFERENCES environment(id) ON DELETE CASCADE,
  secret_id       uuid NOT NULL REFERENCES secret(id) ON DELETE CASCADE,
  env_var_name    text NOT NULL,
  PRIMARY KEY (environment_id, secret_id),
  CONSTRAINT environment_secret_var_key UNIQUE (environment_id, env_var_name),
  CONSTRAINT environment_secret_var_format CHECK (env_var_name ~ '^[A-Za-z_][A-Za-z0-9_]*$')
);

-- One row per ECS task lifetime. Sandboxes are cattle: a session can span
-- multiple sandboxes (crash -> reprovision -> resume via harness_session_id).
CREATE TABLE sandbox (
  id                   uuid PRIMARY KEY DEFAULT uuidv7(),
  workspace_id         uuid NOT NULL REFERENCES workspace(id) ON DELETE CASCADE,
  environment_id       uuid NOT NULL REFERENCES environment(id) ON DELETE RESTRICT,
  session_id           uuid,                       -- FK added after session table
  status               text NOT NULL DEFAULT 'pending',
  -- ECS coordinates
  ecs_cluster_arn      text,
  ecs_task_arn         text,
  ecs_task_definition  text,
  container_ip         inet,
  agent_port           integer,
  connect_info         jsonb NOT NULL DEFAULT '{}'::jsonb, -- SSM target, websocket url, etc.
  -- lifecycle
  provisioned_at       timestamptz,
  ready_at             timestamptz,
  last_heartbeat_at    timestamptz,
  idle_expires_at      timestamptz,                -- moved forward on activity; sweeper kills past-due
  hard_expires_at      timestamptz,                -- absolute max lifetime
  terminated_at        timestamptz,
  termination_reason   text,
  snapshot_uri         text,                       -- S3 workspace snapshot for pause/resume
  stats                jsonb NOT NULL DEFAULT '{}'::jsonb, -- cpu/mem samples, disk usage
  created_at           timestamptz NOT NULL DEFAULT now(),
  updated_at           timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT sandbox_status_check CHECK (status IN
    ('pending','provisioning','ready','running','idle','paused','draining','terminated','failed')),
  CONSTRAINT sandbox_task_arn_key UNIQUE (ecs_task_arn)
);
CREATE INDEX idx_sandbox_active   ON sandbox (workspace_id, status)
  WHERE status NOT IN ('terminated','failed');
CREATE INDEX idx_sandbox_sweeper  ON sandbox (idle_expires_at)
  WHERE status IN ('ready','running','idle');
CREATE INDEX idx_sandbox_heartbeat ON sandbox (last_heartbeat_at)
  WHERE status IN ('ready','running','idle');
CREATE INDEX idx_sandbox_session  ON sandbox (session_id);

-- ============================================================================
-- 8. SESSIONS — the stateful heart of the system
-- ============================================================================
-- A session pins an agent_version + environment, owns an append-only event
-- log, and points at its *current* sandbox. Interrupt/resume are status
-- transitions + jobs, never data mutations.

CREATE TABLE session (
  id                  uuid PRIMARY KEY DEFAULT uuidv7(),
  workspace_id        uuid NOT NULL REFERENCES workspace(id) ON DELETE CASCADE,
  agent_id            uuid NOT NULL REFERENCES agent(id) ON DELETE RESTRICT,
  agent_version_id    uuid NOT NULL REFERENCES agent_version(id) ON DELETE RESTRICT,
  environment_id      uuid NOT NULL REFERENCES environment(id) ON DELETE RESTRICT,
  sandbox_id          uuid REFERENCES sandbox(id) ON DELETE SET NULL,  -- current sandbox
  created_by          uuid REFERENCES user_account(id) ON DELETE SET NULL,
  title               text NOT NULL DEFAULT '',
  status              text NOT NULL DEFAULT 'created',
  status_reason       text,
  -- Provider-native session id (e.g. Claude Code session UUID) — the key that
  -- makes resume work across sandbox replacements for resumable providers.
  harness_session_id  text,
  work_dir            text,
  git                 jsonb NOT NULL DEFAULT '{}'::jsonb, -- {"repo_url":..., "branch":..., "base_branch":...}
  -- Session-local config overrides (Managed Agents overrides form); merged
  -- over agent_version at dispatch. Does NOT mutate the agent.
  overrides           jsonb NOT NULL DEFAULT '{}'::jsonb,
  last_event_seq      bigint NOT NULL DEFAULT 0,   -- monotonic event counter (allocator)
  -- Cached usage totals (source of truth = usage_record; kept for list views)
  input_tokens        bigint NOT NULL DEFAULT 0,
  output_tokens       bigint NOT NULL DEFAULT 0,
  cache_read_tokens   bigint NOT NULL DEFAULT 0,
  cache_write_tokens  bigint NOT NULL DEFAULT 0,
  total_cost_usd      numeric(14,6) NOT NULL DEFAULT 0,
  started_at          timestamptz,
  last_activity_at    timestamptz,
  ended_at            timestamptz,
  archived_at         timestamptz,
  pinned_at           timestamptz,
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT session_status_check CHECK (status IN
    ('created','provisioning','queued','running','awaiting_input','paused',
     'interrupted','completed','failed','archived'))
);
ALTER TABLE sandbox
  ADD CONSTRAINT sandbox_session_fk FOREIGN KEY (session_id)
  REFERENCES session(id) ON DELETE SET NULL;

CREATE INDEX idx_session_workspace_recent ON session (workspace_id, last_activity_at DESC NULLS LAST);
CREATE INDEX idx_session_agent    ON session (agent_id, created_at DESC);
CREATE INDEX idx_session_creator  ON session (created_by, workspace_id) WHERE archived_at IS NULL;
CREATE INDEX idx_session_active   ON session (workspace_id, status)
  WHERE status IN ('provisioning','queued','running','awaiting_input','interrupted');
CREATE INDEX idx_session_title_trgm ON session USING gin (lower(title) gin_trgm_ops);

-- ----------------------------------------------------------------------------
-- session_event: append-only, insert-only, partitioned by month.
-- {domain}.{action} event types (session.status_changed, user.message,
-- agent.message, tool.call, tool.result, span.model_request_start, ...).
-- The transcript is derived from this log; nothing here is ever UPDATEd.
--
-- Per-session ordering: seq is allocated via
--   UPDATE session SET last_event_seq = last_event_seq + 1 ... RETURNING
-- in the same transaction as the INSERT, which guarantees (session_id, seq)
-- uniqueness; created_at appears in the PK only to satisfy partitioning.
-- ----------------------------------------------------------------------------
CREATE TABLE session_event (
  session_id  uuid NOT NULL REFERENCES session(id) ON DELETE CASCADE,
  seq         bigint NOT NULL,
  id          uuid NOT NULL DEFAULT uuidv7(),
  type        text NOT NULL,                  -- 'agent.message', 'tool.call', ...
  actor       text NOT NULL DEFAULT 'system',
  payload     jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (session_id, seq, created_at),
  CONSTRAINT session_event_actor_check CHECK (actor IN ('user','agent','system','tool'))
) PARTITION BY RANGE (created_at);

CREATE INDEX idx_session_event_type ON session_event (session_id, type);
CREATE INDEX idx_session_event_brin ON session_event USING brin (created_at);

-- Bootstrap partitions + default catch-all. In production hand these to
-- pg_partman (monthly premake=3, retention as needed).
CREATE TABLE session_event_default PARTITION OF session_event DEFAULT;
CREATE TABLE session_event_2026_07 PARTITION OF session_event
  FOR VALUES FROM ('2026-07-01') TO ('2026-08-01');
CREATE TABLE session_event_2026_08 PARTITION OF session_event
  FOR VALUES FROM ('2026-08-01') TO ('2026-09-01');

-- Realtime fan-out: API nodes LISTEN 'session_events' and forward to
-- WebSocket/SSE subscribers. Payload is a pointer, not the data (8KB limit).
CREATE OR REPLACE FUNCTION notify_session_event() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_notify('session_events',
    json_build_object('session_id', NEW.session_id, 'seq', NEW.seq, 'type', NEW.type)::text);
  RETURN NEW;
END $$;
CREATE TRIGGER trg_session_event_notify
  AFTER INSERT ON session_event
  FOR EACH ROW EXECUTE FUNCTION notify_session_event();

-- ----------------------------------------------------------------------------
-- approval_request: interactive permission gates ("ask" rules) surfaced in
-- the monitoring UI. The runner blocks on pending rows for its session.
-- ----------------------------------------------------------------------------
CREATE TABLE approval_request (
  id             uuid PRIMARY KEY DEFAULT uuidv7(),
  workspace_id   uuid NOT NULL REFERENCES workspace(id) ON DELETE CASCADE,
  session_id     uuid NOT NULL REFERENCES session(id) ON DELETE CASCADE,
  event_seq      bigint,                       -- session_event that raised it
  tool_name      text NOT NULL,
  request        jsonb NOT NULL DEFAULT '{}'::jsonb,  -- tool input being approved
  status         text NOT NULL DEFAULT 'pending',
  requested_at   timestamptz NOT NULL DEFAULT now(),
  expires_at     timestamptz,
  decided_by     uuid REFERENCES user_account(id) ON DELETE SET NULL,
  decided_at     timestamptz,
  decision_note  text,
  CONSTRAINT approval_request_status_check CHECK (status IN ('pending','approved','denied','expired'))
);
CREATE INDEX idx_approval_pending ON approval_request (workspace_id, requested_at)
  WHERE status = 'pending';
CREATE INDEX idx_approval_session ON approval_request (session_id);

-- ============================================================================
-- 9. JOB QUEUE — Postgres-as-queue (control plane work)
-- ============================================================================
-- One durable queue for everything the control plane must do asynchronously:
-- provision_sandbox, dispatch_prompt, interrupt_session, resume_session,
-- terminate_sandbox, snapshot_sandbox, rollup_usage, ...
--
-- Claim (worker):
--   WITH picked AS (
--     SELECT id FROM job
--     WHERE status = 'queued' AND fire_at <= now()
--     ORDER BY priority DESC, created_at
--     LIMIT $n FOR UPDATE SKIP LOCKED)
--   UPDATE job j SET status='leased', leased_by=$worker,
--          lease_expires_at = now() + interval '60 seconds', attempt = attempt + 1
--   FROM picked WHERE j.id = picked.id RETURNING j.*;
--
-- Reclaim (sweeper): leased/running rows whose lease_expires_at < now() go
-- back to 'queued' (attempt < max_attempts) or 'failed'. Workers extend the
-- lease while making progress — multica's exact lease/CAS discipline.
-- ============================================================================
CREATE TABLE job (
  id                uuid PRIMARY KEY DEFAULT uuidv7(),
  workspace_id      uuid REFERENCES workspace(id) ON DELETE CASCADE,
  kind              text NOT NULL,
  session_id        uuid REFERENCES session(id) ON DELETE CASCADE,
  sandbox_id        uuid REFERENCES sandbox(id) ON DELETE CASCADE,
  status            text NOT NULL DEFAULT 'queued',
  priority          integer NOT NULL DEFAULT 0,
  attempt           integer NOT NULL DEFAULT 0,
  max_attempts      integer NOT NULL DEFAULT 3,
  fire_at           timestamptz NOT NULL DEFAULT now(),  -- supports scheduled/deferred work
  lease_expires_at  timestamptz,
  leased_by         text,                       -- worker instance id
  dedupe_key        text,
  payload           jsonb NOT NULL DEFAULT '{}'::jsonb,
  result            jsonb,
  last_error        text,
  created_at        timestamptz NOT NULL DEFAULT now(),
  started_at        timestamptz,
  finished_at       timestamptz,
  updated_at        timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT job_status_check CHECK (status IN
    ('queued','leased','running','completed','failed','cancelled'))
);
-- Hot-path claim index: tiny, only queued rows.
CREATE INDEX idx_job_claim ON job (priority DESC, fire_at, created_at) WHERE status = 'queued';
-- Lease sweep index.
CREATE INDEX idx_job_lease_sweep ON job (lease_expires_at) WHERE status IN ('leased','running');
-- At most one active job of a kind per dedupe key (e.g. one pending
-- dispatch per session), enforced by the DB, not the app.
CREATE UNIQUE INDEX job_dedupe_active ON job (kind, dedupe_key)
  WHERE dedupe_key IS NOT NULL AND status IN ('queued','leased','running');
CREATE INDEX idx_job_session ON job (session_id) WHERE session_id IS NOT NULL;

-- ============================================================================
-- 10. USAGE METERING & ROLLUPS
-- ============================================================================
-- Granular rows keyed (session, job, provider, model) with upsert-accumulate;
-- hourly rollup keeps dashboards O(1). Multica's task_usage pattern.

CREATE TABLE usage_record (
  id                  uuid PRIMARY KEY DEFAULT uuidv7(),
  workspace_id        uuid NOT NULL REFERENCES workspace(id) ON DELETE CASCADE,
  session_id          uuid NOT NULL REFERENCES session(id) ON DELETE CASCADE,
  agent_id            uuid REFERENCES agent(id) ON DELETE SET NULL,
  job_id              uuid REFERENCES job(id) ON DELETE SET NULL,
  provider            text NOT NULL DEFAULT '',
  model               text NOT NULL,
  input_tokens        bigint NOT NULL DEFAULT 0,
  output_tokens       bigint NOT NULL DEFAULT 0,
  cache_read_tokens   bigint NOT NULL DEFAULT 0,
  cache_write_tokens  bigint NOT NULL DEFAULT 0,
  cost_usd            numeric(14,6) NOT NULL DEFAULT 0,
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT usage_record_key UNIQUE NULLS NOT DISTINCT (session_id, job_id, provider, model)
);
CREATE INDEX idx_usage_record_ws_time ON usage_record (workspace_id, created_at);
CREATE INDEX idx_usage_record_updated ON usage_record (updated_at);  -- incremental rollup cursor

CREATE TABLE usage_hourly (
  bucket              timestamptz NOT NULL,    -- date_trunc('hour', ...)
  workspace_id        uuid NOT NULL,
  agent_id            uuid,
  model               text NOT NULL,
  input_tokens        bigint NOT NULL DEFAULT 0,
  output_tokens       bigint NOT NULL DEFAULT 0,
  cache_read_tokens   bigint NOT NULL DEFAULT 0,
  cache_write_tokens  bigint NOT NULL DEFAULT 0,
  cost_usd            numeric(14,6) NOT NULL DEFAULT 0,
  session_count       integer NOT NULL DEFAULT 0,
  PRIMARY KEY (bucket, workspace_id, agent_id, model)
);

-- Recompute the trailing window (idempotent; schedule with pg_cron):
--   SELECT cron.schedule('rollup-usage', '*/5 * * * *', $$SELECT rollup_usage_hourly(interval '2 hours')$$);
CREATE OR REPLACE FUNCTION rollup_usage_hourly(lookback interval) RETURNS void
LANGUAGE sql AS $$
  INSERT INTO usage_hourly
    (bucket, workspace_id, agent_id, model, input_tokens, output_tokens,
     cache_read_tokens, cache_write_tokens, cost_usd, session_count)
  SELECT date_trunc('hour', ur.updated_at),
         ur.workspace_id,
         COALESCE(ur.agent_id, '00000000-0000-0000-0000-000000000000'::uuid),
         ur.model,
         sum(ur.input_tokens), sum(ur.output_tokens),
         sum(ur.cache_read_tokens), sum(ur.cache_write_tokens),
         sum(ur.cost_usd), count(DISTINCT ur.session_id)
  FROM usage_record ur
  WHERE ur.updated_at >= date_trunc('hour', now() - lookback)
  GROUP BY 1, 2, 3, 4
  ON CONFLICT (bucket, workspace_id, agent_id, model) DO UPDATE SET
    input_tokens = EXCLUDED.input_tokens,
    output_tokens = EXCLUDED.output_tokens,
    cache_read_tokens = EXCLUDED.cache_read_tokens,
    cache_write_tokens = EXCLUDED.cache_write_tokens,
    cost_usd = EXCLUDED.cost_usd,
    session_count = EXCLUDED.session_count;
$$;

-- ============================================================================
-- 11. AUDIT LOG — who did what, partitioned like session_event
-- ============================================================================
CREATE TABLE audit_log (
  id           uuid NOT NULL DEFAULT uuidv7(),
  workspace_id uuid NOT NULL,
  actor_type   text NOT NULL,
  actor_id     uuid,
  action       text NOT NULL,                 -- 'agent.version_created', 'session.interrupted', ...
  target_type  text,
  target_id    uuid,
  metadata     jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (id, created_at),
  CONSTRAINT audit_actor_check CHECK (actor_type IN ('user','agent','system','api_key'))
) PARTITION BY RANGE (created_at);
CREATE INDEX idx_audit_ws_time ON audit_log (workspace_id, created_at DESC);
CREATE TABLE audit_log_default PARTITION OF audit_log DEFAULT;
CREATE TABLE audit_log_2026_07 PARTITION OF audit_log
  FOR VALUES FROM ('2026-07-01') TO ('2026-08-01');

-- ============================================================================
-- 12. updated_at triggers (mutable tables only — never the append-only ones)
-- ============================================================================
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'agent_provider','user_account','workspace','secret','skill','mcp_server',
    'agent','environment','sandbox','session','job','usage_record'
  ] LOOP
    EXECUTE format(
      'CREATE TRIGGER trg_%I_updated_at BEFORE UPDATE ON %I
       FOR EACH ROW EXECUTE FUNCTION set_updated_at()', t, t);
  END LOOP;
END $$;

-- ============================================================================
-- 13. MONITORING CONVENIENCE VIEW
-- ============================================================================
CREATE VIEW v_active_sessions AS
SELECT s.id, s.workspace_id, s.title, s.status, s.status_reason,
       a.slug AS agent_slug, av.provider_code, av.model,
       sb.status AS sandbox_status, sb.last_heartbeat_at,
       s.last_event_seq, s.last_activity_at, s.started_at,
       s.input_tokens + s.output_tokens AS total_tokens, s.total_cost_usd
FROM session s
JOIN agent a           ON a.id = s.agent_id
JOIN agent_version av  ON av.id = s.agent_version_id
LEFT JOIN sandbox sb   ON sb.id = s.sandbox_id
WHERE s.status IN ('provisioning','queued','running','awaiting_input','interrupted','paused');

COMMIT;

-- ============================================================================
-- OPTIONAL: Row-Level Security (defense-in-depth for multi-tenant reads).
-- With a single trusted backend, app-enforced workspace_id scoping is fine;
-- enable RLS if other consumers (analytics, per-tenant read paths) appear:
--
--   ALTER TABLE session ENABLE ROW LEVEL SECURITY;
--   CREATE POLICY session_tenant ON session
--     USING (workspace_id = current_setting('app.workspace_id')::uuid);
-- ============================================================================
