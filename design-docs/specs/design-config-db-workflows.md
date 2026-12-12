# Config-Only Runtime Paths and Database-Only Compact-JSON Workflow Registry (D39)

This specification defines **binding decision D39** ([decisions.md](decisions.md)): establishing a single configuration file (`~/.config/noko/config.toml`) resolved strictly at the composition root as the sole source of truth for storage and runtime paths, removing all per-command runtime path override CLI flags and ad-hoc path environment variables, moving all workflow definitions exclusively into the SQLite database as validated compact/minified JSON, providing full DB-backed workflow CLI commands and atomic package-to-DB workflow sync, and proving the governing invariants in Lean 4 under `formal/NokoSpec/`.

---

## 1. Overview and Binding Invariants

Under `D25` (clean-break precedence over legacy `riela` surfaces), `D39` eliminates configuration drift, split user-config files, CLI flag path-override sprawl, ad-hoc environment variable overrides, and loose filesystem workflow scanning.

### 1.1 Core Invariants

1. **Single configuration file source of truth**: Every storage and runtime path (`database`, `artifact_root`, `event_root`, `web_auth_root`, `plugin.catalog.url`, `tools.git_executable`, `tools.voice_helper_path`, and `sandbox.default_container`) is configured **exclusively** in one user configuration file (`~/.config/noko/config.toml`), resolved strictly at the composition root (`src/composition/env.rs`).
2. **Zero per-command runtime path override CLI flags**: `--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, and `--runtime-environment-file` are removed across all `noko` CLI commands (and rejected with exit code `2`). `--from-registry` is removed because all runtime workflow resolution is unambiguously DB-backed.
3. **Zero ad-hoc path environment variable overrides**: `NOKO_WEB_AUTH_ROOT`, `NOKO_PLUGIN_REGISTRY_URL`, `NOKO_GIT_EXECUTABLE` (and legacy `RIELA_GIT_EXECUTABLE`), `NOKO_VOICE_HELPER_PATH`, `NOKO_DEFAULT_CONTAINER_PROFILE`, `NOKO_DEFAULT_CONTAINER_RUNTIME`, and `NOKO_DEFAULT_CONTAINER_IMAGE` are removed from all production code.
4. **Database-only workflow storage & scoped visibility**: All executed workflows live exclusively in SQLite (`main.workflows` for durable workflows; `temp.ephemeral_workflows` on the same SQLite connection for explicit direct directory/archive `package run`/`temp-run`). Runtime execution performs **zero** filesystem workflow-directory discovery (no `.noko/workflows`, no `~/.noko/nokoapp/workflows/temporary-workflows`, no `~/.noko/nokoapp/workflows/editable`, no path-vs-name heuristics), and project-scoped package workflows resolve ONLY within their authorized project.
5. **Strict compact/minified JSON at rest; formatted on display**: Every workflow definition and materialized node-payload map persisted in SQLite is serialized via `serde_json::to_string` (zero insignificant whitespace outside string literals). `noko workflow show <id>` pretty-prints via `serde_json::to_string_pretty` by default and outputs stored compact JSON verbatim with `--compact`.
6. **Atomic semantic validation gate (`DefaultValidator::validate_with_payloads`)**: Every DB write (`workflow register`, `workflow import`, `workflow update`, retained `workflow definition`/history publications, `package install`/`update`/`ci`/`checkout`/`sync`, and temporary SQLite admission for `package run`/`temp-run`) materializes bundles, validates syntax and full workflow + payload semantics via `noko_workflow::validate::DefaultValidator::validate_with_payloads` under a trusted `ValidationContext`, and rejects invalid inputs atomically before commit.

---

## 2. Single Configuration File Architecture (`~/.config/noko/config.toml`)

### 2.1 Composition-Root Two-Stage Capture (`ConfigLocation` vs. `ConfigAdmission`)

Config path resolution occurs **strictly once** inside `src/composition/env.rs`, never in library or domain crates (enforced by `noko-archtest`). To keep `noko config validate`, `noko config path`, and `noko config init --force` reachable even when `config.toml` has malformed TOML or inadmissible permissions—while keeping all operational commands strictly fail-closed—composition capture splits into two explicit stages:

- **Stage A — Locator & Environment Capture (`capture_base()`)**:
  ```text
  Inputs: XDG_CONFIG_HOME (Option<String>), HOME (Option<String>)

  1. If XDG_CONFIG_HOME is Some(xdg) and !xdg.is_empty():
       - Validate is_valid_abs_path(xdg) (absolute, non-empty, no NUL, no `..` component).
       - If invalid -> FAIL CLOSED (CaptureError::InvalidConfigHome, exit code 2).
         Never silently fall back to HOME when XDG_CONFIG_HOME is malformed.
       - Return ConfigLocation { path: PathBuf::from(xdg).join("noko/config.toml"), source: Xdg }.
  2. Else (XDG_CONFIG_HOME is None or empty):
       - Require HOME to be Some(home) and is_valid_abs_path(home).
       - If missing or invalid -> FAIL CLOSED (CaptureError::Home, exit code 2).
       - Return ConfigLocation { path: PathBuf::from(home).join(".config/noko/config.toml"), source: Home }.
  ```
  A Stage A failure aborts dispatch in `src/cli/mod.rs` with **exit code `2`** for **every** command (including `noko config *`), because no valid configuration path can be determined.

- **Stage B — File Admission & Validation (`admit_config(&location, &home)`)**:
  Evaluates `location.path` and stores one of three states on `Composition.config_admission`:
  1. `ConfigAdmission::AbsentDefaults(ResolvedConfig)` — file does not exist; deterministic defaults anchored to `$HOME/.noko/nokoapp` (and `$HOME/.noko/web-auth` for passkeys) apply without creating files.
  2. `ConfigAdmission::Valid(ResolvedConfig)` — file exists, passes `noko_fsafe::read_private` (`OwnerCheck { want_dir: false, require_single_link: true, allowed_perm: Some(0o600) }`, parent dir `0700` owned by current EUID), parses valid UTF-8 TOML with zero unknown keys in D39-owned tables, and satisfies every path/URL/container invariant in §2.4.
  3. `ConfigAdmission::Invalid(ConfigLoadError)` — structured admission/validation failure (`kind`: `InsecurePermissions | SymlinkOrHardlink | Unreadable | InvalidUtf8 | TomlSyntax | UnknownField | InvalidPath | InvalidUrl | InvalidDefaultContainer`, `path`, `message`).

### 2.2 Precedence, Exit Codes, and Legacy User-Config Consolidation

| Command Class | Stage A Failure (bad `XDG_CONFIG_HOME` / missing `HOME`) | Stage B `AbsentDefaults` or `Valid` | Stage B `Invalid(err)` |
|---|---|---|---|
| All operational commands (everything except `noko config *`) | Abort in `src/cli/mod.rs`, stderr diagnostic, **exit `2`** | Execute with `ResolvedConfig` | Abort before execution (`composition.runtime_config()?`), stderr diagnostic, **exit `2`** (never loads invalid config as runtime settings) |
| `noko config path` | **exit `2`** | Prints path/source/exists (`text`/`json`), **exit `0`** | Prints path/source/`exists: true` (`text`/`json`), **exit `0`** |
| `noko config validate` | **exit `2`** | Prints valid result (`text`/`json`), **exit `0`** | Prints structured error diagnostics (`text` or `{"valid":false,"path":...,"source":...,"exists":true,"errors":[...]}`), **exit `1`** |
| `noko config show` | **exit `2`** | Prints raw TOML or `--effective` resolved config (`toml`/`json`), **exit `0`** | Fails closed with diagnostic (never renders invalid file as effective settings), **exit `1`** |
| `noko config init` | **exit `2`** | Absent: creates `0700`/`0600` template, **exit `0`**. Present without `--force`: refuses overwrite, **exit `1`**. Present regular file with `--force`: atomic replace (`0600`), **exit `0`**. | Without `--force`: refuses overwrite, **exit `1`**. With `--force`: if target is an owner-owned single-link regular file under a safe owner-controlled parent (e.g. malformed TOML, unknown field, invalid path/URL/container, or loose regular-file perms like `0644`), atomically replaces it via `noko_fsafe::write_private` (`0600`), **exit `0`**. If target or parent is an **inadmissible path** (symlink leaf, directory/special file, multi-hardlink, wrong owner, or symlink/unsafe parent where `write_private`/`walk_private` returns `FsafeError::Symlink`/`NotRegular`/ownership error), **refuses replacement**, leaves symlink and target untouched, emits structured refusal diagnostic (`text`/`json`), **exit `1`**. |
| `noko config set <key> <value>` | **exit `2`** | Validates key (unknown key -> **exit `2`**) and full resulting config in memory, writes atomically (`0600`), **exit `0`**. | Refuses blind mutation of corrupt/insecure file (directs to `config validate` or `config init --force`), **exit `1`**. |

- **Consolidation of legacy `~/.noko/config.toml`**: All existing user-scope config readers across `src/composition/{apple,media,serve,events,plugin,grants,events_dispatch/persona_grants,execution/container}.rs` and `src/commands/plugin/{config,exec}.rs` migrate from `ctx.home.join(".noko/config.toml")` to `ctx.config_location.path`.
- **Project-scope `.noko/config.toml` boundary**: Narrow-only project overlays (`[plugin.exec].denied_commands`, `[sandbox.plugins]`, `[container_storage]` per `D23`/`D24`) remain monotonic restriction overlays ONLY; project `.noko/config.toml` can NEVER set or override `[paths]`, `[plugin.catalog]`, `[tools]`, or `[sandbox.default_container]`.

### 2.3 `config.toml` Schema

```toml
# Resolved from $XDG_CONFIG_HOME/noko/config.toml or $HOME/.config/noko/config.toml (mode 0600)

[paths]
# All paths MUST be absolute, contain no `..` components, and contain no NUL bytes.
database      = "/Users/alice/.noko/nokoapp/sessions/runtime-message-log.sqlite"
artifact_root = "/Users/alice/.noko/nokoapp/artifacts"
event_root    = "/Users/alice/.noko/nokoapp/events"
web_auth_root = "/Users/alice/.noko/web-auth"

[plugin.catalog]
# Replaces NOKO_PLUGIN_REGISTRY_URL; optional custom catalog trust config (D23)
url         = "https://plugins.example.com/catalog.json"
registry_id = "custom"
keys        = ["ed25519:..."]

[tools]
# Replaces NOKO_GIT_EXECUTABLE / RIELA_GIT_EXECUTABLE and NOKO_VOICE_HELPER_PATH
git_executable    = "/usr/bin/git"
voice_helper_path = "/Applications/NokoVoiceHelper"

[sandbox.default_container]
# Replaces NOKO_DEFAULT_CONTAINER_PROFILE / _RUNTIME / _IMAGE (D22)
profile = "default-dev"          # optional registered container profile name
runtime = "apple-container"      # optional: "apple-container" | "docker" | "podman"
image   = "ghcr.io/org/img:tag"  # optional OCI image reference
```

Existing user-config sections (`[plugin]`, `[plugin.exec]`, `[sandbox.plugins]`, `[sandbox.apple_container]`, `[container_storage]`, `[media.tools]`, `[events]`, `[autonomy]`, `[serve]`, `[approvals]`) coexist in the same single `config.toml` file.

### 2.4 Path Field Validation & Defaults

| Key | Type | Default when omitted | Validation rules |
|---|---|---|---|
| `paths.database` | Absolute file path | `$HOME/.noko/nokoapp/sessions/runtime-message-log.sqlite` | Must be absolute, no `..`/NUL, must have a non-root parent directory and filename, and must NOT point to an existing directory. |
| `paths.artifact_root` | Absolute dir path | `$HOME/.noko/nokoapp/artifacts` | Must be absolute, no `..`/NUL, must not be `/`, must not point to an existing regular file. |
| `paths.event_root` | Absolute dir path | `$HOME/.noko/nokoapp/events` | Must be absolute, no `..`/NUL, must not be `/`, must not point to an existing regular file. |
| `paths.web_auth_root` | Absolute dir path | `$HOME/.noko/web-auth` | Must be absolute, no `..`/NUL, must not be `/`; passed directly to `PasskeyService::from_web_auth_dir` (no double `.noko/web-auth` nesting). |
| `plugin.catalog.url` | URL string | Built-in default catalog URL | Valid non-empty `https://` URL (or loopback `http://` only under explicit test/dev rule matching existing catalog policy). |
| `tools.git_executable` | Absolute file path | `None` (resolve `git` via `PATH`) | When set, must be absolute, no `..`/NUL. |
| `tools.voice_helper_path` | Absolute file path | `None` (bundled macOS helper) | When set, must be absolute, no `..`/NUL. |
| `sandbox.default_container.*` | Typed D22 selector | `None` (use registered `containers.toml` default) | `runtime` in `{apple-container, docker, podman}`; `profile` valid profile name; `image` valid non-whitespace image ref; fail closed on conflict or unavailability (D22). |

### 2.5 Environment Variable Boundary

- **Composition-root config locator only**: `XDG_CONFIG_HOME`, `HOME` (plus `PATH` for default `git` discovery when `tools.git_executable` is unset).
- **Removed operator path-override env vars** (zero production reads, enforced by `noko-archtest`):
  - `NOKO_WEB_AUTH_ROOT`
  - `NOKO_PLUGIN_REGISTRY_URL`
  - `NOKO_GIT_EXECUTABLE` (and `RIELA_GIT_EXECUTABLE`)
  - `NOKO_VOICE_HELPER_PATH`
  - `NOKO_DEFAULT_CONTAINER_PROFILE`
  - `NOKO_DEFAULT_CONTAINER_RUNTIME`
  - `NOKO_DEFAULT_CONTAINER_IMAGE`
- **Retained non-path / child-contract env vars (unchanged)**:
  - Host-injected child process contract exports (`NOKO_BIN_PATH`, `NOKO_SOCKET_PATH`, `NOKO_API_URL`, `NOKO_PLUGIN_*`, `NOKO_ARTIFACT_DIR` exported by host to confined children, `NOKO_WORKFLOW_ID`, `NOKO_WORKFLOW_EXECUTION_ID`, `NOKO_NODE_ID`, `NOKO_NODE_EXEC_ID`, `NOKO_WORKFLOW_INPUT`, `NOKO_WORKFLOW_OUTPUT`, `NOKO_MAILBOX_DIR`).
  - External credentials and non-path service flags (`NOKO_WEB_ORIGIN`, `OPENROUTER_API_KEY`, `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY`, `NOKO_PARITY_*` test-only gates, `NOKO_EVENTS_READ_ONLY`, `NOKO_OTEL_*`).

---

## 3. New `noko config` Command Family

Adds `TopLevel::Config` (`noko config`, registered in `noko-surface` and `src/cli/toplevel.rs`). All five subcommands run immediately after Stage A (`ConfigLocation`) and inspect `ConfigAdmission` directly per the §2.2 contract:

| Subcommand | Flags | Behavior |
|---|---|---|
| `noko config path` | `--output text\|json` | Prints the resolved absolute config file path (`text`: path line; `json`: `{"path": "...", "source": "xdg"\|"home", "exists": true\|false}`). Exit `0` even when file content is invalid; exit `2` only on CLI usage or Stage A locator error. |
| `noko config show` | `--effective`, `--output toml\|json` | Without `--effective`, prints the persisted `config.toml` (or an empty/default notice if absent). With `--effective`, prints the fully resolved effective configuration with defaults filled in. Exit `1` on `ConfigAdmission::Invalid`. |
| `noko config init` | `--force`, `--output text\|json` | Creates parent directory (`0700`) and writes a documented default `config.toml` (`0600`) via atomic `noko_fsafe::write_private`. Fails with exit `1` if the file already exists unless `--force` is given. With `--force`, atomically replaces a recoverable regular file (malformed TOML, invalid settings, or loose mode) under a safe parent (`exit 0`), and **refuses** symlinks, non-regular leaves, or unsafe parents with a structured refusal diagnostic (`exit 1`), leaving symlink and target untouched. |
| `noko config validate` | `--output text\|json` | Reports `ConfigAdmission` result (permissions `0600`, single link, owner match, TOML syntax, unknown fields, path invariants, URL syntax, `[sandbox.default_container]`). Exits `0` on `AbsentDefaults`/`Valid`, `1` with structured diagnostics on `Invalid`, `2` on CLI usage or Stage A locator error. |
| `noko config set <key> <value>` | `--output text\|json` | Sets a single typed dotted key in the allowlisted schema (`paths.database`, `paths.artifact_root`, `paths.event_root`, `paths.web_auth_root`, `plugin.catalog.url`, `tools.git_executable`, `tools.voice_helper_path`, `sandbox.default_container.profile`, `sandbox.default_container.runtime`, `sandbox.default_container.image`), preserves all other existing sections, validates the full resulting config in memory BEFORE atomic `0600` write. Passing `""` clears an optional override key (`tools.*`, `sandbox.default_container.*`, `plugin.catalog.url`). Rejects unknown keys or invalid values with exit `2`; refuses blind mutation of an already-corrupt file with exit `1`. |

---

## 4. Database-Only Compact-JSON Workflow Registry

### 4.1 Parameterized Database File Opener (`noko-store-sqlite`)

Previously, `noko_store_sqlite::schema::open(root: &Path)` hardcoded `runtime-message-log.sqlite` inside a directory `root`. Under D39:

- Add `noko_store_sqlite::schema::open_db_file(db_path: &Path) -> Result<Database, StoreError>`, `open_db_file_strict_read_only(db_path: &Path) -> Result<ReadOnlyDatabase, StoreError>` (non-mutating: zero file/sidecar/lock creation, zero WAL switch, zero migration; returns main DB `(dev, ino)` fingerprint alongside the `ImmutableReadOnly` handle), and `open_existing_gen15_db_file(db_path: &Path, expected_dev_ino: (u64, u64)) -> Result<Database, StoreError>` (strictly no-create, no-migrate writable opener that requires an existing single-link regular DB matching `expected_dev_ino` and `PRAGMA user_version == 15` BEFORE enabling WAL or opening read-write).
- `db_path` splits into `(parent_dir, file_name)`; sidecars are `<file_name>-wal`, `<file_name>-shm`, `<file_name>-journal`; locks remain under `<parent_dir>/.noko/runtime-schema.lock` and `<parent_dir>/.noko/session-locks`.
- All existing security invariants (`0700` parent, `0600` single-linked regular DB file, `O_NOFOLLOW`, `PinnedInspection`, `ExclusiveRootAuthority` discard guard) apply identically to `file_name` and its three sidecars.
- Existing `open(root)` becomes a thin wrapper calling `open_db_file(&root.join("runtime-message-log.sqlite"))`.
- `LocalSessionStore::open(ctx: &Composition)` takes NO optional CLI path parameter; it opens `ctx.runtime_config()?.paths.database` exclusively.

### 4.2 SQLite Schema Migration (Generation `14 -> 15`) and Two-Layer Enforcement

- Update `CURRENT_GENERATION = 15` and `REGISTERED_SOURCES = &[2, 3, 9, 10, 11, 12, 13, 14]` in `crates/core/noko-store-sqlite/src/policy.rs` and `formal/NokoSpec/Core/SessionStore.lean`.
- Migration `14 -> 15` executes inside the existing `BEGIN IMMEDIATE` schema transaction in `crates/core/noko-store-sqlite/src/schema/mod.rs` and creates `workflows` and `package_sync_state` idempotently:

```sql
CREATE TABLE IF NOT EXISTS catalog_authority (
    id           INTEGER PRIMARY KEY CHECK (id = 1),
    authority_id TEXT NOT NULL CHECK (length(authority_id) > 0 AND instr(CAST(authority_id AS BLOB), X'00') = 0),
    created_at   TEXT NOT NULL CHECK (length(created_at) > 0)
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS workflows (
    id                     TEXT PRIMARY KEY NOT NULL
                           CHECK (
                               length(id) > 0
                               AND length(id) <= 128
                               AND length(CAST(id AS BLOB)) = length(id)
                               AND instr(CAST(id AS BLOB), X'00') = 0
                               AND substr(id, 1, 1) GLOB '[A-Za-z0-9]'
                               AND id NOT GLOB '*[^A-Za-z0-9._-]*'
                               AND instr(id, '..') = 0
                           ),
    definition_json        TEXT NOT NULL
                           CHECK (
                               length(definition_json) >= 2
                               AND json_valid(definition_json) = 1
                               AND json_type(definition_json) = 'object'
                           ),
    payloads_json          TEXT NOT NULL DEFAULT '{}'
                           CHECK (
                               length(payloads_json) >= 2
                               AND json_valid(payloads_json) = 1
                               AND json_type(payloads_json) = 'object'
                           ),
    digest                 TEXT NOT NULL
                           CHECK (
                               length(digest) = 64
                               AND length(CAST(digest AS BLOB)) = 64
                               AND digest NOT GLOB '*[^0-9a-f]*'
                           ),
    source_kind            TEXT NOT NULL
                           CHECK (source_kind IN ('user', 'package')),
    source_scope           TEXT
                           CHECK (source_scope IS NULL OR source_scope IN ('user', 'project')),
    source_store_root      TEXT,
    source_package         TEXT,
    source_package_version TEXT,
    active                 INTEGER NOT NULL DEFAULT 1
                           CHECK (active IN (0, 1)),
    revision               INTEGER NOT NULL DEFAULT 1
                           CHECK (revision >= 1),
    created_at             TEXT NOT NULL CHECK (length(created_at) > 0),
    updated_at             TEXT NOT NULL CHECK (length(updated_at) > 0),
    CHECK (
        (source_kind = 'user'
            AND source_scope IS NULL
            AND source_store_root IS NULL
            AND source_package IS NULL
            AND source_package_version IS NULL)
        OR
        (source_kind = 'package'
            AND source_scope IS NOT NULL AND source_scope IN ('user', 'project')
            AND source_store_root IS NOT NULL AND length(source_store_root) > 0 AND substr(source_store_root, 1, 1) = '/' AND instr(CAST(source_store_root AS BLOB), X'00') = 0
            AND source_package IS NOT NULL AND length(source_package) > 0 AND instr(CAST(source_package AS BLOB), X'00') = 0)
    )
) WITHOUT ROWID;

CREATE INDEX IF NOT EXISTS idx_workflows_package_owner
    ON workflows(source_scope, source_store_root, source_package)
    WHERE source_kind = 'package';

CREATE TABLE IF NOT EXISTS workflow_assets (
    workflow_id   TEXT NOT NULL REFERENCES workflows(id) ON DELETE CASCADE,
    revision      INTEGER NOT NULL CHECK (revision >= 1),
    relative_path TEXT NOT NULL
                  CHECK (
                      length(relative_path) > 0
                      AND substr(relative_path, 1, 1) <> '/'
                      AND substr(relative_path, length(relative_path), 1) <> '/'
                      AND instr(relative_path, '//') = 0
                      AND instr(relative_path, char(92)) = 0
                      AND instr(CAST(relative_path AS BLOB), X'00') = 0
                      AND relative_path <> '.'
                      AND relative_path <> '..'
                      AND instr('/' || relative_path || '/', '/./') = 0
                      AND instr('/' || relative_path || '/', '/../') = 0
                  ),
    asset_kind    TEXT NOT NULL CHECK (asset_kind IN ('file', 'dir')),
    is_executable INTEGER NOT NULL DEFAULT 0 CHECK (is_executable IN (0, 1)),
    sha256        TEXT,
    content       BLOB,
    PRIMARY KEY (workflow_id, revision, relative_path),
    CHECK (
        (asset_kind = 'file'
            AND sha256 IS NOT NULL AND length(sha256) = 64 AND length(CAST(sha256 AS BLOB)) = 64 AND sha256 NOT GLOB '*[^0-9a-f]*'
            AND content IS NOT NULL)
        OR
        (asset_kind = 'dir'
            AND is_executable = 0
            AND sha256 IS NULL
            AND content IS NULL)
    )
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS workflow_id_claims (
    workflow_id   TEXT PRIMARY KEY NOT NULL
                  CHECK (
                      length(workflow_id) > 0
                      AND length(workflow_id) <= 128
                      AND length(CAST(workflow_id AS BLOB)) = length(workflow_id)
                      AND instr(CAST(workflow_id AS BLOB), X'00') = 0
                      AND substr(workflow_id, 1, 1) GLOB '[A-Za-z0-9]'
                      AND workflow_id NOT GLOB '*[^A-Za-z0-9._-]*'
                      AND instr(workflow_id, '..') = 0
                  ),
    claim_tx_id   TEXT NOT NULL CHECK (length(claim_tx_id) > 0),
    source_scope  TEXT NOT NULL CHECK (source_scope IN ('user', 'project')),
    store_root    TEXT NOT NULL CHECK (length(store_root) > 0 AND substr(store_root, 1, 1) = '/' AND instr(CAST(store_root AS BLOB), X'00') = 0),
    package_name  TEXT NOT NULL CHECK (length(package_name) > 0 AND instr(CAST(package_name AS BLOB), X'00') = 0),
    created_at    TEXT NOT NULL CHECK (length(created_at) > 0)
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS staged_sync_batches (
    sync_tx_id    TEXT PRIMARY KEY NOT NULL CHECK (length(sync_tx_id) > 0),
    store_scope   TEXT NOT NULL CHECK (store_scope IN ('user', 'project')),
    store_root    TEXT NOT NULL CHECK (length(store_root) > 0 AND substr(store_root, 1, 1) = '/' AND instr(CAST(store_root AS BLOB), X'00') = 0),
    intent_digest TEXT NOT NULL CHECK (length(intent_digest) = 64 AND length(CAST(intent_digest AS BLOB)) = 64 AND intent_digest NOT GLOB '*[^0-9a-f]*'),
    batch_json    TEXT NOT NULL CHECK (length(batch_json) >= 2 AND json_valid(batch_json) = 1 AND json_type(batch_json) = 'object'),
    created_at    TEXT NOT NULL CHECK (length(created_at) > 0)
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS staged_sync_assets (
    sync_tx_id    TEXT NOT NULL REFERENCES staged_sync_batches(sync_tx_id) ON DELETE CASCADE,
    workflow_id   TEXT NOT NULL CHECK (length(workflow_id) > 0),
    relative_path TEXT NOT NULL
                  CHECK (
                      length(relative_path) > 0
                      AND substr(relative_path, 1, 1) <> '/'
                      AND substr(relative_path, length(relative_path), 1) <> '/'
                      AND instr(relative_path, '//') = 0
                      AND instr(relative_path, char(92)) = 0
                      AND instr(CAST(relative_path AS BLOB), X'00') = 0
                      AND relative_path <> '.'
                      AND relative_path <> '..'
                      AND instr('/' || relative_path || '/', '/./') = 0
                      AND instr('/' || relative_path || '/', '/../') = 0
                  ),
    asset_kind    TEXT NOT NULL CHECK (asset_kind IN ('file', 'dir')),
    is_executable INTEGER NOT NULL DEFAULT 0 CHECK (is_executable IN (0, 1)),
    sha256        TEXT,
    content       BLOB,
    PRIMARY KEY (sync_tx_id, workflow_id, relative_path),
    CHECK (
        (asset_kind = 'file'
            AND sha256 IS NOT NULL AND length(sha256) = 64 AND length(CAST(sha256 AS BLOB)) = 64 AND sha256 NOT GLOB '*[^0-9a-f]*'
            AND content IS NOT NULL)
        OR
        (asset_kind = 'dir'
            AND is_executable = 0
            AND sha256 IS NULL
            AND content IS NULL)
    )
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS package_sync_state (
    store_scope        TEXT NOT NULL CHECK (store_scope IN ('user', 'project')),
    store_root         TEXT NOT NULL CHECK (length(store_root) > 0 AND substr(store_root, 1, 1) = '/' AND instr(CAST(store_root AS BLOB), X'00') = 0),
    lock_digest        TEXT NOT NULL CHECK (length(lock_digest) = 64 AND length(CAST(lock_digest AS BLOB)) = 64 AND lock_digest NOT GLOB '*[^0-9a-f]*'),
    last_sync_tx_id    TEXT NOT NULL CHECK (length(last_sync_tx_id) > 0),
    last_intent_digest TEXT NOT NULL CHECK (length(last_intent_digest) = 64 AND length(CAST(last_intent_digest AS BLOB)) = 64 AND last_intent_digest NOT GLOB '*[^0-9a-f]*'),
    synced_at          TEXT NOT NULL CHECK (length(synced_at) > 0),
    PRIMARY KEY (store_scope, store_root)
) WITHOUT ROWID;
```

- **Explicit Two-Layer Invariant Enforcement**:
  1. **SQLite DDL `CHECK` layer** (defense-in-depth at storage engine): initializes one immutable UUIDv4 `catalog_authority.authority_id` per database; rejects `NULL`, empty, embedded-NUL (`instr(CAST(id AS BLOB), X'00') = 0`), non-ASCII (`length(CAST(id AS BLOB)) = length(id)`), or invalid `id` (exact byte-for-byte equivalence with `WorkflowId::new` in `crates/core/noko-workflow/src/model/ids.rs:15-26`); rejects non-JSON or non-object `definition_json` and `payloads_json` via SQLite JSON1 (`json_valid` + `json_type = 'object'`); rejects non-64-char or non-lowercase-hex `digest`; enforces exact `source_kind` + scoped package ownership tuple `(source_scope, source_store_root, source_package)` with explicit `IS NOT NULL` and NUL guards; enforces component-wise traversal rejection (`'.'`, `'..'`, `'/./'`, `'/../'`, leading/trailing `'/'`, `'//'`, backslash, NUL) in `workflow_assets` and `staged_sync_assets` while **allowing legitimate component names containing `..` such as `app..data/input`**, distinguishes `asset_kind IN ('file', 'dir')`, and enforces global primary-key uniqueness on `workflow_id_claims`.
  2. **Rust Repository Write Boundary (`crates/core/noko-store-sqlite/src/workflows.rs` + `noko-workflow`)**: enforces full workflow syntax & semantic validation via `DefaultValidator::validate_with_payloads` under trusted `ValidationContext`, serializes `definition_json` and `payloads_json` strictly via `serde_json::to_string`, verifies `is_compact_json` on both serialized strings before `INSERT`/`UPDATE`, normalizes `workflow_assets.relative_path` (`Component::Normal` only, no backslash/NUL), enforces `workflow_id_claims` uniformly across ALL non-package catalog publishers, and computes `digest = sha256_hex(definition_json || "\0" || payloads_json || "\0" || sorted_assets_manifest)` so any definition, payload, or file/directory asset change updates `digest` and `revision`.

### 4.3 Scoped Ownership Model and Caller Visibility

A single configured SQLite database may be accessed from multiple project directories as well as user scope. Therefore, package ownership is **NEVER** keyed by bare package name alone:

- **Owner Identity**:
  - User-owned workflow: `WorkflowOwner::User` (`source_kind = 'user'`, `source_scope = NULL`, `source_store_root = NULL`, `source_package = NULL`).
  - Package-owned workflow: `WorkflowOwner::Package { scope: CatalogScope (User | Project), store_root: PathBuf, package: String }`, where `store_root` is the canonicalized authorized package store root (`<canonical-home>/.noko` for `User`; `<canonical-project-root>/.noko` for `Project`, matching `src/commands/work/package.rs:567-595`).
- **Same-Owner vs. Cross-Owner Rules**:
  - Updating, stale-row pruning, or removing package `demo` in Project B (`('project', '<B>/.noko', 'demo')`) matches **strictly** rows with `source_kind = 'package' AND source_scope = 'project' AND source_store_root = '<B>/.noko' AND source_package = 'demo'`. It can NEVER modify or delete rows owned by `demo` in Project A (`<A>/.noko`) or in `user` scope (`<home>/.noko`).
  - Because `workflows.id` is `PRIMARY KEY`, two distinct owners (e.g., Project A's `demo` and Project B's `demo`, or `user` and any `package`) CANNOT claim the same workflow ID — the second registration fails closed with `OwnershipConflict` / `PackageWorkflowConflict` without modifying the existing row.
- **Caller Visibility Check** (enforced identically by `noko run`, `call-step`, `workflow-call`, `package run`, `nodeRef`, `extends` parent resolution, `events`, `serve`, `instance`, `session`, `loop`, `graphql`, `drones`, and `workflow list|show|inspect|validate`):
  - Given `caller_project_root = canonicalize(working_dir_or_cwd)` and `requested_scope ∈ {Auto, User, Project}`:
    - `source_kind = 'user'` -> visible under `Auto | User` (always visible regardless of `cwd`).
    - `source_kind = 'package' AND source_scope = 'user'` -> visible under `Auto | User` (independent of `cwd`).
    - `source_kind = 'package' AND source_scope = 'project'` -> visible **ONLY** when `requested_scope ∈ {Auto, Project}` AND `source_store_root == caller_project_root.join(".noko")`.
  - A project-scoped workflow owned by Project A is **invisible** (`UnknownWorkflow`) to any caller operating in Project B.

### 4.4 Unified Authored-to-Executable Bundle Admission & DB Reconstruction

Every route that admits or publishes a workflow definition (`workflow register`, `workflow import`, `workflow update`, `package install`/`update`/`ci`/`checkout`/`sync`, temporary admission for `package run`/`temp-run`, AND all retained `workflow definition` / `workflow restore` / `workflow self-improve` history publications) MUST pass through ONE shared admission pipeline:

```mermaid
flowchart LR
    IN["Input (JSON/YAML/TOML file, bundle dir, pkg entry, or definition edit)"]
    MAT["1. Bounded Materialization (O_NOFOLLOW pinned Root, 16 MiB cap)\nResolve extends, nodeRef, nodeFile, prompt files -> (ResolvedDef, NodePayloads)"]
    CTX["2. Build Trusted ValidationContext (host enabled plugin catalog & actions)"]
    VAL["3. DefaultValidator::validate_with_payloads(ResolvedDef, &NodePayloads, &ctx)"]
    COMP["4. Compact Serialize definition_json & payloads_json (serde_json::to_string) + SHA-256"]
    TX["5. BEGIN IMMEDIATE: Ownership + Revision Check -> Write workflows (+ definition_history)"]
    ERR["Reject Atomically (ROLLBACK / zero writes, exit 1)"]

    IN --> MAT --> CTX --> VAL --> COMP --> TX
    MAT -->|error| ERR
    VAL -->|error| ERR
    TX -->|conflict| ERR
```

1. **Bounded bundle materialization, asset custody, and validator-compatible node promotion**:
   - Single JSON/YAML/TOML file or stdin: decoded via `validate_authored_bytes` / `validate_authored_yaml` / `validate_authored_toml` (`NodePayloads::new()` unless inline payloads present; zero `workflow_assets`).
   - Directory or package entry: opened via `noko_fsafe::Root` (`O_NOFOLLOW`, 16 MiB cap, refusing every symlink/escape — preserving `bundle_node_file` invariants) and materialized via `noko_registry::bundle::resolved::load_bundle`:
     - Resolves `extends` inheritance against intra-package parents and/or caller-visible DB rows in `workflows` (ZERO filesystem scanning outside the explicit input root).
     - Resolves `nodeRef` references against intra-package or caller-visible DB rows.
     - Loads `nodeFile` JSON payloads (e.g. `nodes/worker.json`) and file-backed prompts into materialized `NodePayloads` and inlined prompt fields.
     - **Validator-compatible node promotion & execution metadata preservation**: For every `NodeKind::Registry` node in `workflow.nodes` whose `nodeFile`/`nodeRef` is resolved, materialization promotes the node's `NodeKind` in `definition_json` to its concrete executable `NodeKind` (`Agent`, `Command`, `Plugin`, `Switch`, `Fanout`, etc.) derived from its materialized payload (or retains its concrete `node_registry` binding) BEFORE removing `nodeFile`/`nodeRef`, so `validate_authored_typed` (`crates/core/noko-workflow/src/validate/authored.rs:652-661`) NEVER fails with `missingKind` at commit or launch. Promotion preserves ALL execution-relevant node metadata: every `NodeRef`-level field (`id`, `stallRecovery`, etc.) remains on the promoted `NodeRef`, and any `NodeKind::Registry`-level execution requirements not carried directly by the concrete `NodeKind` (specifically `requiredEnvironment` per `crates/core/noko-workflow/src/requirements.rs:34-37, 55-63`, plus plugin `env` bindings when applicable) are merged deduplicated into `payloads_json[nodeId]` (e.g., `payloads_json[nodeId]["requiredEnvironment"]`), keeping per-node `included(id)` environment filtering identical at runtime.
     - **Persistent bundle-local file & directory asset capture (`workflow_assets`)**: Instead of baking ephemeral absolute paths (which vanish when a pinned execution lease drops or the import source is deleted, cf. `catalog_resolved.rs:278-294`) into persisted JSON, every bundle-local execution asset referenced by `executable`, `scriptPath`, `containerfilePath` (regular files), or `workingDirectory` / `contextPath` (directories, including **empty directories** such as `image/` in `bundle_resolved.rs:200-228` and bounded context trees) is captured under the pinned `O_NOFOLLOW` `Root` (sharing the 16 MiB total bundle cap, verifying EUID ownership, rejecting symlinks/special files/traversal components while allowing legitimate component names such as `app..data/input`, and preserving `0o100` exec requirement on `executable`):
       - Each referenced directory and nested subdirectory is recorded as an `asset_kind = 'dir'` row (`is_executable = 0`, `sha256 = NULL`, `content = NULL`).
       - Each referenced regular file and nested file inside a context tree is recorded as an `asset_kind = 'file'` row (`is_executable = 1` for `executable` / `0o100`, else `0`, `sha256`, `content`).
       - Identical file+directory rows are captured into `temp.ephemeral_workflow_assets` for direct directory/archive `package run`/`temp-run`. Persisted `definition_json` and `payloads_json` keep the validated **bundle-relative** asset paths (never stale absolute host paths).
2. **Full semantic & payload validation on the exact persisted representation**:
   - Reconstructs `(WorkflowDefinition, NodePayloads)` from the exact compact-serialized `(definition_json, payloads_json)` candidate (binding relative asset paths to a staged verification view when checking executable/directory semantics) and calls **`DefaultValidator.validate_with_payloads(resolved_definition, &materialized_payloads, &trusted_context)`** — NEVER `DefaultValidator.validate` with an empty payload map!
   - Rejects invalid materialized payloads (such as unsupported upstream `provider`/`providerProxy` fields), missing node kinds, unresolved `extends`, invalid `backendPolicy`/`output`/`sessionPolicy`/`stallRecovery`, invalid graph edges, missing/non-executable/wrong-kind bundle assets, or unauthorized plugin bindings atomically before any DB write.
3. **Self-contained DB reconstruction & launch staging**:
   - Runtime execution (`src/composition/execution/resolve.rs` + `build.rs`) loads the admitted snapshot `(definition_json, payloads_json, revision, assets)` from SQLite (under the §5.2.4 guarded snapshot protocol for package rows), reconstructs `WorkflowDefinition` + `NodePayloads` in memory with ZERO reads from any original import or authoring directory:
     - When `assets` is empty: pure in-memory reconstruction with zero temporary directories.
     - When `assets` is non-empty: creates a private owner-only `0700` pinned execution staging root (`PinnedExecutionRoot`), reconstructs all `asset_kind = 'dir'` rows first in parent-before-child sorted order via `noko_fsafe` `mkdirat` (`0700`, preserving empty directories such as `image/`), then re-verifies each `asset_kind = 'file'` row's `sha256` and writes bytes atomically (`0700` if `is_executable = 1`, `0600` if `is_executable = 0`), binds bundle-relative execution paths against that pinned staging root via `bind_execution` (verifying `FileKind::Directory` for `contextPath`/`workingDirectory` and `FileKind::Regular` for files), attaches the staging root to `WorkflowDefinition::with_execution_lease`, and cleans it up automatically when the execution lease drops.
   - Re-runs `DefaultValidator.validate_with_payloads` against the live host `ValidationContext` before creating a session. Deleting the original import directory and restarting `noko` leaves `nodeFile`, bundle-local command, and empty/populated `contextPath` workflows 100% runnable.
4. **Shared claim-aware gate for retained `workflow definition` & history publications**:
   - ALL retained non-package catalog publishers — `workflow definition {import, update, update-prompt, restore, undo, redo}` (including initial definition seeding via `DefinitionService::import_definition` in `lifecycle.rs:328-346`), `workflow restore`, and `workflow self-improve` — route through the **single SQLite catalog write seam** (`crates/core/noko-store-sqlite/src/workflows.rs`), which enforces: (a) `workflow_id_claims` check + safe orphan-claim recovery (§5.2.2), (b) ownership check (rejecting `source_kind = 'package'`), (c) full `DefaultValidator::validate_with_payloads` gate over candidate `(definition_json, payloads_json)` + carried `workflow_assets`, and (d) atomic update of `workflows` (head row + `revision + 1`), `workflow_assets` for the new revision, AND `definition_versions`/`definition_heads`/`definition_audit` inside ONE `BEGIN IMMEDIATE` SQLite transaction.

---

## 5. DB-Backed Workflow CLI, Package Commit Boundary, Upgrade, and Temp Execution

### 5.1 Complete DB-Backed `noko workflow` Commands

| Command | Arguments & Flags | Behavior |
|---|---|---|
| `workflow list [query]` | `--source user\|package`, `--package <name>`, `--scope auto\|user\|project`, `--activation active\|deactivated`, `--description <text>`, `--output text\|json\|jsonl\|table` | Lists caller-visible workflows from SQLite `workflows` table (user workflows + user-scope packages + current project's packages; zero filesystem scanning; `--exclude-mutable` removed). |
| `workflow show <id>` | `--compact`, `--scope auto\|user\|project`, `--output text\|json` | Loads caller-visible `<id>` from SQLite. Default prints pretty-printed `definition_json` (`serde_json::to_string_pretty`). With `--compact`, prints stored compact JSON verbatim. With `--output json`, wraps metadata (`id`, `digest`, `sourceKind`, `sourceScope`, `sourceStoreRoot`, `sourcePackage`, `active`, `revision`, `updatedAt`, `definition`, `payloads`). |
| `workflow register <path\|->` | `--id <id>`, `--overwrite`, `--output text\|json` | Materializes file (`.json`/`.yaml`/`.toml`), directory (`workflow.json` + `nodeFile`/prompt assets), or stdin (`-`); validates via `DefaultValidator::validate_with_payloads`; persists compact `(definition_json, payloads_json)` with `source_kind = 'user'`. Fails on conflict unless `--overwrite` (NEVER overwrites `source_kind = 'package'`). `--mutable` is removed. |
| `workflow import <path>...` | `--overwrite`, `--output text\|json` | Bulk/single file-to-DB migration importer for **user-owned** workflows: accepts files or legacy directories containing `*/workflow.json`, materializes and validates ALL discovered bundles via `DefaultValidator::validate_with_payloads`, and commits all rows (`source_kind = 'user'`) in a SINGLE `BEGIN IMMEDIATE` transaction (rolls back entirely if any workflow fails validation or conflicts). |
| `workflow update <id> <path\|->` | `--expected-revision <n>`, `--output text\|json` | Materializes & validates replacement via `DefaultValidator::validate_with_payloads`, verifies `<id>` exists with `source_kind = 'user'` (rejecting package-owned workflows) and matches optional `--expected-revision`, persists compact JSON and increments `revision` atomically. |
| `workflow delete <id>` | `--output text\|json` | Deletes a `user`-owned workflow from SQLite (rejects `package`-owned rows, directing to `noko package remove <pkg>`; rejects if pinned by an active/running session). |
| `workflow validate <id>` / `workflow validate --file <path>` | `--structure`, `--executable`, `--scope auto\|user\|project`, `--output text\|json\|jsonl` | Validates a caller-visible DB workflow `<id>` OR an external file/bundle directory via `--file <path>` through `DefaultValidator::validate_with_payloads` without mutating SQLite. |
| `workflow export <id>` | `--file <path>`, `--dir <dir>`, `--compact`, `--scope auto\|user\|project`, `--output text\|json` | Exports caller-visible DB workflow for lossless re-import. For single-file workflows (`payloads_json == '{}'` AND zero `workflow_assets`), writes pretty-printed JSON (or minified with `--compact`) to stdout or `--file <path>`. Whenever a workflow has non-empty `payloads_json` OR any `workflow_assets`, exporting to stdout/`--file` without `--dir` **fails closed** with an explicit diagnostic requiring `--dir <dir>` so payloads and assets are never silently dropped. With `--dir <dir>`, writes a standard re-importable bundle directory with **collision-free payload directory allocation** and **full metadata preservation**: (1) computes the finite set of occupied top-level root segments `OccupiedRoots = { "workflow.json" } ∪ { first_segment(a) | a ∈ workflow_assets.relative_path }` (compared ASCII case-insensitively for both Linux and macOS/APFS safety); (2) when `payloads_json` is non-empty, deterministically selects the first top-level payload parent directory `P` from `"nodes"`, `".noko-exported-payloads"`, `".noko-exported-payloads-1"`, `".noko-exported-payloads-2"`, ... (`k = 1, 2, ...`) such that `P ∉ OccupiedRoots` (provably terminating in `<= |OccupiedRoots| + 1` steps, NEVER blocked when regular-file assets occupy `"nodes"` and/or `".noko-exported-payloads"`, and NEVER polluting a captured asset directory such as `contextPath: "nodes"`); (3) within `P`, for each `(nodeId, payload)` in `payloads_json` (sorted by `nodeId`), allocates `<P>/<nodeId>.json` (or `<P>/<nodeId>-1.json`, `<P>/<nodeId>-2.json`, ... if an earlier node ID collides under ASCII case-folding) and writes the full payload JSON (preserving `requiredEnvironment`, `agentEnvironment`, `apiKeyEnvironment`, etc.) using exclusive create (`O_CREAT | O_EXCL`); (4) emits `<dir>/workflow.json` explicitly wiring every payload-backed node via a `NodeKind::Registry` reference `{"id": "<nodeId>", "nodeFile": "<allocated-relative-path>", ...}` (matching `resolved.rs:630-654`, preserving all `NodeRef` metadata such as `stallRecovery` and any node-level `requiredEnvironment` while keeping non-payload nodes inline); and (5) reconstructs every `workflow_assets` row under `<dir>/<relative_path>` (`0700` dirs for `asset_kind = 'dir'` including empty directories, SHA-256-verified `0700`/`0600` regular files for `asset_kind = 'file'`). Re-importing `<dir>` via `workflow register`/`import` restores equivalent `(definition_json, payloads_json, workflow_assets)` and runtime environment requirements (verified with round-trip regression tests `d39_export_round_trips_blocked_payload_directories` covering both a colliding asset at `nodes/worker.json` AND top-level regular-file assets blocking BOTH `nodes` and `.noko-exported-payloads` — forcing `.noko-exported-payloads-1/worker.json` — alongside `requiredEnvironment: ["TOKEN"]` and empty/populated context directories). |
| `workflow activate\|deactivate <id>` | `--scope auto\|user\|project`, `--output text\|json` | Toggles `active` (`1`/`0`) on caller-visible DB row. |
| `workflow inspect\|usage\|status <id>` | `--structure`, `--executable`, `--node-patch <json>`, `--host <host>`, `--strict-host`, `--scope auto\|user\|project`, `--output text\|json\|jsonl` | Inspects caller-visible DB workflow (no `--workflow-definition-dir`). |
| `workflow versions\|version\|restore\|definition` | DB-backed history/definition actions | Operates on the single configured SQLite database through the §4.4 shared admission gate (`--session-store` and `--workflow-definition-dir` removed). |

### 5.2 Shared Package-to-DB Commit Decision, Preflight Claims, Recovery, and Guarded Reader Fence

To prevent mixed generations, unchanged-lock ambiguity, and concurrent ownership races across `package install`, `update`, `ci`, `checkout`, and `remove`, package mutations bind SQLite synchronization directly to the existing durable package journal (`crates/core/noko-pkg/src/store_txn/flat.rs`, `pkgtxn_recover.rs`, and `installed.rs`):

#### 5.2.1 Consistent Lock Hierarchy, Guard Reuse, and Cross-Store Dependency Contention (Deadlock-Free)

Every operation follows one strict lock order:
1. Target package store `StoreGuard` (`<scope-root>/packages/.packages.lock`) — exclusive for package writers, shared for package-row DB readers; **user workflow commands (`workflow register|import|update|delete`) never acquire a package `StoreGuard`**.
2. Short-lived SQLite transaction (`BEGIN IMMEDIATE` for writes/claims; short read tx for readers) — **never held across filesystem staging or network I/O**.

During `Phase::Preparing`, package materialization may need to resolve external parent or `nodeRef` workflows (`extends`/`nodeRef`) that already live in SQLite as package-owned rows (e.g., installing a derived package into `--scope user` whose parent package is already installed in `--scope user`, as in `tests/cli_package_derived.rs:226-240`, or a project package extending a user-scope package). To prevent self-deadlock on the same store's `flock` and cross-store AB/BA deadlocks between concurrent preparations, `Preparing` passes a `HeldStoreGuard<'_>` context into DB dependency resolution:
- **Same-store dependency (`dep.source_store_root == current_store_root`)**: **Reuse the ALREADY-HELD `StoreGuard::exclusive`** on `<current_store_root>/packages` — NEVER call `StoreGuard::shared` on the same store! Under that already-held exclusive guard, verify `<current_store_root>/packages/.pkg-txn.json` is absent (pre-journal `Preparing` state), verify `guard.require_current_lock()?`, verify `package_sync_state.lock_digest` matches the current `before` lockfile digest, and read the parent row + `workflow_assets` in one short SQLite read transaction.
- **Cross-store dependency (`dep.source_store_root != current_store_root`)**: Acquire a **non-blocking** `StoreGuard::try_shared` (`LOCK_SH | LOCK_NB`) on `<dep.source_store_root>/packages` (NEVER a blocking lock while holding another store's exclusive guard!).
  - If `try_shared` succeeds: verify `<dep.source_store_root>/packages/.pkg-txn.json` is absent, verify `guard.require_current_lock()?` and `package_sync_state.lock_digest` match that dependency store's trusted lockfile digest, read the coherent parent snapshot + `workflow_assets` in a short SQLite read tx, and **immediately release** the dependency store's shared guard before proceeding.
  - If `try_shared` returns `WouldBlock` (a concurrent exclusive writer holds the dependency store) OR a pending journal is present -> **fail closed immediately** (`PendingPackageSync` / `DependencyStoreBusy`) while this writer is still completely reversible, guaranteeing cross-store contention can never hang or deadlock!
- **User-owned dependency (`dep.source_kind == 'user'`)**: Read directly in a short SQLite read tx with zero package guards.
- After all dependencies are admitted and all workflows validated in memory, claim acquisition and `staged_sync_batches`/`staged_sync_assets` insertion proceed inside the single short `BEGIN IMMEDIATE` SQLite transaction (§5.2.2).

Because no path ever acquires a package `StoreGuard` while holding a SQLite transaction, same-store dependency reads reuse the held exclusive guard, and cross-store dependency reads / orphan-claim checks use strictly non-blocking `StoreGuard::try_shared`, both self-deadlocks and cross-store deadlocks are structurally impossible.

#### 5.2.2 Operation-Specific Ownership Preflight, Durable Claims (`workflow_id_claims`), and Staged Write Sets (`staged_sync_batches`)

Read-only ownership preflight alone cannot prevent concurrent writers from racing into a late primary-key conflict, and re-materializing from disk during recovery could publish different workflow bytes if an external parent workflow changed after the filesystem commit. Therefore, while in `Phase::Preparing` (holding the package store's exclusive `StoreGuard`, BEFORE the irreversible filesystem commit decision):

1. **Operation-specific ownership checks**:
   - **Create / Install (`package install`, `package checkout`)**: Materialize and validate every workflow + file/directory asset in the package via §4.4 (`DefaultValidator::validate_with_payloads`). For each workflow ID `w`: absent -> allowed insert; existing with identical `PackageOwner` -> allowed ONLY with `--overwrite`, else fail `WorkflowAlreadyExists`; existing `source_kind = 'user'` -> fail `OwnershipConflict` (even with `--overwrite`); existing different `PackageOwner` -> fail `PackageWorkflowConflict`.
   - **Update / Locked Sync (`package update`, `package ci`)**: Materialize and validate every workflow + asset in the new package version. For each new ID `w`: absent OR identical `PackageOwner` -> allowed upsert; `user` -> fail `OwnershipConflict`; different `PackageOwner` -> fail `PackageWorkflowConflict`. Additionally identify every stale row currently owned by the identical `PackageOwner` absent from the new version and add it to `deletes` (also claiming those stale IDs in `workflow_id_claims`).
   - **Delete / Uninstall (`package remove <pkg>`)**: Query all existing rows in `workflows` matching the exact `PackageOwner = (store_scope, canonical_store_root, pkg)`. Claim ONLY those exact same-owner workflow IDs in `workflow_id_claims` and stage them in `deletes` (NEVER running create/`WorkflowAlreadyExists` checks and NEVER touching `user` rows or any other `PackageOwner`'s rows). If the package owns zero workflows, still stage an empty-mutation sync intent so `package_sync_state` advances cleanly with the post-remove lock digest.
2. **Atomic DB preflight claim + durable prepared write set (in Database A)**:
   - Execute ONE short `BEGIN IMMEDIATE` SQLite transaction in the configured database (Database A, reading its immutable `catalog_authority.authority_id`):
     - Verify every affected workflow ID passes the operation-specific ownership rule above AND has no conflicting row in `workflow_id_claims` (if a conflicting claim exists, handle via the safe lock-order orphan check below before failing with `WorkflowIdClaimed`).
     - Insert `(w, sync_tx_id, scope, canonical_store_root, pkg_name, now)` into `workflow_id_claims` for EVERY affected workflow ID (upserts and deletes).
     - Insert the **exact pre-admitted write set** (every validated, compact-serialized `(id, definition_json, payloads_json, digest, owner)` upsert including all resolved external-parent results, plus exact `deletes` list) into `staged_sync_batches(sync_tx_id, store_scope, store_root, intent_digest, batch_json, created_at)` and its exact file/directory assets into `staged_sync_assets(sync_tx_id, workflow_id, relative_path, asset_kind, is_executable, sha256, content)`, where `intent_digest` is the SHA-256 over canonical `(batch_json, sorted staged_sync_assets)`.
     - `COMMIT`.
3. **Persist authority-and-path-bound `db_sync_intent` in the package journal**:
   - Record `db_sync_intent` inside `<scope-root>/packages/.pkg-txn.json` BEFORE transitioning to `ApplyingTrees`:
     - `sync_tx_id`: unique transaction UUID matching `workflow_id_claims.claim_tx_id` and `staged_sync_batches.sync_tx_id`.
     - `target_db_authority_id`: exact `catalog_authority.authority_id` of Database A (**normative match field**).
     - `target_db_path`: canonical absolute file path of Database A (`canonicalize(parent).join(file_name)`, **normative match field** — prevents a same-UUID SQLite backup copied to another configured path from falsely satisfying recovery!).
     - `intent_digest`: exact 64-hex SHA-256 of the prepared batch + assets in `staged_sync_batches`.
     - `store_scope`, `canonical_store_root`, `after_lock_digest`.
4. **Universal claim enforcement across ALL non-package catalog publishers**:
   - Every non-package write to `workflows` or `definition_heads` (`workflow register|import|update|delete|activate|deactivate`, ALL retained `workflow definition {import, update, update-prompt, restore, undo, redo}` including `DefinitionService::import_definition` seeding, `workflow restore`, `workflow self-improve`, and `noko package sync`) goes through the **single SQLite catalog write boundary** (`crates/core/noko-store-sqlite/src/workflows.rs`), which checks `workflow_id_claims` inside `BEGIN IMMEDIATE` before mutating any row.
5. **Pre-journal crash-window & orphan-claim recovery (all writers, strict `StoreGuard -> SQLite` lock order)**:
   - **Same-store restart (`PackageStore::begin` / `recover`)**: Immediately after `PackageStore::begin` acquires `StoreGuard::exclusive` on `<store_root>/packages` and finishes `recover(...)` confirming NO pending `.pkg-txn.json` exists on disk, while STILL holding `StoreGuard::exclusive`, it executes ONE short `BEGIN IMMEDIATE` SQLite cleanup deleting any pre-journal orphaned rows in `workflow_id_claims` and `staged_sync_batches` (cascading `staged_sync_assets`) for `(store_scope, store_root)`.
   - **Any competing package writer OR non-package catalog writer encountering a claim in `workflow_id_claims`**:
     1. Immediately **ROLL BACK** the SQLite transaction (NEVER touching the filesystem or package locks while inside a SQLite transaction!).
     2. Outside SQLite, check `<claim.store_root>/packages` using a **non-blocking** `StoreGuard::try_shared` (`LOCK_SH | LOCK_NB`) (if a package writer already holds `StoreGuard::exclusive` on the same `claim.store_root`, reuse it; if `try_shared` on another store returns `WouldBlock`, a live exclusive writer holds that store -> fail closed `WorkflowIdClaimed` with zero deadlock risk).
     3. If `try_shared` succeeds and `<claim.store_root>/packages/.pkg-txn.json` IS present -> live pending journal -> release guard and fail closed `WorkflowIdClaimed` (directing operator to settle that store's pending transaction).
     4. If `try_shared` succeeds and `<claim.store_root>/packages/.pkg-txn.json` is ABSENT (or `<claim.store_root>/packages` no longer exists) -> provably orphaned pre-journal crash claim! While holding that guard (`StoreGuard -> short SQLite tx`), run a short `BEGIN IMMEDIATE` SQLite tx deleting ONLY that exact `claim_tx_id` from `workflow_id_claims` and `staged_sync_batches` (never clearing any other transaction's claim), release the guard, and retry the catalog write once.
6. **Normal claim & staged-batch release**:
   - On `SyncingDb` / `RollForward` commit (against Database A): the SAME `BEGIN IMMEDIATE` SQLite transaction that publishes the staged rows/assets and stamps `package_sync_state` ALSO deletes `workflow_id_claims` and `staged_sync_batches` (cascading `staged_sync_assets`) for `sync_tx_id`.
   - On `RollBack` (or pre-decision abort): runs the exact §5.2.3 non-mutating 3-stage authority verification gate (Stage 1 pre-open canonical path match without creating missing paths -> Stage 2 `open_db_file_strict_read_only` verifying `user_version == 15` and `catalog_authority.authority_id == target_db_authority_id` -> Stage 3 `open_existing_gen15_db_file` + in-tx recheck; mismatch at any stage fails closed with `DatabaseAuthorityMismatch`, ZERO file creation/migration/writes, and keeps the journal pending), then executes ONE `BEGIN IMMEDIATE` SQLite tx deleting `workflow_id_claims` and `staged_sync_batches` for `sync_tx_id` before retiring the journal.

#### 5.2.3 Two-Path Commit Decision, Non-Mutating Authority Gate, & Exact Prepared-Batch Replay Table

`noko-pkg/src/store_txn/flat.rs:951-965` has TWO commit paths depending on whether lockfile bytes change (`record.lock_changed`). Both paths gate BOTH `RollBack` and `RollForward` through the non-mutating 3-stage authority check BEFORE any writable SQLite open, then replay the exact prepared batch against its original SQLite authority without redundant lockfile rewrites:

| Path | Durable Commit Decision Point | Pre-Decision Crash / Error (`Recovery::RollBack`) | Post-Decision Crash / SQLite Error (`Recovery::RollForward`) |
|---|---|---|---|
| **Changed lock** (`lock_changed == true`) | Atomic lockfile rename (`roots.lock.rename_at(&stage_lock, roots.name())` + `sync_dir(FullBarrier)`) after `Phase::CommittingLock` | Journal in `Preparing`/`ApplyingTrees`, or `CommittingLock` with `observed_lock_digest == before_lock_digest`. Run non-mutating Stage 1+2 authority gate (canonical path + `open_db_file_strict_read_only` gen-15/`authority_id` match) BEFORE any writable open (mismatch -> fail closed, ZERO file creation/migration/writes, keep journal); restore backups, vacate live, open via `open_existing_gen15_db_file` + in-tx `authority_id` recheck, delete `workflow_id_claims` + `staged_sync_batches` for `sync_tx_id` in Database A, retire journal -> clean **before-state**. | `observed_lock_digest == after_lock_digest` (journal in `CommittingLock`, `SyncingDb`, or `Committed`). Run non-mutating Stage 1+2 authority gate (canonical path + `open_db_file_strict_read_only` gen-15/`authority_id` match) BEFORE any writable open (mismatch -> fail closed, ZERO file creation/migration/writes on B or gen-14 replacement, keep journal); open via `open_existing_gen15_db_file` + in-tx `authority_id` recheck, replay exact prepared batch from `staged_sync_batches`/`staged_sync_assets` unless exact intent already committed, set `Phase::Committed`, retire backups + journal -> clean **after-state**. |
| **Unchanged lock** (`lock_changed == false`, equal lock bytes) | Atomic journal persistence transitioning `Phase::ApplyingTrees` -> **`Phase::SyncingDb`** (when `db_sync_intent` is present) or **`Phase::Committed`** (when no DB sync) — **zero redundant lockfile rewrite** | Journal still in `Preparing` or `ApplyingTrees` (before `SyncingDb` journal rename). Run non-mutating Stage 1+2 authority gate BEFORE any writable open (mismatch -> fail closed, ZERO file creation/migration/writes, keep journal); restore backups, vacate live, open via `open_existing_gen15_db_file` + in-tx `authority_id` recheck, delete `workflow_id_claims` + `staged_sync_batches` for `sync_tx_id` in Database A, retire journal -> clean **before-state**. | Journal in `Phase::SyncingDb` (or `Phase::Committed` with `db_sync_intent`). Run non-mutating Stage 1+2 authority gate BEFORE any writable open (mismatch -> fail closed, ZERO file creation/migration/writes on B or gen-14 replacement, keep journal); open via `open_existing_gen15_db_file` + in-tx `authority_id` recheck, replay exact prepared batch from `staged_sync_batches`/`staged_sync_assets` unless exact intent already committed, set `Phase::Committed`, retire backups + journal -> clean **after-state**. |
| **Legacy pending journal** (no `db_sync_intent` field) | Existing `pkgtxn_recover::classify` contract unchanged | Standard `RollBack` to before-state. | Standard `RollForward` directly to `retire`; operator runs `noko package sync` if upgrading gen-14->15. |

- **Non-Mutating 3-Stage Authority & Path Verification Gate (Mandatory Before ANY Writable SQLite Open)**:
  - Recovery NEVER opens `db_sync_intent.target_db_path` as an override of `config.toml`, and NEVER calls the auto-creating/auto-migrating `noko_store_sqlite::schema::open_db_file` before verifying authority! Both `RollBack` and `RollForward` (across changed-lock and unchanged-lock paths) enforce three strict stages on the currently configured `cfg_db = ctx.runtime_config()?.paths.database`:
    1. **Stage 1 — Pre-open canonical path match (zero directory/file creation, zero SQLite open)**: Resolve `cfg_db.parent()` with `std::fs::canonicalize` WITHOUT creating any missing directories or files (`canonical_cfg_path = canonicalize(parent).join(file_name)`) and check via `statat(O_NOFOLLOW)` that `cfg_db` already exists as a regular single-link file. If the parent or file is missing, non-regular, or `canonical_cfg_path != db_sync_intent.target_db_path` -> immediately fail closed with `DatabaseAuthorityMismatch` BEFORE invoking ANY SQLite opener. An unused/missing wrong-path target B remains completely absent on disk (zero DB file, zero `-wal`/`-shm`/`-journal`, zero schema lockfile), and a same-UUID SQLite backup copied to path B is rejected before SQLite is even opened!
    2. **Stage 2 — Non-mutating strict read-only admission (`open_db_file_strict_read_only`)**: Open `cfg_db` strictly read-only via `noko_store_sqlite::schema::open_db_file_strict_read_only(&cfg_db)` (`PinnedInspection` + `OpenMode::ImmutableReadOnly` over an isolated temporary staged copy if WAL/journal recovery is needed — zero file creation, zero WAL switch, zero schema migration, zero schema lockfile creation) and capture its pinned main-file `(dev, ino)` fingerprint. On that strictly read-only handle, verify BOTH:
       - `PRAGMA user_version == 15` (`CURRENT_GENERATION`), AND
       - `catalog_authority` exists and `SELECT authority_id FROM catalog_authority WHERE id = 1` equals `db_sync_intent.target_db_authority_id`.
       If the file is missing, `user_version != 15` (such as a generation-14 database restored at A's original path), `catalog_authority` is absent, or `authority_id` differs -> close the read-only handle and immediately fail closed with `DatabaseAuthorityMismatch`, leaving the target byte-for-byte untouched (zero WAL mode change, zero gen-14->15 migration, zero sidecars) and keeping the package journal pending!
    3. **Stage 3 — No-create, no-migrate writable open (`open_existing_gen15_db_file`) + in-transaction recheck**: ONLY AFTER Stages 1 and 2 pass does recovery call `noko_store_sqlite::schema::open_existing_gen15_db_file(&cfg_db, stage2_dev_ino)` (which aborts BEFORE enabling WAL or opening read-write if the file disappeared, `(dev, ino)` drifted, or `user_version != 15`), and inside the **exact `BEGIN IMMEDIATE` replay/rollback transaction on that handle** re-verifies `SELECT authority_id FROM catalog_authority WHERE id = 1 == db_sync_intent.target_db_authority_id` before executing any `RollForward` batch promotion, `RollBack` claim/staged-batch cleanup, or journal retirement.
  - On mismatch at ANY stage: fail closed with `DatabaseAuthorityMismatch { expected_authority_id, expected_db_path, actual_authority_id, actual_db_path }`, perform **ZERO disk/catalog mutations**, and **DO NOT RETIRE** the package journal.
- **Exact-Intent Replay & Prepared Write Set Promotion (NEVER re-materialized, NEVER suppressed by `lock_digest` alone)**:
  - Inside ONE `BEGIN IMMEDIATE` SQLite transaction in Database A:
    - Skip DB mutations **IF AND ONLY IF** `package_sync_state` for `(store_scope, store_root)` already records **`last_sync_tx_id == db_sync_intent.sync_tx_id AND last_intent_digest == db_sync_intent.intent_digest`**.
    - Otherwise, load `staged_sync_batches` + `staged_sync_assets` for `sync_tx_id`, verify `sha256(canonical_staged_batch) == db_sync_intent.intent_digest`, promote those **exact pre-admitted rows and file/directory assets verbatim** into `workflows` and `workflow_assets` (so recovery publishes the exact bytes admitted before the filesystem decision even if an external parent workflow subsequently changed), delete any staged `deletes` scoped to `PackageOwner`, upsert `package_sync_state(store_scope, store_root, lock_digest, last_sync_tx_id, last_intent_digest, synced_at)`, delete `workflow_id_claims` and `staged_sync_batches` (cascading `staged_sync_assets`) for `sync_tx_id`, and `COMMIT`.
  - Journal advances to `Phase::Committed` and calls `retire(...)` ONLY AFTER Database A's `COMMIT` succeeds. If SQLite fails in `SyncingDb`, the journal stays on disk in `Phase::SyncingDb` so readers remain fenced until recovery succeeds against Database A.

#### 5.2.4 Guarded Package-Row Reader Fence (Coherent Snapshot Admission)

Package store roots, package guard roots (`<scope-root>/packages`), and lockfile roots (`<home>/.noko` for user scope; `<project>` for project scope) are distinct (`crates/core/noko-pkg/src/installed.rs:93-122`), and the pending journal resides at **`<scope-root>/packages/.pkg-txn.json`**:

1. Perform an initial SQLite read of caller-visible row `r` for `<id>`.
2. If `r.source_kind == 'user'`: return `r` immediately — user-owned workflows are **completely independent** of package guards and package journals.
3. If `r.source_kind == 'package'`:
   - Construct `InstalledReader::new(r.source_store_root.join("packages"), lockfile_root_for(r.source_scope, &r.source_store_root))` and acquire the shared `StoreGuard` (`InstalledReader::with_shared_guard`, which checks that `<source_store_root>/packages/.pkg-txn.json` is ABSENT, pins the `packages` directory identity, and checks `guard.require_current_lock()?`, failing closed with `PendingPackageSync` whenever a journal is pending).
   - **WHILE HOLDING THAT SHARED `StoreGuard`** (lock order: `StoreGuard::shared` -> short SQLite read tx, matching writers):
     - Re-read row `r2` and `package_sync_state` from SQLite inside one short read transaction, and verify `package_sync_state.lock_digest` matches the current trusted lockfile digest observed under the guard (and that `r2` is still active under the same scoped `PackageOwner`), plus read `r2`'s `workflow_assets` rows for `r2.revision`.
     - Bind the immutable admitted snapshot `(r2.definition_json, r2.payloads_json, r2.digest, r2.revision, assets)` in memory.
   - **Release the shared `StoreGuard`** immediately after snapshot capture (never holding out package writers for the duration of a long workflow execution!).
   - If the row changed or disappeared between step 1 and step 3, the guarded re-read admits the coherent post-update generation or fails closed (`UnknownWorkflow`/`WorkflowDeactivated`/`PendingPackageSync`) — never executing a mixed generation.

### 5.3 Generation 14 -> 15 Upgrade Path for Already-Installed Packages (`noko package sync`)

Upgrading an existing generation-14 database leaves `workflows` initially empty while existing user (`~/.noko`) and project (`<project>/.noko`) package stores may already contain trusted installed packages (with no source checkout available). Under D39 (zero runtime filesystem fallback):

- **Explicit Idempotent Reconciliation Command**: Add `noko package sync [--scope user|project|all] [--output text|json]` (default `--scope all`, operating on user store and current project store if present).
- **Behavior**:
  1. Opens each selected store strictly through `noko_pkg::installed::InstalledReader` (enforcing pending-journal denial and verifying every installed package's SHA-256 integrity digest against the trusted lockfile — NEVER trusting unchecked files).
  2. Materializes and validates all workflows of all verified installed packages in that scope via the §4.4 `DefaultValidator::validate_with_payloads` pipeline.
  3. Holding `InstalledReader`'s shared guard (`StoreGuard::shared` -> short `BEGIN IMMEDIATE` SQLite tx, checking `workflow_id_claims` and rejecting active claims): upserts each package's workflows and `workflow_assets` under its exact scoped `PackageOwner = (store_scope, canonical_store_root, pkg_name)`, prunes any orphaned rows for packages no longer in the trusted lockfile for that `(store_scope, store_root)`, and stamps `package_sync_state(store_scope, store_root, current_lock_digest, sync_tx_id, intent_digest, synced_at)`.
- **Idempotence & Diagnostics**:
  - Re-running `noko package sync` when `package_sync_state.lock_digest` already matches and all rows match is a clean no-op (exit `0`, zero unnecessary revision increments).
  - If a trusted lockfile exists whose `lock_digest` is absent or behind `package_sync_state`, `noko package status`, `noko package list`, `noko doctor`, and `noko package run <installed-name>` report an explicit actionable hint (`package store not synced to database; run 'noko package sync'`). Runtime `noko run <id>` performs zero filesystem checks and fails closed with `UnknownWorkflow`.
  - Any corrupt/unverified package, pending journal, invalid workflow (`DefaultValidator` failure), or ownership conflict (`OwnershipConflict` / `PackageWorkflowConflict`) rolls back that scope's transaction atomically and reports exact structured diagnostics (`scope`, `package`, `workflowId`, `reason`).
  - Ordinary `noko workflow import` remains strictly for `source_kind = 'user'` workflows and is never used to import installed packages.

### 5.4 Temporary SQLite Admission for Direct Directory/Archive Package Runs

Both `noko package temp-run <dir|archive>` and direct-path `noko package run <dir|archive>` share the explicit local directory/archive ingress (`src/commands/work/package/execute.rs:99-141`) while honoring the strict SQLite-only execution boundary (ZERO non-SQLite runtime fallback and ZERO persistent catalog pollution):

1. **Installed name (`noko package run <installed-name> [--scope project|user]`)**: Resolves strictly from `main.workflows` matching `PackageOwner = (selected_scope, target.root, installed_name)` (plus caller-visible rows for cross-workflow references). Fails closed if unsynced (directing to `noko package sync`).
2. **Explicit local directory or archive (`noko package temp-run <dir|archive>` and `noko package run <dir|archive>`)**:
   - Inspects and verifies package integrity (`inspect_pinned_package`), materializes ALL workflows in the package, and validates EVERY workflow via §4.4 (`DefaultValidator::validate_with_payloads`, resolving intra-package `extends`/`nodeRef` within the package batch and external parents/callees strictly against caller-visible rows in `main.workflows`).
   - If ANY workflow in the temporary package is invalid, execution fails immediately (exit `1`) before opening temporary execution state.
   - Creates **connection-scoped SQLite `TEMP` tables (`temp.ephemeral_workflows` and `temp.ephemeral_workflow_assets`)** on the open configured SQLite database connection with the identical compact-JSON & `CHECK` constraints as `main.workflows`/`main.workflow_assets`, inserts all validated temporary package workflows and their bundle-local assets into those `TEMP` tables, and executes the workflow through the unified SQLite resolver (which checks `temp.ephemeral_workflows`/`temp.ephemeral_workflow_assets` first for the invocation's intra-package references, then falls back to caller-visible rows in `main.workflows` for external parents/callees — never mutating `main.workflows` or `main.workflow_assets`).
   - On completion, failure, cancellation, or process crash, SQLite automatically destroys `temp.ephemeral_workflows` and `temp.ephemeral_workflow_assets` when the connection closes, guaranteeing **zero** persistent rows added to `main.workflows`.

---

## 6. Complete Feature Audit: Added vs. Deleted/Simplified

### 6.1 Added Features

| Area | Feature | Purpose |
|---|---|---|
| Composition & Config | Two-stage composition capture (`src/composition/config.rs`, `src/composition/env.rs`: `ConfigLocation` + `ConfigAdmission`) | Single source of truth for `~/.config/noko/config.toml` (`XDG_CONFIG_HOME/noko/config.toml` or `HOME/.config/noko/config.toml`), private `0600` admission, fail-closed operational commands, and reachable `noko config validate`/`path`/`init --force`. |
| CLI | `noko config {path, show, init, validate, set}` (`TopLevel::Config`) | Inspect, initialize, validate, and atomically update `~/.config/noko/config.toml`. |
| SQLite Store | Schema generation `14 -> 15` (`catalog_authority`, `workflows`, `workflow_assets`, `workflow_id_claims`, `staged_sync_batches`, `staged_sync_assets`, `package_sync_state` tables, hardened DDL `CHECK`s with embedded-NUL & component-wise traversal checks) + `open_db_file` + `workflows.rs` | Parameterized DB file path (`[paths].database`), immutable database `authority_id`, compact-JSON `workflows` with `payloads_json` and file+directory `workflow_assets`, 64-hex SHA-256 digest, scoped ownership `(source_scope, source_store_root, source_package)`, durable preflight claims (`workflow_id_claims`) + pre-admitted `staged_sync_batches`/`staged_sync_assets`, exact-intent `package_sync_state` ledger, and `temp.ephemeral_workflows`/`temp.ephemeral_workflow_assets` overlays for direct temp package runs. |
| Workflow CLI | `workflow show [--compact]`, `workflow import`, `workflow export`, simplified `workflow register`, DB-backed `list`/`update`/`delete`/`validate` | Complete DB-backed workflow lifecycle with self-contained bundle materialization, `DefaultValidator::validate_with_payloads` gate, file-to-DB user import, and pretty/compact display. |
| Package Manager | Journal-bound atomic package-to-DB sync (`Phase::SyncingDb` + `package_sync_state` + reader fence) & `noko package sync` | Single durable commit decision point across package store & SQLite for `install`/`update`/`ci`/`checkout`/`remove`, scoped package ownership isolation, and idempotent gen-14->15 upgrade reconciliation for pre-existing installations. |
| Formal Verification | `formal/NokoSpec/Foundation/ConfigPaths.lean`, `formal/NokoSpec/Core/WorkflowRegistryDb.lean`, updates to `SessionStore.lean` & `ContainerSelection.lean`, oracle/harness wiring | Machine-checked Lean 4 proofs for config-only path resolution, non-interference of removed env vars, schema gen 15 migration completeness, parsed-and-admitted compact-JSON persistence, scoped ownership & visibility, and atomic rejection. |
| Architecture Tests | `noko-archtest` rules for D39 | Compile/test-time enforcement forbidding removed path env vars and per-command path override flags in production code. |
| Test Harness | Isolated config + DB workflow test helper (`tests/common/`) | Per-test `TempDir` with `XDG_CONFIG_HOME/noko/config.toml` and DB workflow seeding, replacing legacy CLI path flags across integration tests. |

### 6.2 Deleted and Simplified Features

| Category | Deleted / Simplified Item | Replacement / Reason |
|---|---|---|
| Per-command CLI flags | `--session-store` (across `run`, `rrun`, `node`, `call-step`, `workflow-call`, `events *`, `serve`, `session *`, `loop *`, `task *`, `gc`, `storage compact`, `graphql *`, `workflow definition`) | Configure `[paths].database` in `~/.config/noko/config.toml`. Rejected with exit code `2`. |
| Per-command CLI flags | `--artifact-root` (across `run`, `rrun`, `node`, `call-step`, `workflow-call`, `events *`, `session prune`, `loop start`) | Configure `[paths].artifact_root` in `~/.config/noko/config.toml`. Rejected with exit code `2`. |
| Per-command CLI flags | `--workflow-definition-dir` (across `run`, `call-step`, `workflow-call`, `events *`, `instance *`, `loop start`, `loop promote`, `session *`, `workflow validate\|inspect\|usage\|status\|definition`, `package init\|run\|temp-run`) | Register workflows in SQLite via `noko workflow register`/`import` or `noko package install`/`sync`. Rejected with exit code `2`. |
| Per-command CLI flags | `--event-root` (across `events *`, `routine create`, `session monitor`) | Configure `[paths].event_root` in `~/.config/noko/config.toml`. Rejected with exit code `2`. |
| Per-command CLI flags | `--runtime-environment-file` (across `events serve`, `run`) | Single config file `~/.config/noko/config.toml`. Rejected with exit code `2`. |
| Ad-hoc path env vars | `NOKO_WEB_AUTH_ROOT` | `[paths].web_auth_root` in `config.toml`. |
| Ad-hoc path env vars | `NOKO_PLUGIN_REGISTRY_URL` | `[plugin.catalog].url` in `config.toml`. |
| Ad-hoc path env vars | `NOKO_GIT_EXECUTABLE` (and `RIELA_GIT_EXECUTABLE`) | `[tools].git_executable` in `config.toml`. |
| Ad-hoc path env vars | `NOKO_VOICE_HELPER_PATH` | `[tools].voice_helper_path` in `config.toml`. |
| Ad-hoc path env vars | `NOKO_DEFAULT_CONTAINER_PROFILE`, `NOKO_DEFAULT_CONTAINER_RUNTIME`, `NOKO_DEFAULT_CONTAINER_IMAGE` | `[sandbox.default_container]` (`profile`, `runtime`, `image`) in `config.toml`. |
| Workflow discovery | Runtime filesystem workflow-directory discovery (`.noko/workflows`, `~/.noko/nokoapp/workflows/temporary-workflows`, `~/.noko/nokoapp/workflows/editable`, `MutableRegistry` directory tree, `WorkflowRef::Path` / `DefinitionDir` heuristics) | Single SQLite `workflows` table (`temp.ephemeral_workflows` for explicit direct `package run`/`temp-run`); use `noko workflow import` for user files and `noko package sync` for pre-existing installed packages. |
| Flag ambiguity | `--from-registry` (on `run`, `loop start`, `package run`) and `--mutable` (on `workflow register`) | Retired: all executed workflows resolve solely from SQLite; all user-registered workflows are mutable DB records. |
| Retention / GC | Multi-store `gc --session-store` (`Selection::Store`, `TargetKind::Explicit`, `--session-store` + `--scope` conflict matrix) and `session prune --session-store` / `--artifact-root` | `gc` and `session prune` operate directly on the single configured database and artifact root from `config.toml`. |
| User config path split | Legacy `~/.noko/config.toml` user-scope reads across `src/composition/*` and `src/commands/plugin/*` | Consolidated into single resolved `$XDG_CONFIG_HOME/noko/config.toml` or `$HOME/.config/noko/config.toml`. |

---

## 7. Lean 4 Formal Specification and Verification (`formal/NokoSpec/`)

All D39 formal specifications MUST compile under `mise run formal:verify` with `-DwarningAsError=true`, zero `sorry`/`admit`, zero disallowed axioms (`Audit.lean`), complete `Oracle.Coverage` registration, and matching `noko-formal-harness` / `noko-formal-vectors` snapshots.

### 7.1 New Module: `formal/NokoSpec/Foundation/ConfigPaths.lean`

Imported by `formal/NokoSpec/Foundation.lean` (coverage group `Foundation`).

- **Types**: `ConfigError`, `ConfigPathSource` (`xdg` | `home`), `ConfigLocation`, `ConfigFile`, `DefaultContainerConfig`, `ResolvedRuntimePaths`.
- **Executable functions** (wired into `Oracle.Table` and `noko-formal-harness`):
  - `isValidAbsPath (p : String) : Bool`
  - `resolveConfigPath (xdgConfigHome home : Option String) : Except ConfigError ConfigLocation`
  - `resolveRuntimePaths (home : String) (cfg : Option ConfigFile) : Except ConfigError ResolvedRuntimePaths`
- **Proved theorems**:
  1. `xdg_takes_precedence_over_home` — valid absolute `XDG_CONFIG_HOME` always yields `<xdg>/noko/config.toml` with `.xdg`.
  2. `empty_or_none_xdg_uses_home` — absent or empty `XDG_CONFIG_HOME` yields `<home>/.config/noko/config.toml` with `.home`.
  3. `relative_xdg_fails_closed` — non-empty relative or traversal `XDG_CONFIG_HOME` fails closed without falling back to `HOME`.
  4. `missing_home_fails_closed` — missing/invalid `HOME` when `XDG_CONFIG_HOME` is absent/empty fails closed.
  5. `relative_config_path_rejected` — any relative or traversal (`..`) path in `ConfigFile` fails `resolveRuntimePaths`.
  6. `adhoc_env_noninterference` — for any arbitrary list of ad-hoc env key-value pairs, `resolveRuntimePaths` is strictly independent of those pairs.

### 7.2 New Module: `formal/NokoSpec/Core/WorkflowRegistryDb.lean`

Imported by `formal/NokoSpec/Core.lean` (coverage group `Core`).

Rather than accepting an arbitrary string with an unconstrained `valid : Bool` flag, the Lean model binds every persisted row directly to a **parsed JSON object, semantically admitted workflow document, compact serializer, valid `WorkflowId`, lowercase 64-hex digest, and scoped owner**:

- **Types**:
  - `JsonVal` (concrete JSON AST: `null | bool | num | str | arr | obj`) with executable parser `parseJson (raw : String) : Option JsonVal` and compact serializer `renderCompact (v : JsonVal) : String`.
  - `WorkflowDoc` decoded via `decodeWorkflow (v : JsonVal) : Option WorkflowDoc` and checked **jointly** with its node payloads map by **`semanticValidWithPayloads (doc : WorkflowDoc) (payloads : List (String × JsonVal)) : Bool`**:
    1. Workflow structure: `validWorkflowId doc.id`, non-empty `steps`, unique node/step IDs, every step references a declared node in `doc.nodes`, every authored node in `doc.nodes` has a concrete executable kind.
    2. Joint payload admission (`validate.rs:459-499`): for EVERY `(nodeId, payloadVal)` in `payloads`, `nodeId` MUST exist in `doc.nodes` (rejects unknown payload nodes), `payloadVal` MUST be a JSON object `.obj fields`, any `"id"` field MUST match `nodeId`, NO key may be in the unsupported upstream set (`"provider"`, `"providerProxy"`), and every field key/type MUST satisfy the admitted payload field schema.
  - `PackageScope` (`user` | `project`), `WorkflowOwner` (`user` | `package (scope : PackageScope) (storeRoot : String) (pkg : String)`).
  - `WorkflowRow` (`id`, `definitionJson`, `payloadsJson`, `digest`, `owner`, `active`, `revision`), `WorkflowDb := List WorkflowRow`, `RegistryError`.
- **Executable functions** (wired into `Oracle.Table` and `noko-formal-harness`):
  - `validWorkflowId (s : String) : Bool` (exact match to `WorkflowId::new`: `1..=128`, starts `[A-Za-z0-9]`, charset `[A-Za-z0-9._-]`, no `".."`, no NUL `\x00` or non-ASCII bytes).
  - `isHex64 (s : String) : Bool` (`length = 64` and every char in `[0-9a-f]`).
  - `isCompactJson (s : String) : Bool` (parses via `parseJson` AND equals `renderCompact v` — rejects malformed compact-looking text like `"x"` and rejects non-compact valid JSON while accepting significant whitespace inside JSON string literals!).
  - `admitWorkflow (rawDef rawPayloads : String) (digestFn : String → String) : Except RegistryError (String × String × String × String)` — parses both `rawDef` and `rawPayloads` via `parseJson`, verifies both are JSON objects, decodes `doc`, runs **joint `semanticValidWithPayloads doc pv = true`**, serializes both strictly via `renderCompact`, and binds the 64-hex digest.
  - `ownerValid (o : WorkflowOwner) : Bool` (for `.package`, requires `isValidAbsPath storeRoot` and `!pkg.isEmpty`).
  - `isVisibleTo (callerProjectStore : Option String) (requestedScope : Option PackageScope) (row : WorkflowRow) : Bool`.
  - `registerUserWorkflow`, `updateUserWorkflow`, `deleteUserWorkflow`, `syncPackageInstall`, `syncPackageUpdate`, `syncPackageRemove`, `lookupActiveWorkflow`.
- **Proved theorems**:
  1. `renderCompact_preserves_and_compacts` — for admitted `JsonVal`, `parseJson (renderCompact v) = some v` and `isCompactJson (renderCompact v) = true` (including string values containing spaces/escapes).
  2. `malformed_and_invalid_rejected_atomically` — malformed compact-looking input (`"x"`), invalid or embedded-NUL IDs, non-hex digests, or workflows with semantically invalid definitions OR invalid payloads (unknown node or unsupported `"provider"` field) return `.error` with `WorkflowDb` unchanged.
  3. `mutations_preserve_admitted_row_invariant` — defining **`AdmittedRow r`** jointly over BOTH stored JSON values as: `validWorkflowId r.id ∧ isHex64 r.digest ∧ ownerValid r.owner ∧ (∃ v doc pv, parseJson r.definitionJson = some v ∧ r.definitionJson = renderCompact v ∧ decodeWorkflow v = some doc ∧ parseJson r.payloadsJson = some (.obj pv) ∧ r.payloadsJson = renderCompact (.obj pv) ∧ semanticValidWithPayloads doc pv = true)`, EVERY succeeding mutation preserves `∀ r ∈ db, AdmittedRow r` and ID uniqueness.
  4. `package_install_all_or_nothing` — if ANY workflow in a package batch fails parse/joint-semantic validation or ownership conflict, `syncPackageInstall` returns `.error` with zero partial rows.
  5. `package_scope_isolation` — `syncPackageUpdate` and `syncPackageRemove` for `(.package scope storeRoot pkg)` modify/remove ONLY rows matching that exact triple, preserving all `user` rows, all user-scope packages, and all same-named packages in other projects (`storeRoot' ≠ storeRoot`).
  6. `project_visibility_enforced` — `lookupActiveWorkflow` from Project B never returns a `.package .project storeA _` row when `storeA ≠ storeB`, while user-owned and `.package .user` rows remain visible independent of project `cwd`.
  7. `user_delete_cannot_delete_package_workflow` — `deleteUserWorkflow` fails closed on any `.package` row.
- **Required Oracle / Harness Contract Cases**:
  - Malformed compact-looking text (`"x"`, `"{bad}"`) -> rejected.
  - Valid pretty-printed JSON (`"{\n  \"id\": \"demo\" ...}"`) -> accepted at admission and persisted strictly as compact JSON; rejected if tested directly by `isCompactJson`.
  - Valid JSON with significant spaces inside strings (`"hello   world"`) -> accepted with inner string whitespace preserved verbatim in compact output.
  - Valid definition paired with payload referencing an **unknown node ID** -> rejected atomically, prior DB preserved.
  - Valid definition paired with payload containing unsupported **`"provider"`** field on a known node -> rejected atomically, prior DB preserved.
  - Embedded-NUL ID (`"a\u0000b"`) -> rejected by `validWorkflowId` and SQLite DDL `CHECK`.
  - Two distinct projects `A` and `B` with same package name `demo` (`a` in `A`, `b` in `B`) -> removing `demo` in `B` deletes only `b`; looking up `a` from `B` returns `none`.

### 7.3 Updates to Existing Lean Modules

- `formal/NokoSpec/Core/SessionStore.lean`: update `currentGeneration := 15`, `registeredSources := [2, 3, 9, 10, 11, 12, 13, 14]`, and extend `migratable_gens_complete` to cover generations `9..=15`.
- `formal/NokoSpec/Services/ContainerSelection.lean`: align override input struct as config-sourced (`[sandbox.default_container]`) rather than env-var sourced, preserving all existing fail-closed theorems and oracle parity.

---

## 8. Integration Test Isolation & Rollout Constraints

1. **Integration test isolation helper**: Replace `--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, and removed `NOKO_*` env vars across `tests/` with a shared test helper creating a per-test `TempDir` containing:
   - `XDG_CONFIG_HOME=<tmp>/xdg` with `0600` `<tmp>/xdg/noko/config.toml` pointing `[paths].database`, `artifact_root`, `event_root`, and `web_auth_root` inside `<tmp>/data/`,
   - `HOME=<tmp>/home`,
   - helper functions to register/import fixture workflows into the test's SQLite DB before invoking `noko` subcommands.
2. **Companion binaries / desktop / TUI audit**: Verified zero references to the removed CLI path flags or removed `NOKO_*` path env vars in `bins/`, `crates/desktop/`, and `crates/tui/`. `crates/app/noko-app-core` (`paths.rs` and `editor.rs`) removes `workflows/editable` filesystem assumptions in favor of DB-backed workflow access.
3. **File-size and safety constraints (`AGENTS.md`)**:
   - Maintain `unsafe_code = "forbid"` workspace-wide.
   - Keep every touched `.rs` file strictly under `1000` lines (split any touched file reaching `1000+` lines before finishing).
   - Never modify `.gitleaks.toml` or `testdata/audit/signoff.toml`.
   - Local-only commits (`gitPush = false`); pass Git Email Privacy Gate with zero private email addresses and zero AI attribution trailers.
4. **Verification gates**:
   - `mise run formal:verify` (zero warnings, zero `sorry`/`admit`, zero coverage/audit/manifest/registry drift)
   - Scoped `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p <touched-crates>`
   - `cargo fmt -- --check`
   - `CARGO_TERM_QUIET=true cargo clippy -p <touched-crates> --all-targets -- -D warnings`
   - `mise run archtest` (`noko-archtest`)
