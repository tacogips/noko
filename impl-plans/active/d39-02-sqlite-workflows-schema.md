# Implementation Plan: D39-02 SQLite Schema Generation 15 & Compact-JSON Workflow Registry

- **Plan ID**: `d39-02-sqlite-workflows-schema`
- **Status**: `In Progress`
- **Wave**: `1`
- **Depends On**: `[]`
- **Design References**:
  - `design-docs/specs/design-config-db-workflows.md` (§4.1, §4.2, §4.3, §4.4, §5.2.2, §5.2.3, §5.4, §7.2)
  - `design-docs/specs/design-workflow-runner.md` (§5.2)
  - `design-docs/specs/decisions.md` (`D39`)
- **Write Paths**:
  - `crates/foundation/noko-sqlitex/src/options.rs`
  - `crates/foundation/noko-sqlitex/src/conn.rs`
  - `crates/foundation/noko-sqlitex/tests/cancellation_and_modes.rs`
  - `crates/core/noko-store-sqlite/src/lib.rs`
  - `crates/core/noko-store-sqlite/src/policy.rs`
  - `crates/core/noko-store-sqlite/src/schema/mod.rs`
  - `crates/core/noko-store-sqlite/src/schema/preflight.rs`
  - `crates/core/noko-store-sqlite/src/schema/staged.rs`
  - `crates/core/noko-store-sqlite/src/schema/discard.rs`
  - `crates/core/noko-store-sqlite/src/definition_history.rs`
  - `crates/core/noko-store-sqlite/src/definition_apply.rs`
  - `crates/core/noko-store-sqlite/src/workflows.rs`
  - `crates/core/noko-store-sqlite/src/workflows`
  - `crates/core/noko-store-sqlite/tests/schema.rs`
  - `crates/core/noko-store-sqlite/tests/policy.rs`
  - `crates/core/noko-store-sqlite/tests/nested_phase4b.rs`
  - `crates/core/noko-store-sqlite/tests/riela_gen13.rs`
  - `crates/core/noko-retention/src/store_layout.rs`
  - `target/d39-build/d39-02-sqlite-workflows-schema`
- **Shared Paths**: `[]`
- **Artifact Roots**:
  - `target/d39-build/d39-02-sqlite-workflows-schema`

## 1. Intent & Repository Context

Upgrade `noko-store-sqlite` from schema generation `14` to `15`, generalize the schema openers to arbitrary configured database file paths (`[paths].database`), add non-mutating recovery authority admission (`open_db_file_strict_read_only`, `open_existing_gen15_db_file`), and implement the complete compact-JSON SQLite workflow catalog (`workflows`, `workflow_assets`, `catalog_authority`, `workflow_id_claims`, `staged_sync_batches`, `staged_sync_assets`, `package_sync_state`, and connection-scoped `temp.ephemeral_workflows` / `temp.ephemeral_workflow_assets`) backed by `noko_workflow::DefaultValidator::validate_with_payloads`.

## 2. Non-Goals & Forbidden Changes

- Do NOT add new Cargo crates or modify `Cargo.toml` / `Cargo.lock` (generate RFC 4122 lowercase UUID v4 for `catalog_authority.authority_id` and `sync_tx_id` using `ring::rand::SystemRandom`, which is already a dependency).
- Do NOT introduce any `noko-pkg` or `noko-registry` dependency in `noko-store-sqlite` (forbidden by `noko-archtest` Phase 4 -> Phase 5 rule).
- Do NOT call `DefaultValidator::validate` with an empty payloads map; ALWAYS call `DefaultValidator::validate_with_payloads` on the exact compact-serialized `(definition_json, payloads_json)`.
- Keep every `.rs` file strictly under `1000` lines by partitioning `workflows/` cleanly (`schema.rs`, `types.rs`, `admission.rs`, `claims.rs`, `sync.rs`, `ephemeral.rs`, `model.rs`, `tests.rs`).

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/core/noko-store-sqlite/src/schema/mod.rs:open_strict_read_only`, `crates/core/noko-store-sqlite/src/schema/preflight.rs:PinnedInspection`, `crates/core/noko-store-sqlite/src/definition_history.rs`.

1. `crates/foundation/noko-sqlitex/src/{options.rs,conn.rs}` & `crates/foundation/noko-sqlitex/tests/cancellation_and_modes.rs` (added in round-1 amendment to support strictly no-create writable recovery opens):
   - Add `OpenMode::ReadWriteExisting` to `pub enum OpenMode` in `options.rs`.
   - Implement `OpenMode::ReadWriteExisting` in `conn.rs`: fail closed with `SqlitexError::Io(std::io::Error::from(std::io::ErrorKind::NotFound))` when `!existing` BEFORE calling `create_dir_all` or `Connection::open_with_flags`; NEVER call `std::fs::create_dir_all`; open via `Connection::open_with_flags(path, rw)` (WITHOUT `OpenFlags::SQLITE_OPEN_CREATE`); set `writable = matches!(mode, OpenMode::ReadWriteCreate | OpenMode::ReadWriteExisting)` and `new = mode == OpenMode::ReadWriteCreate && !existing` (never treating `ReadWriteExisting` as new); honor `opts.nofollow`, `opts.enable_wal`, and `opts.max_supported_version`.
   - Add tests in `crates/foundation/noko-sqlitex/tests/cancellation_and_modes.rs` verifying `OpenMode::ReadWriteExisting` fails with `NotFound` and creates zero parent dirs/DB/sidecars when absent, rejects symlinks when `nofollow = true`, and opens an existing DB read-write.
2. `crates/core/noko-store-sqlite/src/policy.rs`:
   - `pub const CURRENT_GENERATION: u32 = 15;`
   - `pub const REGISTERED_SOURCES: &[u32] = &[2, 3, 9, 10, 11, 12, 13, 14];`
2. `crates/core/noko-store-sqlite/src/schema/{mod.rs,preflight.rs,staged.rs,discard.rs}`:
   - Generalize `PinnedInspection::open_file(parent_dir: &Path, file_name: &str)` over the 4-entry set `[file_name, <file_name>-wal, <file_name>-shm, <file_name>-journal]`, exposing `main_dev_ino() -> Option<(u64, u64)>` on `ReadOnlyDatabase`.
   - `pub fn open_db_file(db_path: &Path) -> Result<Database, StoreError>`: splits `(parent_dir, file_name)`, keeps schema/session locks under `<parent_dir>/.noko/`, enforces all `0700`/`0600`/`O_NOFOLLOW`/single-link/`ExclusiveRootAuthority` invariants, executes `workflows::SCHEMA` idempotently inside the `BEGIN IMMEDIATE` migration transaction, seeds `catalog_authority(id = 1, authority_id = <uuid-v4>, created_at)` via `INSERT OR IGNORE`, and stamps `PRAGMA user_version = 15`.
   - `pub fn open_db_file_strict_read_only(db_path: &Path) -> Result<ReadOnlyDatabase, StoreError>`: non-mutating strict read-only opener (zero dir/file creation, zero sidecar creation, zero schema lockfile creation, zero WAL switch, zero schema migration); exposes `db.main_dev_ino() -> (u64, u64)`.
   - `pub fn open_existing_gen15_db_file(db_path: &Path, expected_dev_ino: (u64, u64)) -> Result<Database, StoreError>`: strictly `create = false, migrate = false` writable opener using `OpenMode::ReadWriteExisting` (with `enable_wal: false` until verified, or after verifying pinned `(dev, ino)` and `PRAGMA user_version == 15` via read-only inspection); verifies existing single-link regular file matching `expected_dev_ino` AND `PRAGMA user_version == 15` BEFORE enabling WAL or mutating the database (returns `StoreError::ConcurrentProbeMutation` / `DatabaseAuthorityMismatch` if absent, drifted, or non-gen-15).
   - Keep `pub fn open(root: &Path)` and `pub fn open_strict_read_only(root: &Path)` as thin wrappers targeting `root.join("runtime-message-log.sqlite")`.
3. `crates/core/noko-store-sqlite/src/workflows.rs` + `crates/core/noko-store-sqlite/src/workflows/`:
   - `schema.rs`: Exact SQLite DDL from `design-config-db-workflows.md` §4.2 (`catalog_authority`, `workflows`, `idx_workflows_package_owner`, `workflow_assets`, `workflow_id_claims`, `staged_sync_batches`, `staged_sync_assets`, `package_sync_state`) with every hardened `CHECK` constraint verbatim (including `length(CAST(... AS BLOB))` ASCII/NUL checks, `instr('/' || relative_path || '/', '/..')` component-wise traversal checks, `asset_kind IN ('file', 'dir')`, 64-hex `digest`/`sha256`/`intent_digest`, and `source_kind` ownership coupling).
   - `types.rs`: `WorkflowSourceKind { User, Package }`, `PackageScope { User, Project }`, `PackageOwner { scope: PackageScope, store_root: String, package_name: String, package_version: Option<String> }`, `WorkflowAsset { relative_path: String, kind: AssetKind, is_executable: bool, sha256: Option<String>, content: Option<Vec<u8>> }`, `WorkflowRecord`, `CallerVisibility { project_store_root: Option<String>, requested_scope: Option<PackageScope> }`, `StagedSyncBatch`, `RecoveryAuthorityBinding { target_db_path: PathBuf, target_db_authority_id: String }`, `WorkflowCatalogError` (explicit typed variants: `InvalidWorkflowId`, `InvalidJson`, `NotCompactJson`, `ValidationFailed`, `WorkflowAlreadyExists`, `OwnershipConflict`, `PackageWorkflowConflict`, `WorkflowIdClaimed`, `DatabaseAuthorityMismatch`, `NotFound`, `RevisionMismatch`, `PinnedByActiveSession`, `Store`).
   - `admission.rs`:
     - `valid_workflow_id(id: &str) -> bool` (exact match to `WorkflowId::new` + ASCII/NUL-free).
     - `is_hex64(s: &str) -> bool`, `is_compact_json(s: &str) -> bool` (parses JSON AND equals `serde_json::to_string(&val)`).
     - `admit_workflow(raw_def: &str, raw_payloads: &str, assets: &[WorkflowAsset], ctx: &ValidationContext) -> Result<AdmittedWorkflow, WorkflowCatalogError>`: parses both JSON objects, enforces `DefaultValidator::validate_with_payloads`, serializes compact via `serde_json::to_string`, verifies file asset SHA-256 digests and dir asset nullability, computes lowercase 64-hex SHA-256 over canonical `(definition_json, payloads_json, sorted_asset_digests)`.
   - `claims.rs` & `sync.rs`:
     - Single SQLite catalog write seam (`register_user_workflow`, `import_user_workflows_atomic`, `update_user_workflow`, `delete_user_workflow`, `set_workflow_active`, `lookup_visible_workflow`, `list_visible_workflows`, `read_workflow_assets`) enforcing `workflow_id_claims` inside `BEGIN IMMEDIATE`, rejecting `source_kind = 'package'` on user mutations, and checking caller project visibility (`is_visible_to`).
     - Package sync primitives: `preflight_claim_and_stage_batch` (operation-specific `Install` / `Update` / `Remove` ownership checks + claim insert + `staged_sync_batches`/`staged_sync_assets` insert + `intent_digest` computation in one `BEGIN IMMEDIATE`), `verify_recovery_authority_non_mutating(cfg_db: &Path, binding: &RecoveryAuthorityBinding) -> Result<(u64, u64), WorkflowCatalogError>` (Stage 1 pre-open canonical path match on existing regular file with zero dir/file creation -> Stage 2 `open_db_file_strict_read_only` verifying `user_version == 15` and `catalog_authority.authority_id == binding.target_db_authority_id`), `replay_staged_sync_batch` (Stage 3 `open_existing_gen15_db_file` + in-tx `authority_id` recheck + exact-intent `(last_sync_tx_id, last_intent_digest)` suppression + verbatim promotion + claim/staged cleanup), `rollback_staged_sync_batch` (Stage 1+2+3 gate + claim/staged cleanup), `cleanup_orphaned_claims_for_store` and `cleanup_single_orphaned_claim`.
     - `reconcile_verified_store_sync` for idempotent `noko package sync` (upserts verified workflows/assets under exact `PackageOwner`, prunes orphaned rows for that `(store_scope, store_root)`, skips revision bumps when digest+assets unchanged, stamps `package_sync_state`).
   - `ephemeral.rs`: Connection-scoped SQLite `TEMP` tables (`temp.ephemeral_workflows`, `temp.ephemeral_workflow_assets`) with identical compact-JSON & `CHECK` constraints, plus overlay lookup (`temp` first, then caller-visible `main.workflows`).
   - `model.rs`: Pure in-memory helpers mirroring `Core.WorkflowRegistryDb` (`valid_workflow_id`, `is_hex64`, `is_compact_json`, `admit_workflow_pure`, `WorkflowDbModel` ops) so `noko-formal-harness` (`d39-06`) can run oracle differential tests directly without filesystem overhead.
4. `crates/core/noko-store-sqlite/src/{definition_history.rs,definition_apply.rs}`:
   - Route definition publication (`import_definition`, `update`, `update_prompt`, `restore`, `undo`, `redo`) through the shared `workflows` claim-aware + ownership-aware + `DefaultValidator::validate_with_payloads` write seam so `workflows`, `workflow_assets`, `definition_versions`, `definition_heads`, and `definition_audit` commit atomically inside ONE `BEGIN IMMEDIATE` transaction (and reject package-owned or claimed workflow IDs).
5. `crates/core/noko-store-sqlite/tests/{schema.rs,policy.rs,nested_phase4b.rs,riela_gen13.rs}`:
   - Update hardcoded generation `14` assertions to `15` (or `policy::CURRENT_GENERATION`, and `(9..=15)` in `tests/policy.rs`) while keeping all legacy migration and discard invariants intact.
6. `crates/core/noko-retention/src/store_layout.rs` (owned here because `noko-retention` depends directly on `noko-store-sqlite`'s `open_db_file_strict_read_only` and generation 15):
   - Add `pub fn admit_db_file(db_path: &Path) -> Result<StoreLayout, StoreLayoutError>` calling `noko_store_sqlite::schema::open_db_file_strict_read_only(db_path)` without `--session-store` directory assumptions, while preserving `admit(session_store: &Path)` for existing tests.
   - Update `StoreLayoutError::RielaGeneration13` and `NestedDatabase` error messages to direct operators to configure `[paths].database` in `~/.config/noko/config.toml` instead of passing `--session-store`.

## 4. Key Pitfalls & What Not To Do

- Do NOT call `open_db_file` before checking `(target_db_path, target_db_authority_id)` during recovery: `open_db_file` creates missing files and migrates gen-14 DBs; Stage 1+2 MUST stay 100% non-mutating and Stage 3 MUST use `open_existing_gen15_db_file`.
- Do NOT suppress replay based on `package_sync_state.lock_digest` alone: unchanged-lock updates keep equal lock bytes; suppress ONLY when `last_sync_tx_id == intent.sync_tx_id && last_intent_digest == intent.intent_digest`.
- Do NOT reject `"app..data/input.txt"` in `workflow_assets.relative_path`: use component-wise `instr('/' || relative_path || '/', '/../') = 0`, NOT `instr(relative_path, '..') = 0`.
- Do NOT drop `asset_kind = 'dir'` rows: empty directories (`image/`) must survive DB storage and staging.
- Do NOT allow `definition_history` seeding (`import_definition`) to bypass `workflow_id_claims` or overwrite a `package`-owned workflow.

## 5. Test Cases

- Gen-14 DB migrated cleanly to gen-15 on `open_db_file` with `catalog_authority` seeded once and preserved across reopens.
- DDL rejects all 19 invalid `workflows` shapes (empty/long/non-ASCII/NUL/`..` ID, non-object/malformed JSON, non-64-hex digest, mismatched `source_kind` vs `source_*` columns) and 15 invalid `workflow_assets` shapes (leading/trailing slash, `//`, `\`, NUL, `.`, `..`, `/./`, `/../`, dir with content/sha256/executable=1, file with null sha256/content), while accepting `asset_kind='dir'` (`image`) and `app..data/input.txt`.
- `admit_workflow` accepts valid pretty-printed JSON and stores compact JSON; rejects malformed text, unknown node payload ID, and unsupported `"provider"` payload field atomically leaving prior rows untouched.
- Project A vs Project B same-named package `demo`: `demo` in B cannot update/delete A's workflow `a`; `lookup_visible_workflow` from B cannot see A's project row `a`, while user-owned and user-scope package rows remain visible.
- `verify_recovery_authority_non_mutating`: (1) missing wrong-path target B -> `DatabaseAuthorityMismatch`, path B stays absent; (2) same-UUID backup at path B -> rejected before SQLite open; (3) gen-14 replacement at A's original path -> rejected byte-for-byte untouched with zero sidecars; (4) genuine gen-15 Database A -> succeeds and `replay_staged_sync_batch` promotes exact staged rows and is idempotent on replay.
- `temp.ephemeral_workflows`: populated on connection, shadows intra-package refs while falling back to `main.workflows`, disappears completely when connection closes (`main.workflows` untouched).
- `noko_retention::store_layout::admit_db_file`: absent DB -> `Ok(StoreLayout::Absent)`; Noko gen-15 DB -> `Ok(StoreLayout::Noko)`; error diagnostics never mention `--session-store`.

## 6. Verification Commands

- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-02-sqlite-workflows-schema" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-02-sqlite-workflows-schema/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-sqlitex --test cancellation_and_modes` — all pass, exit `0`.
- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-02-sqlite-workflows-schema" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-02-sqlite-workflows-schema/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-store-sqlite -E 'test(workflows) | test(schema) | test(policy) | test(definition) | test(nested_phase4b) | test(riela_gen13)'` — all pass, exit `0`.
- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-02-sqlite-workflows-schema" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-02-sqlite-workflows-schema/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-retention -E 'test(store_layout)'` — all pass, exit `0`.
- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-02-sqlite-workflows-schema" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-02-sqlite-workflows-schema/build" mise exec -- cargo clippy -p noko-sqlitex -p noko-store-sqlite -p noko-retention --all-targets -- -D warnings` — exit `0`.
- `CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko-sqlitex -p noko-store-sqlite -p noko-retention -- --check` — exit `0`.

## 7. Completion Criteria

- [ ] `CURRENT_GENERATION == 15` and `REGISTERED_SOURCES == &[2, 3, 9, 10, 11, 12, 13, 14]`; `tests/{schema,policy,nested_phase4b,riela_gen13}.rs` updated and passing.
- [ ] `noko-sqlitex::OpenMode::ReadWriteExisting` implemented and tested (never creates parent dirs or DB files when absent).
- [ ] `open_db_file`, `open_db_file_strict_read_only`, and `open_existing_gen15_db_file` implemented and tested.
- [ ] All gen-15 tables, `workflows/` submodules, `temp.ephemeral_*` tables, and unified `definition_history` write seam implemented.
- [ ] `noko-retention::store_layout::admit_db_file` implemented with zero `--session-store` guidance.
- [ ] Every touched `.rs` file `< 1000` lines; zero `unsafe` code; scoped nextest, clippy, and fmt pass.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 1)

- **Blocker addressed**: `open_existing_gen15_db_file` requires a strictly no-create writable SQLite open mode, but `noko-sqlitex` only exposed `OpenMode::ReadWriteCreate` and its files were outside `d39-02`'s `writePaths`.
- **Decision**: Authorized exact paths `crates/foundation/noko-sqlitex/src/options.rs`, `crates/foundation/noko-sqlitex/src/conn.rs`, and `crates/foundation/noko-sqlitex/tests/cancellation_and_modes.rs` in `d39-02-sqlite-workflows-schema`'s `writePaths` (disjoint from all other plans). Specified additive `OpenMode::ReadWriteExisting` contract (fail closed `NotFound` if absent, zero `create_dir_all`, no `SQLITE_OPEN_CREATE`, `writable = true`, `new = false`) and added scoped `noko-sqlitex` verification commands.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 2)

- **Blocker addressed**: `artifactRoots` was empty while Cargo verification writes binaries and intermediate artifacts under `target/` and `~/.cargo/config.toml`'s configured `build-dir`, and `sccache` stalled in sandboxed sibling runs.
- **Decision**: Authorized disjoint `target/d39-build/d39-02-sqlite-workflows-schema` in both `writePaths` and `artifactRoots`. Updated §6 verification commands to pin `NOKO_SCCACHE=0`, `CARGO_TARGET_DIR="$PWD/target/d39-build/d39-02-sqlite-workflows-schema"`, and `CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-02-sqlite-workflows-schema/build"`, overriding both default `target/` and `~/.cargo/config.toml`'s `build-dir` so 100% of Cargo outputs remain strictly inside this plan's authorized artifact root with zero `sccache` or sibling-plan contention.

## Progress Log

- 2026-12-12: Added the design-section 4.2 DDL as an unwired schema constant and generalized pinned inspection, staged copies, and discard for configurable basenames. The DDL was checked in an in-memory SQLite database; Rust verification and all completion criteria remain pending.

- 2026-12-12: Added configured-path read-write and strict read-only opener scaffolding. Blocked: `noko-sqlitex::Database` only exposes `OpenMode::ReadWriteCreate`, which unconditionally permits creation; the required no-create gen-15 opener needs a new API in `crates/foundation/noko-sqlitex/src/{options,conn}.rs`, outside this plan’s write paths. Required Rust verification remains pending.

- 2026-12-12: Implemented partial no-create SQLite mode, recovery opener, generation updates and configured-file retention admission. History publication lacks trusted validation context and payload inputs; the callers or a context-injection seam need an explicit ownership and scope decision. Catalog implementation and final verification remain incomplete. Existing completion criteria remain open.
