# IMPL-05-CONT Wave 1: Workflow & Plugin Registry Crate (`crates/core/noko-registry`)

**Plan ID**: `p5-06-noko-registry`
**Status**: Completed
**Parent Umbrellas**: `impl-plans/active/p5-pkg-registry.md` (T3–T5)
**Plan Path**: `impl-plans/completed/p5-06-noko-registry.md`
**Depends On**: `[]`
**Design Reference**: `design-docs/specs/design-work-pkg-registry.md` (§§1.1–1.3, 6.1–6.4, 7.4, 9.1 `D21-W6-09`, `D21-W6-10`, 10.1 `IMPL-05-DR-02`, `IMPL-05-DR-05`, `IMPL-05-DR-06`); `formal/NokoSpec/Runtime/{PkgRegistryResolve,DirTxnAtomicity}.lean`

---

## 1. Intent, Context, and Ownership

Implement the complete zero-SQL **Workflow & Plugin Registry** crate (`crates/core/noko-registry`) consuming `noko-dirtxn` and delivering `p5-pkg-registry.md` T3–T5:

1. `PackageManifestView` (lightweight registry-side package descriptor with zero dependency on `noko-pkg`).
2. `reglock` (explicit non-global lock-holder token `Held` enforcing strict total order `Catalog < Activation < sorted origin_ids` -> `LockOrderViolation`) and `activation` (`ActivationStore`, `OriginId = "wfo_" + sha256hex(...)`, read-without-mkdir, atomic write requiring `Held::activation()`).
3. `wfhistory` (Splitmix64 256-entry Gear CDC `"sha256-chunks-v1"`, `BundleIdentity`/`HistoryRoot` containment & disjointness, ownership inventory + `.noko-shared-nodes` / legacy `.riela-shared-nodes`, immutable `0444`/`0555` snapshots & chunks, schema 1 & 2 reads, newest-first pagination `1..=1000`, non-overwriting restore, never repairs corrupt chunks).
4. `bundle` (`ResolvedBundle`, containment except `Direct`, `AuthoredOverlay`, `extends` cycle detection `<id>@<canonicalDir>`, cross-workflow `nodeRef` `^[a-z0-9][a-z0-9-]{1,63}$` with cycle detection `a:b -> c:d`, local-wins merge, and `SharedNodeActivationPolicy`).
5. `mutable` (unified safe workflow ID grammar `^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$` excluding `.registry-state` per `D21-W6-09`, 5-phase journaled replace/delete + fail-closed recovery via `noko-dirtxn`, detached snapshot loading where configured paths are display metadata only, `Arc<PinnedExecutionRoot>` sealed via `noko_fsafe::Root::seal_execution_readonly` preserving `0500` owner-executables and `0400` non-executables, and deferred `open_pinned_for_execution` failing closed with `RevisionChangedBeforeLaunch` on digest/revision drift).
6. `catalog` (deterministic multi-scope workflow resolution ranks `0..5` and D20 multi-scope plugin resolution ranks `0..2`, fail-closed `DigestMismatch` with zero silent fallthrough, `PluginDisabled`, `ExcludedStandaloneOnly` for `noko/apple-*`/`riela/apple-*` per `D16`, `AmbiguousBinding`, pinned executable independent of runtime args, `effective_scopes = manifest.host_scopes ∩ caller_policy_ceiling`).
7. `coordinator` & 4-phase consolidation, revision-guarded `service` (`DefinitionRevision = sha256(raw workflow.json bytes)`, inside-lock + detached-copy `expected_definition_revision` CAS -> `REGISTRY_CONFLICT`, 512 KiB cap), `editor_settings` (copy-on-write, `asset_revision`, web redaction), `compact` catalog (`specialist-catalog.json`, streaming `ClosureRevision`, cursor pagination `1..=200`).
8. Zero-SQL service facades: `definition` (consumer-side `DefinitionStore` trait, strict RFC 6902 JSON Patch subset, canonical `Document`, `classify_drift`, `sync_from_source_if_untouched`, `seed_if_absent`, `import_definition`, `update`/`update_prompt`/`restore`/`undo`/`redo`, `diff`, `prune`/`purge_history`, atomic `export`), `routine` (consumer-side `RoutineStore` + `Activator` traits, atomic SQLite + `<event_root>/sources/<id>-cron.json` + `bindings/<id>-binding.json` rollback on partial failure, 3-key `set_overlap_policy`, `complete`), and `gqlprovider` (Phase 6 consumer traits, web-principal guard, constant-time `subtle` HMAC-SHA256 `$nokoRetain` accepting `$rielaRetain`, `/nodes` & `/steps` ID rebinding, Ask `authoring_projection`).

### Checkpoint tasks and handoff

The checkpoint at `3fde090` includes the Phase 5 scaffolds, foundation APIs and directory transaction implementation. Use the accepted design, including the §1.2 read-only lock clarification, and preserve Option A and D12, D16, D20 and D22. Dispatch uses `impl-plans/active/impl-05-cont-pkg-registry-dispatch.json`.

| Task | Deliverable and dependency | Status |
|---|---|---|
| T3 | Build §3.1 core/view, locking and activation, then §3.2 snapshot history and bundle loading. Export the registry-owned view through `src/lib.rs`. | Verified |
| T4 | Use T3's view, lock token and snapshots for §3.3 mutable registry, catalog, consolidation, revision-guarded edits and compact reads. | Verified |
| T5 | Build §3.4 definition, routine and GraphQL-facing services on the T3–T4 contracts. Verify the normal registry APIs with in-memory store ports. | Verified |

`noko_registry::PackageManifestView` is the public, registry-owned package description shared between waves. It carries package name, version, normalized kind, workflow entries, integrity status (`verified`, `mismatch`, `unverified`) and plugin action views. Each action binds plugin ID, action name, workflow IDs, pinned executable and declared host scopes as modeled by `PluginActionBinding` in `formal/NokoSpec/Runtime/PkgRegistryResolve.lean`. Package decoding and digest verification belong to `noko-pkg`. Catalog selection, ambiguity and effective-scope decisions belong to `noko-registry`. A higher-ranked mismatch must reach the resolver as a failure, never disappear from the candidates.

Publish the implemented view, its workflow/action entry types and the public catalog interface in the wave handoff with exact paths and signatures. p5-07 consumes that API. Use `crates/core/noko-dirtxn/src/dirtxn/recovery.rs:decide_mutable_recovery` for the recovery pattern and `crates/foundation/noko-fsafe/src/ops.rs:seal_execution_readonly` for execution snapshots.

### Package adapter handoff for p5-07

The package registry interface is exported from `crates/core/noko-registry/src/package_view.rs` and `crates/core/noko-registry/src/catalog/configured.rs` via `src/lib.rs` and `src/catalog.rs`.

- `PackageManifestView { name: String, version: String, kind: PackageKind, workflows: Vec<WorkflowEntry>, integrity: IntegrityStatus, plugin_actions: Vec<PluginActionBinding> }`. `WorkflowEntry { id: String, path: PathBuf }` uses a path relative to the exact package installation. `PluginActionBinding { plugin_id: String, action_name: String, workflow_ids: Vec<String>, pinned_executable: PathBuf, host_scopes: Vec<String> }` fixes the executable and capabilities before runtime arguments.
- `CatalogPackage { scope: CatalogScope, root: PathBuf, manifest: PackageManifestView }` is the registry input. `Catalog::with_packages(self, packages: Vec<CatalogPackage>) -> Self` installs the views. `Catalog::with_package_reader(self, reader: Arc<dyn PackageReader>) -> Self` installs the adapter.
- `PackageReader::read_verified(&self, package: &CatalogPackage, workflow_id: &str) -> Result<Vec<u8>, CatalogError>` reads the exact selected definition. `PackageReader::with_verified_installation(&self, package: &CatalogPackage, workflow_id: &str, visit: &mut dyn FnMut(&noko_fsafe::Root) -> Result<(), CatalogError>) -> Result<(), CatalogError>` invokes the callback once with the pinned whole installation. Hold the package shared lock from transaction and expected digest checks through callback completion. Preserve candidate rank and return `CatalogError::Resolve(ResolveError::DigestMismatch)` for a winning mismatch. A package consolidation witness is separate replay evidence derived under this callback.
- `PackageReader::canonical_workflow_locator(&self, package: &CatalogPackage, workflow: &WorkflowEntry) -> Result<Option<PathBuf>, CatalogError>` identifies an unavailable origin from prior verified admission. Persist the exact descriptor-derived absolute workflow locator under authenticated package identity and manifest workflow identity, including its filesystem spelling. Keep it available when the tree is missing. Return `None` when earlier verified spelling cannot be recovered. This metadata only controls unavailable candidate identity and does not provide access to installed bytes.
- `catalog::PluginEntry::manifest_digest` and `catalog::ResolvedPlugin::manifest_digest` carry the exact verified manifest SHA-256 as `[u8; 32]`. This is distinct from full package integrity. The registry selects only explicitly declared legacy workflow aliases, applies rank and effective scope policy, and returns the selected manifest digest and executable. Launch-time argument forwarding is a downstream integration requirement.

### T5 definition edit preconditions (IMPL-05-CONT-PLAN-01)

For the public definition service in `src/definition/service.rs`, require a nonblank `reason` and the caller's `expected_version_id` on each of `update`, `update_prompt`, `restore`, `undo` and `redo` (design §6.4, line 513). Reject an empty or whitespace-only reason before mutation. Through the consumer-side `DefinitionStore` port, compare the expected ID with the current version and write the new document, version and history together as one atomic conditional operation. A stale ID returns a conflict. Competing edits based on the same version can produce at most one successful write.

In `tests/definition_edits.rs`, run `definition_edit_update`, `definition_edit_update_prompt`, `definition_edit_restore`, `definition_edit_undo` and `definition_edit_redo` through their respective public methods using an in-memory store. Give each case valid history and a valid target for that operation, including redo history for redo. A valid edit with a nonblank reason and current ID v1 advances to v2. Capture the entire current document, version ID and ordered history at v2. Retry with stale v1 and a valid reason, then with current v2 and a whitespace-only reason. Assert the stale call reports a version conflict and the blank-reason call reports invalid input. Each rejection preserves the captured content, current ID and ordered history exactly.

Run `cargo nextest run -p noko-registry --locked --offline -E 'test(/^definition_edit_/)'` with the §5 environment and evidence procedure. Retain the complete log, exit status 0 and executed count covering all five named tests, in addition to the full scoped suite.

### Write Ownership

- **writePaths**: `crates/core/noko-registry/src`, `crates/core/noko-registry/tests`, `impl-plans/active/p5-06-noko-registry.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT import `noko-pkg`, `noko-work`, `noko-retention`, `noko-memory`, `noko-store-sqlite`, `noko-sqlitex`, `rusqlite`, or any Layer 3/5 crate (`noko-graphql`, `noko-events`, `noko-bot`, `noko-ask`, `noko-plugin`).
- Do NOT edit `Cargo.toml`, `Cargo.lock`, `crates/core/noko-registry/Cargo.toml`, `crates/core/noko-dirtxn/`, `AGENTS.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT rebase execution-bearing mutable workflow paths onto the live mutable directory, and NEVER seal `Arc<PinnedExecutionRoot>` with data-only `seal_readonly` (`0444` strips execute bits — MUST use `noko_fsafe::Root::seal_execution_readonly`).
- Do NOT allow a higher-precedence package with `DigestMismatch` to fall through to a lower-precedence shadow.
- Do NOT call `std::env::var`, `SystemTime::now()`, or `Utc::now()` in `src/`; use injected `EnvMap` and `Arc<dyn Clock>`.
- Do NOT exceed 1,000 lines in any `.rs` file; keep `[lints] workspace = true` (`unsafe_code = "forbid"`).

---

## 2. Repository Patterns to Follow

- `noko-dirtxn` pinned roots, detached containers, and recovery decision functions: `crates/core/noko-dirtxn/src/{pinfs,dirtxn}/`.
- `noko-fsafe` execution seal & removal: `crates/foundation/noko-fsafe/src/ops.rs:{seal_execution_readonly, remove_sealed_tree}`.
- `noko-flock` explicit `HeldToken`: `crates/foundation/noko-flock/src/lib.rs`.
- `noko-cron` / `noko-routine` validation: `crates/foundation/noko-cron/src/lib.rs`, `crates/foundation/noko-routine/src/lib.rs`.
- Formal specifications: `formal/NokoSpec/Runtime/PkgRegistryResolve.lean`, `formal/NokoSpec/Runtime/DirTxnAtomicity.lean`.

---

## 3. Deliverables and Contracts

### 3.1 Core Infrastructure (`src/{lib.rs,error.rs,package_view.rs,reglock.rs,activation.rs}`)
- `package_view.rs`: `PackageManifestView` (name, version, kind, workflow entries, verified integrity digest status, plugin action views) consumed by `bundle`/`catalog` and produced by `noko-pkg`.
- `reglock.rs`: `Held` wrapping `noko_flock::HeldToken` enforcing strict `Catalog < Activation < sorted origin_ids` order, returning `RegistryError::LockOrderViolation` on out-of-order acquisition; idempotent when already held.
- `activation.rs`: `OriginId::derive(scope, source_kind, provenance, name, workflow_id, canonical_locator)` (`"wfo_" + sha256hex` with `0x1F` separator), `ActivationStore` reading without creating dirs and writing atomically under `Held::activation()`.

### 3.2 History & Bundle Loader (`src/wfhistory/*`, `src/bundle/*`)
- `wfhistory/{mod.rs,chunks.rs,identity.rs,inventory.rs,snapshots.rs}`: Splitmix64 256-entry Gear CDC (`len >= 2048 && (rolling & 0x1fff == 0 || len == 16384)`, `"sha256-chunks-v1"`), `BundleIdentity`, `HistoryRoot` (disjoint from `ownership_root`, no symlinks, contained in scope root), ownership traversal + `.noko-shared-nodes` (reading legacy `.riela-shared-nodes`), immutable snapshots & chunk store (`0444`/`0555`, schema 1 & 2 reads, pagination `1..=1000`, non-overwriting restore, never repairs corrupt chunks).
- `bundle/{mod.rs,loader.rs,extends.rs,noderef.rs}`: `ResolvedBundle`, containment (except `Direct`), `AuthoredOverlay`, `extends` cycle detection (`<id>@<canonicalDir>`), cross-workflow `nodeRef` (`^[a-z0-9][a-z0-9-]{1,63}$`, cycle detection `a:b -> c:d`, local-wins merge, `SharedNodeActivationPolicy` against live root while reading files from detached snapshots).

### 3.3 Mutable Registry, Catalog, Coordinator, Service, Compact (`src/{mutable/*,catalog/*,coordinator/*,service/*,compact.rs}`)
- `mutable/{mod.rs,store.rs,recovery.rs,pinned_exec.rs}`: unified safe workflow ID validation `^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$` (excluding `.registry-state`; legacy entries readable), 5-phase journaled replace/delete + fail-closed recovery (`decide_mutable_recovery` / `decide_mutable_deletion_recovery` from `noko-dirtxn`), `Arc<PinnedExecutionRoot>` wrapping `seal_execution_readonly`-sealed detached snapshot (`0500` dirs, `0500` owner-executable files, `0400` non-executable files; `Drop` cleans via `remove_sealed_tree` unless txn marker exists), and `open_pinned_for_execution(origin_id, expected_mutable_registry_digest, expected_definition_revision)` returning `RevisionChangedBeforeLaunch` on drift.
- `catalog/{mod.rs,workflow.rs,plugin.rs}`: deterministic workflow resolution (`0 ProjectAuthored < 1 UserAuthored < 2 ProjectPackage < 3 UserPackage < 4 UserMutable < 5 Direct`, scope filters, `INVALID_ORIGIN`, `WORKFLOW_DEACTIVATED`, fail-closed `DigestMismatch`) and D20 plugin resolution (`0 ProjectPlugin < 1 UserPlugin < 2 EmbeddedOfficialManifest`, `noko/<name>` & legacy `riela/<name>`, `PluginDisabled`, `ExcludedStandaloneOnly` for `noko/apple-*`/`riela/apple-*`, `DigestMismatch`, `AmbiguousBinding`, pinned executable independent of runtime args, `effective_scopes = manifest.host_scopes ∩ caller_policy_ceiling`).
- `coordinator/{mod.rs,consolidate.rs}`, `service/{mod.rs,editor_settings.rs}`, `compact.rs`: `Catalog -> Activation` lock order, 4-phase consolidation + fail-closed recovery (`decide_consolidation_recovery`), inside-lock + detached-copy `expected_definition_revision` CAS (`REGISTRY_CONFLICT`, 512 KiB cap), `EditorNodeSettings` copy-on-write (`asset_revision`, web redaction), and `CompactCatalog` (`specialist-catalog.json`, streaming `ClosureRevision` `<= 512` regular files, cursor pagination `1..=200`).

### 3.4 Zero-SQL Service Facades (`src/{definition/*,routine/mod.rs,gqlprovider/*}`)
- `definition/{mod.rs,patch.rs,drift.rs,service.rs}`: `DefinitionStore` trait, strict RFC 6902 JSON Patch (`add|remove|replace|test`, RFC 6901 `~0`/`~1`, no leading-zero array indices, root `remove` rejected), canonical `Document` (`formatVersion: 1`), `classify_drift`, `sync_from_source_if_untouched` (`"service-auto-sync"`), `seed_if_absent`, `import_definition`, `update`/`update_prompt`/`restore`/`undo`/`redo`, `diff`, `prune`/`purge_history`, atomic `export`.
- `routine/mod.rs`: `RoutineStore` + `Activator` traits + optional `bot_exists`, atomic SQLite + `<event_root>/sources/<id>-cron.json` + `bindings/<id>-binding.json` with rollback on partial failure, 3-key surgical `set_overlap_policy`, `complete`.
- `gqlprovider/{mod.rs,retain.rs}`: Phase 6 traits, web-principal guard (user scope + `origin_id`, inline `<= 512 KiB`, mandatory `expected_definition_revision`, denies `consolidate`), constant-time `subtle::ConstantTimeEq` HMAC-SHA256 `$nokoRetain` (accepts `$rielaRetain`) bound to `principal_id || 0x00 || origin_id || 0x00 || revision || 0x00 || pointer || 0x00 || sha256(canonical(value))`, `/nodes` & `/steps` ID rebinding, Ask `authoring_projection`.

---

### T5 production consumer contracts

- Definition adapters implement `DefinitionLifecycleStore: DefinitionStore`. Persist the document, version, ordered history, cursor, source baseline, pins, audit and generation in one transaction. `ConditionalLifecycle.expected == None` is create-if-absent. Preserve the last-source baseline during ordinary edits and increment the generation for all state and pin changes. For restore and undo/redo, resolve `ConditionalEdit::checked_cursor` inside the same transaction as the head comparison and conditional write. Load a complete pinned bundle with `BundleSource::with_definition_capture()`, then call `Document::from_bundle`. Supply that same context for the complete authored overlay through `DefinitionService::with_authored_resolver`.
- `DefinitionService::export` publishes new directories under a pinned parent using an exclusive rename and reports a post-publication sync failure as `ExportError::PublishedNotSynced`. Existing-source overwrite requires explicit opt-in and an authorized `AtomicSourceExporter::replace_authored(&Root, &[ExportFile])` adapter that commits the whole authored change under the exact source transaction lock and preserves unrelated files. The production consumer must provide that adapter for this mode.
- Routine adapters implement `RoutineStore::compare_write(&mut self, id: &str, expected: Option<&RoutineRecord>, replacement: Option<&RoutineRecord>) -> Result<(), String>` as an atomic compare-and-write in the owning storage transaction. A conflict preserves the stored record. The registry coordinates the corresponding event files and rolls back safe preimages. The `Activator` port handles opt-in workflow deactivation after completion.

- The Phase 6 GraphQL and Phase 7 Ask consumers use the `GraphqlRegistryProvider` contract and the `WebRegistryProvider` implementation in `src/gqlprovider/provider.rs`. Web lists are metadata-only and user-mutable. Individual operations use the exact origin and raw revision, and activation also checks the expected active state. Construction supplies the authenticated principal, retain key and redactor. `WebRegistryProvider::ask` selects the fixed Ask principal and authorized authoring projection. Native hosts keep the existing registry consolidation modes outside the web and Ask providers.

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - `PinnedExecutionRoot` MUST preserve execute bits (`0755 -> 0500`) while keeping non-executable files `0400` and directories `0500`.
  - Use `subtle::ConstantTimeEq` (via `ring::hmac::verify` or constant-time digest compare) for `$nokoRetain` verification — never `==` on raw MAC slices.
  - Keep `noko-registry` 100% SQLite-free (even in `[dev-dependencies]` use in-memory fake `DefinitionStore` / `RoutineStore` implementations!).
- **Required test cases (`crates/core/noko-registry/tests/*.rs`, input -> expected)**:
  - **Lock hierarchy & activation**: acquiring `Catalog` while holding `Activation`, or unsorted `origin_id` acquisition -> `LockOrderViolation`; read activation on missing state dir -> `Active` without creating dir.
  - **Mutable `PinnedExecutionRoot` (`W6-DES-05`, `D21-W6-09`)**: resolve mutable R1 containing `0755` script and `0644` asset -> sealed `0500` executable (runnable) and `0400` asset; concurrently replace live registry with R2 -> immediate execution sees R1 only; deferred `open_pinned_for_execution` with R1 digest fails closed (`RevisionChangedBeforeLaunch`); deferred open while R1 unchanged returns `0500`/`0400` sealed snapshot; invalid ID `.bad` or `../x` rejected on new registration.
  - **Workflow & D20 plugin resolution (`PkgRegistryResolve.lean`)**: permutation invariance; rank precedence `0..5` and `0..2`; higher-precedence package `DigestMismatch` fails closed (zero fallthrough to valid lower shadow); disabled plugin in higher scope fails closed (`PluginDisabled`); two enabled plugins binding same `workflow_id` -> `AmbiguousBinding`; `noko/apple-mail` & `riela/apple-notes` -> `ExcludedStandaloneOnly`; runtime args never alter pinned executable or exceed `policyCeiling`.
  - **History, bundle, consolidation, service, definition, routine, `$nokoRetain`**: Gear CDC round-trip + corrupt chunk rejection (never auto-repaired); `extends` & `nodeRef` cycle detection; consolidation crash recovery digest mismatch -> fail-closed; `expected_definition_revision` mismatch -> `REGISTRY_CONFLICT`; RFC 6902 patch leading-zero index & root `remove` rejected; routine partial-failure rollback; `$nokoRetain` / `$rielaRetain` round-trip, `/nodes` ID rebinding, and tamper rejection.

---

## 5. Verification Commands and Completion Criteria

Use `.claude/agents/rust-coding.md` and `.codex/skills/rust-coding-standards/SKILL.md` for implementation. Invoke `.claude/agents/check-and-test-after-modify.md` after Rust changes. For each edit, freshly read the target and record its SHA-256 (or absence), expected edit and path in an immutable task-local intent snapshot. Check the preimage immediately before writing and record the postimage hash afterwards. On drift, preserve both intents, reread current source and reconcile serially after join before repeating affected checks. Keep these snapshots and command logs under this plan's evidence directory in `target/`.

Run in the foreground from the worktree root. Export this environment in each command shell:

- `CARGO_TERM_QUIET=true`, `RUSTC_WRAPPER=sccache`, `CARGO_TARGET_DIR="$PWD/target"`
- `CARGO_HOME=/Users/taco/gits/tacogips/noko/.mise/cache/cargo`, `SCCACHE_DIR=/Users/taco/gits/tacogips/noko/.mise/cache/sccache`
- `NEXTEST_STATUS_LEVEL=fail`, `NEXTEST_FAILURE_OUTPUT=immediate-final`, `NEXTEST_HIDE_PROGRESS_BAR=1`

For every command retain complete stdout/stderr under `target/IMPL-05-CONT/p5-06-noko-registry/` with a distinct log per run. Record the command, final process exit status and log path. Formatting must show clean owned files, Clippy must typecheck all owned targets with zero warnings, and nextest must report a **positive executed count** for the scoped crate and a passing architecture suite. A partial log or an empty test run cannot satisfy acceptance.

- `CARGO_TERM_QUIET=true cargo fmt -p noko-registry -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-registry --all-targets --locked --offline -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-registry --locked --offline`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest --locked --offline`

### Completion Criteria
- [x] The five public definition-edit regressions demonstrate atomic version checks and nonblank reasons, with complete content and ordered history preserved on rejection.
- [x] All `noko-registry` modules (T3–T5) implemented under `unsafe_code = "forbid"` with zero SQL and every `.rs` file `< 1000` lines
- [x] All `PkgRegistryResolve.lean`, `DirTxnAtomicity.lean`, `D20`, `D16`, and `D21-W6-09` regressions pass
- [x] All verification commands exit `0` and Progress Log updated
- [x] Record every §§1, 3 and 4 requirement and each completion item against a normal public entry point, a named regression with its observed result, and the corresponding Lean definition/theorem where modeled. Explain filesystem and other integration assertions outside the model. Keep the coverage record with the task-local evidence.
- [x] Independent defensive source review confirms the public paths enforce the contracts. Fix findings, repeat the relevant checks, and record the final logs and positive executed count in this plan's progress log.

---

## 6. Progress Log

Update only this plan's progress after each session with completed and pending tasks, named tests, counts, findings, fixes, exit statuses and evidence paths. The runner owns local Git commits and the AGENTS.md Git Email Privacy Gate. At serial integration, verify both waves together with `cargo fmt -- --check`, `cargo clippy --all-targets --locked -- -D warnings`, `cargo nextest run -p noko-archtest --locked --offline`, and `cargo nextest run --locked` in the declared environment. Check every repository Rust source for fewer than 1000 lines, including new files. Reconcile any drift and reverify fixes before updating Phase 5 progress and `impl-plans/HANDOVER.md`; the workflow's `plan-archive` node moves the two completed plans to `impl-plans/completed/`.

### Session: 2026-11-29 (IMPL-05 Step 4 Plan Creation)
**Tasks Completed**: Authored Wave 4 `noko-registry` implementation plan.
**Notes**: Depends on `p5-05-noko-dirtxn`.

### Session: 2026-11-29 (IMPL-05-CONT checkpoint planning)

Checkpoint wave 1 is planned. Implementation, public-entry tests and independent review are pending.

### Session: 2026-11-29 (IMPL-05-CONT registry implementation)

Implemented an initial registry-owned package view and deterministic workflow/plugin catalog seam, with two public catalog tests. T3–T5 remain incomplete; definition edit regressions and the other required modules are pending. Independent initial verification: clippy exited 0, registry nextest passed 2 tests, architecture nextest passed 28 tests, fmt exited 1 on test import ordering, and the definition filter exited 4 with zero tests. Logs: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/verify-{fmt,clippy,registry,archtest,definition}.log`. These results precede any subsequent edits and are not completion evidence.

Added conditional definition edit primitives and five named regressions, reglock, activation and a standalone mutable ID validator. Independent final-source checks all exited 0: fmt and clippy; registry nextest 12 passed; architecture nextest 28 passed; definition filter 5 passed. Complete logs: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/verify5-{fmt,clippy,registry,archtest,definition}.log`. The previous activation fixture failures were resolved by canonicalizing temporary roots while retaining a symlink rejection test. Most T3–T5 modules and required integration regressions remain pending. The history chunk format specifies a Splitmix64 gear table without an initial seed or reference table; an authoritative value is needed before producing a compatible persisted writer. Formal review and integration remain pending.

## Amendment 2026-11-29 (blocked-wave-scope-or-contract, round 1)

**Decision and ownership.** Resume T3’s `sha256-chunks-v1` compatibility work under design §6.2. The authority for the table and split is `WorkflowSnapshotChunks.gear` and `WorkflowSnapshotChunks.split` in `Sources/RielaWorkflowRegistry/WorkflowSnapshotChunks.swift` at Riela commit `1ef4e014f076884356fb6bab608ac72bef31b64c`. This amendment assigns the splitter to `crates/core/noko-registry/src/wfhistory/chunks.rs` and its public regression to `crates/core/noko-registry/tests/history_chunks.rs`, both already owned by p5-06.

**Table and split.** Derive each of the 256 entries independently from its unsigned byte index `i`. All arithmetic wraps modulo 2^64 and right shifts are logical. Start each entry at `x = i + 0x9e3779b97f4a7c15`. Replace `x` with `(x ^ (x >> 30)) * 0xbf58476d1ce4e5b9`, then with `(x ^ (x >> 27)) * 0x94d049bb133111eb`. The entry is `x ^ (x >> 31)`. There is no evolving seed across entries. Entries 0, 1 and 255 are `e220a8397b1dcdaf`, `910a2dec89025cc1` and `338c507146283fb4`. SHA-256 over the 256 unsigned 64-bit words, serialized big-endian in index order, is `ca301dd7f08f4ec4fd71001e0de91ea3c29abd83ac647af537172f0a7485b0e5`.

Begin each chunk with a zero rolling value. Append the byte and compute `rolling = (rolling << 1) + gear[byte]` modulo 2^64. Cut after that byte when the chunk has at least 2048 bytes and either its rolling value has low 13 bits zero or its length is 16384. Reset length and rolling value after every cut. At EOF emit only a nonempty remainder. Empty input and a cut on the final byte add no trailing chunk.

**Independent acceptance fixture.** In `history_chunks_reference`, use a benign history-owned file containing 16384 zero bytes followed by the concatenated 32-byte raw SHA-256 digests of counters 0 through 1023 inclusive, each counter encoded as four unsigned big-endian bytes. The input is 49152 bytes with SHA-256 `4421ecf9d278ad70b739a7df9cdc9b35d78fe93ed3530250bd4ec90fc11116ab`. The reference produced ordered lengths 16384, 9827, 2461, 10204, 3276 and 7000. Their respective SHA-256 identities are:

| Length | SHA-256 |
|---:|---|
| 16384 | `4fe7b59af6de3b665b67788cc2f99892ab827efae3a467342b3bb4e3bc8e5bfe` |
| 9827 | `fa7d85ebc0b0e00a5adf63399225858b494521c2b2c89d1fcbf23809a2853382` |
| 2461 | `dbfb898f27efa6aa1116ce19bfdf66556a8ec1ec016501d5462578f3894b2708` |
| 10204 | `b28417a81714f761a2d7302db200279d002829f8a2918132663c6f63cfb19207` |
| 3276 | `3ba6416428b8a5eac48177060754090e79e530bd79498ed6994dec930b5c012e` |
| 7000 | `6b1cf9abf8fd75ab1d9269db5cdc61097509ad81a3087c1702a5896c95e1b364` |

Use the public schema-2 snapshot writer. Inspect the persisted chunk list for this file and compare format, byte count, all six ordered SHA-256 identities and the sizes of the referenced immutable chunks against the fixture. Use the normal verified reader to reconstruct the exact input and check the whole-object digest. Retain the existing corruption behavior: an existing corrupt chunk causes an integrity failure and its bytes remain untouched.

Run `cargo nextest run -p noko-registry --locked --offline -E 'test(=history_chunks_reference)'` with the §5 environment. Record exit zero, one executed passing test and its complete task-local log. Carry its result into the existing independent review and full registry suite.

### Session: 2026-11-29 (round 1 partial continuation)

The amendment resolves the previous Gear-table dependency: the reference algorithm and golden fixture are specified. Added a partial history chunk codec and a shared-node resolution seam; neither completes its surrounding public snapshot or bundle contract. Full schema-2 snapshot persistence and verified read, history golden regression, bundle loading, mutable transactions, consolidation, service facades, and the full plan/Lean coverage audit remain pending. This session does not constitute plan completion or formal review. See task-local verification logs for current command results.

Independent final-source round 2: fmt and clippy exited 0; registry nextest passed 14 tests, architecture nextest passed 28 tests, and the definition filter passed 5 tests. The required `history_chunks_reference` filter exited 4 with zero tests: the public schema-2 writer and regression remain absent. Complete logs and exit files: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/independent-round2/`. The initial formatting failure was corrected before this round.

### Session: 2026-11-29 (Gear table reference check)

Added `gear_table_matches_pinned_reference`, checking the three pinned Gear entries and the digest of all 256 big-endian words. Independent post-modification verification: fmt and clippy exited 0; registry nextest passed 15 tests, architecture nextest passed 28, and definition filter passed 5. The required `history_chunks_reference` filter exited 4 with zero tests because the public schema-2 writer and test remain absent. Complete logs and exit files: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/independent-gear/`. Snapshot persistence, most T3–T5 contracts, the complete Lean coverage audit, and independent review of their implementation remain pending.

### Session: 2026-11-29 (focused snapshot continuation)

Added a partial single-file schema-2 snapshot writer and reader and the public `history_chunks_reference` fixture while preserving the codec regression. Independent review found ownership and inventory, multi-file topology, bundle integrity, schema-1 reads, pagination, restore, and history-root containment/disjointness still missing. The fixture currently fails: private staging sealed by the available pinned filesystem API produces `0400`/`0500`, while design §6.2 requires `0444`/`0555`. The design-named private staging primitive is absent; an authorized foundation primitive or design amendment is needed before safe publication can meet the contract.

Independent final-source verification in `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/independent-focused-20261129-2/`: fmt and clippy exit 0; registry nextest exits 100 (15 passed, 1 failed); architecture nextest exits 0 (28 passed); definition filter exits 0 (5 passed); exact history filter exits 100 (1 failed). Complete command logs and exit files are in that directory. Prior attempts are retained in `independent-focused-20261129-1/`. No completion criteria were advanced; all broader registry work remains pending.

### Session: 2026-11-29 (private wrapper staging repair)

Implemented a verified owner-only staging wrapper containing a public-mode payload, sealed and verified before exclusive publication, with wrapper cleanup and concurrent chunk-winner verification. Reader checks now reject special permission bits, unexpected types, and hard links. The previous claim that nested relative rename is unavailable was incorrect: the API supports it. However, on this macOS host, moving the sealed `0555` payload across directory parents fails with `EACCES`; a separate local filesystem reproduction confirmed that same-parent rename succeeds and cross-parent rename fails. A compatible immutable publication mechanism or design amendment is required; no foundation files were changed.

Independent final-source verification: exact history filter exited 100 (1 run, 1 failed); fmt and clippy exited 0; registry nextest exited 100 (16 run, 15 passed, 1 failed); architecture nextest exited 0 (28 passed); definition filter exited 0 (5 passed). Complete logs and exit files are under `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/independent-staging-fix-20261129/` with `-v2` names. Independent review confirmed reader metadata checks and the benign fixture, but the failed publication prevents completing the required regression. The remaining §3.2 and broader T3–T5 requirements, coverage audit, and completion criteria remain open.


### Session: 2026-11-29 (private same-parent publication)

Changed snapshot and chunk publication to stage sealed siblings in verified owner-only `0700` publish parents, using same-parent exclusive rename, cleanup on failure and verification of concurrent chunk winners. Existing nonprivate parents are rejected for writes without chmod; reads remain available. Added `history_publish_rejects_nonprivate_parents_without_blocking_reads` and retained both history reference tests.

Independent final-source verification: exact `history_chunks_reference` filter exited 0 (1 passed); fmt and clippy exited 0; registry nextest exited 0 (17 passed); architecture nextest exited 0 (28 passed); definition filter exited 0 (5 passed). Complete logs are in `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/verification-sibling-20261129/final-{history,fmt,clippy,registry,archtest,definition}.log`; observed exit statuses are recorded above. The prior cross-parent failure is superseded. Source edit preimages and intent are in `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/sibling-implementation-20261129/`.

This is partial progress: ownership inventory, multi-file topology and bundle digest verification, schema-1 reads, pagination, restore, history-root containment, and broader T3–T5 contracts and coverage audit remain pending. No completion criteria were advanced. Formal review remains downstream.

### Session: 2026-11-29 (registry contract audit)

No Rust source was modified. Review confirmed that `SnapshotStore::open` still accepts a caller-asserted root; history-root containment, symlink rejection and disjointness must be enforced through the production store, not merely a standalone validator. The previously recorded incomplete T3–T5 work and coverage audit remain open. The design's package-local read-only opener exception resolves the earlier design finding and belongs to the downstream package wave. Current scoped verification is recorded in the task-local independent audit logs; no completion criteria were advanced.

Independent scoped verification on the current source: fmt and clippy exited 0; registry nextest exited 0 (17 passed), architecture nextest exited 0 (28 passed), definition edits exited 0 (5 passed), and `history_chunks_reference` exited 0 (1 passed). Complete logs and exits: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/independent-current-20261129-a/`. These passing tests do not cover the outstanding requirements.

### Session: 2026-11-29 (registry implementation continuation)

Added history-store checks for absolute contained and disjoint roots, no-follow opens, and pinned identity revalidation, with public regressions for escape, overlap, symlinks and root replacement. Added partial compact card validation and cursor pagination, and a validated three-key routine overlap helper. These do not complete the corresponding modules: default history-root selection, full history inventory and snapshot operations, compact closure revision and persistence, and routine persistence/rollback remain pending, alongside the other T3–T5 contracts and coverage audit. No completion criteria were advanced.

Independent scoped verification exited 0: fmt, clippy, registry nextest (23 passed), architecture nextest (28 passed), definition filter (5 passed), and history reference (1 passed). Complete logs and exit files: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/continuation-verification-final/`. Formal review remains downstream.

Defensive review identified independently opened scope and history roots as an ancestor-swap risk. History now opens relative to the pinned scope and configured identities are rechecked; `history_scope_replacement_is_detected_before_store_operations` exercises replacement. Final-source independent rerun: fmt and clippy exit 0; registry 24 passed, architecture 28 passed, definition 5 passed, history reference 1 passed, all exit 0. Logs and exits: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/continuation-anchored-final/`. The outstanding implementation noted above remains incomplete.

### Session: 2026-11-29 (second registry continuation)

Added partial pinned bundle reads and authored overlays, ordered coordinator locking and a fail-closed consolidation recovery decision, and web guard and HMAC retain helpers. Defensive review corrected the retain digest input and added an independently calculated golden assertion. Legacy Riela's inspected handle implementation uses hexadecimal digest input; interoperability remains unresolved and requires review. Bundle inheritance and complete loading, actual consolidation transactions, retain expansion and ID rebinding, Ask projection, and other previously recorded T3–T5 requirements remain incomplete. No completion criteria were advanced.

Independent final-source checks exited 0: fmt and clippy; registry nextest 30 passed, architecture 28 passed, definition edits 5 passed, and history reference 1 passed. Complete logs and exits: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/second-continuation-final/`. These checks do not establish missing contracts or review acceptance.


### Session: 2026-11-29 (focused history identity)

Added `wfhistory::identity::BundleIdentity`, reference-compatible scope and source-kind serialization, and `shares_history_owner`; three direct tests cover authored contract revisions, exact package identity, and serialization. Identity is not yet constructed from the pinned workflow root or connected to the snapshot store. No completion criteria were advanced.

Remaining history work: pinned identity construction and ownership inventory including declared files, conventional extras and shared-node dependency cycles; production multi-file schema-2 manifest/object/chunk publication and verified reads including bundle digest and corrupt-content rejection; schema-1 reads; newest-first pagination; and non-overwriting restore. The broader T3–T5 deliverables and Lean coverage audit also remain open.

Independent final-source checks exited 0: fmt, clippy, registry nextest (33 passed), architecture nextest (28 passed), definition filter (5 passed), and `history_chunks_reference` (1 passed). Complete logs and exits are under `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/focused-identity-20261129/` with `final-` prefixes. The earlier formatting-only failure was corrected before this rerun. Formal review remains downstream.

### Session: 2026-11-29 (focused inventory blocked)

Prototyped ownership inventory and direct fixtures, but defensive review found that `noko-fsafe::Root::read_file` returns bytes without the identity and mode of the same opened descriptor. A swap-and-restore can associate bytes with unrelated inventoried metadata. The unsafe draft and tests were retracted; their contents, edit intentions, hashes, and failed prototype test log remain in `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/inventory-agent-20261129/`. No production Rust changes or completion criteria were retained or advanced. The prototype run executed two tests and both failed due to the macOS temporary path containing a symlink; they do not verify final source.

Resume with an authorized read-only descriptor-relative API returning bytes and same-descriptor identity/mode, or a reviewed detached-copy staging lifecycle. Foundation changes are outside this plan's write paths. Complete pinned ownership inventory, target validation and shared-node resolution, its direct tests, then integrate the production multi-file manifest/object writer and verified reader, including deduplication and corruption tests. Schema-1 reads, pagination, restore, broader T3–T5 deliverables and the plan-to-Lean coverage audit remain open.

Final-source checks after retracting the draft: fmt and clippy exited 0; registry nextest passed 33, architecture nextest passed 28, definition filter passed 5, and `history_chunks_reference` passed 1, all with zero failures and exit 0. Complete logs and exit files are under `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/postmodify-20261129-inventory-retracted/`. No inventory regression exists on final source. Formal review and workflow finalization remain downstream.

### Session: 2026-11-29 (detached ownership inventory)

Added a partial ownership inventory with descriptor-relative copy from the pinned root into a private detached container, explicit cleanup, original root identity revalidation, declared-file and directory traversal, conventional extras, sorted metadata and a bundle digest. Public tests cover nested declarations, executable metadata, unowned digest exclusion, traversal and symlink rejection. The first compile failure was corrected; prior logs are retained in `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/detached-inventory-20261129/checks/`.

This is not a complete history implementation: shared-node dependencies and cycles, reference compatibility of classification and canonical digest, production multi-file writer and verified reader, source drift verification, schema-1 reads, pagination and non-overwriting restore remain pending. The remaining T3–T5 requirements and Lean coverage audit also remain open; no completion criteria were advanced. Final scoped verification logs are under `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/detached-inventory-20261129/checks-mode/`. Formal review and workflow finalization remain downstream.

### Session: 2026-11-29 (inventory contract validation)

Compared the inventory to the local Riela workflow-history identity and canonical-coding references. Added validation of workflow identifiers, absolute ownership paths, package identity and mutability, file digests, and artifact kinds before computing a bundle digest, with direct invalid-input regressions. Final scoped verification is recorded under `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/inventory-validation-20261129/checks/`.

Inventory shared-node dependencies and cycle rejection, a reference digest golden fixture, production multi-file writer/reader and drift verification, schema-1 reads, pagination and restore remain pending, as do the other T3–T5 deliverables and Lean coverage audit. No completion criteria were advanced; formal review and workflow finalization remain downstream.

### Session: 2026-11-29 (schema-2 reference dependency)

The requested Swift history references and captured `design-docs/references/riela-source/runtime-libs.md` are unavailable in this checkout, and the pinned Riela commit is absent from the local Git object database. The accepted design specifies topology and chunking but does not specify the canonical manifest and object descriptor serialization. No Rust source was changed and no completion criteria were advanced. Provide the named reference files or an authoritative canonical schema and fixture before implementing the reference-compatible multi-file writer and reader. Source drift checks, topology and corruption regressions, schema-1 reads, pagination, restore, and remaining T3-T5 work remain pending. Required source verification was not run because implementation is blocked; prior logs do not establish this session as complete.


### Session: 2026-11-29 (pinned inventory recapture)

Added `BundleInventory::verify_unchanged`, recapturing through the pinned ownership root and comparing owned and unowned file content and metadata. `history_inventory_recapture_detects_source_drift` covers content, executable mode and unowned membership changes. This helper is not connected to `SnapshotStore` and does not establish publication-time drift protection. The local Swift schema references are now available, superseding the preceding reference dependency note.

Final-source fmt and clippy exited 0; registry nextest passed 37, architecture nextest passed 28, definition edits passed 5, exact history reference passed 1, and inventory filter passed 4. Complete logs: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/final-recapture-20261129/`. No completion criteria were advanced.

Production canonical multi-file schema-2 writing and verified reading, recapture at publication, shared-chunk deduplication and public roundtrip/corruption tests remain pending. Shared-node inventory, schema-1 reads, pagination, restore, other T3–T5 contracts and the plan-to-Lean audit also remain open. Formal review and workflow finalization are downstream.

### Session: 2026-11-29 (multi-file schema-2 public seam)

Added `SnapshotStore::publish_bundle` and `read_bundle` with inventory recapture, canonical manifest and object descriptors, shared chunk reuse, private exclusive publication, full content and topology validation, and current-owner checks. `history_bundle_multifile_roundtrip_and_corruption` exercises nested duplicate content, drift and corruption; `history_chunks_reference` exercises the multi-file API. The existing single-file API remains compatible. There is no higher-level production registry caller yet, so normal registry integration is still incomplete; the Rust canonical encoding has not been compared with a Swift-generated golden manifest. Schema-1, pagination, restore, shared-node inventory, remaining T3–T5 contracts and the plan-to-Lean audit remain open. No completion criteria were advanced. Formal review and workflow finalization remain downstream.

Final-source scoped verification exited 0: fmt, cargo check and clippy; registry nextest 38 passed; architecture nextest 28 passed; definition filter 5 passed; exact history reference 1 passed; multi-file regression 1 passed. Complete logs: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/post-check-final-20261129-b/`. An earlier clippy failure was corrected before this rerun.

### Session: 2026-11-29 (IMPL-05-CONT schema-1 history reads)

Extended `SnapshotStore::read_bundle` to accept schema 1 with omitted `storageFormat` or `raw-objects`, checking raw byte count and SHA-256 while retaining canonical manifest, owner, digest, mode and topology validation. `history_bundle_schema1_raw_objects` exercises both forms and corrupt-object rejection without repair. Its fixture derives from the Rust writer; an independent Swift golden remains unverified. The first Clippy run found a style lint, corrected before final verification.

Final-source checks in `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/schema1-final-check-rerun/`: fmt and Clippy exit 0; registry nextest 39/39, architecture 28/28, exact history chunks 1/1, definition edits 5/5, schema-1 1/1, all exit 0. No completion criteria advanced. The next integration entry point is the mutable registry replace/delete flows (§6.3), which must invoke before/after history snapshots. Shared-node inventory, history pagination and non-overwriting restore, production registry integration, remaining T3–T5 modules and the plan-to-Lean audit remain open. Formal review and workflow finalization remain downstream.

### Session: 2026-11-29 (history pagination and restore)

Added `SnapshotStore::list_bundles` with verified newest-first ordering, exclusive cursor and limits, and `restore_bundle` with private staged exclusive publication, executable modes and exclusion of current and legacy shared-node paths. The destination parent must be owner-private (`0700`). Public regression covers ordering, empty listing, cursor and bounds, corruption, symlink and existing destination rejection, and cleanup. Independent Swift-generated schema-1 and schema-2 manifest bytes, sidecars and bundle digest are checked by `history_swift_golden_manifests`.

Final-source fmt and clippy exited 0; registry nextest passed 41, architecture 28, definition filter 5, exact history reference 1, operations 1 and Swift golden 1. Complete logs: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/post-check-pagination-20261129/`. No overall completion criteria advanced. Shared-node inventory, mutable registry integration, remaining T3–T5 contracts and the plan-to-Lean audit remain open. Formal review and workflow finalization remain downstream.

### Session: 2026-11-29 (shared-node capture and root selection)

Added detached shared-node dependency capture, recursive cycle detection, virtual path metadata, and recapture of dependency content and executable mode. Added a public selector for existing history roots with scope selection, current/legacy defaults, recorded/configured precedence, identifier validation and the pinned store opener. Tests exercise nested dependencies, drift, cycles, selection and unsafe paths. The selector currently requires the selected history directory to exist; creation of a new default history root remains open. Shared dependency handling still needs production snapshot-path and mode-drift/legacy virtual-path regressions and further review of dependency-root identity under replacement. No overall completion criteria advanced. Mutable registry wiring, other T3–T5 requirements and the plan-to-Lean audit remain open.

Final-source scoped verification: fmt and clippy exited 0; registry nextest passed 44, architecture nextest passed 28, exact history chunks passed 1, and history filter passed 17. Complete logs: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/shared-final-verification/` with `-final` names. The initial fmt check failed and was corrected before this rerun. Formal review and workflow finalization remain downstream.

### Session: 2026-11-29 (bundle inheritance seam)

Added `bundle::extends::resolve_workflow` and `BundleLayer` for caller-selected readers and typed `noko_workflow::inherit::resolve_extends` merging. It rejects mismatched IDs and cycles; the public overlay regression exercises merge, mismatch, missing parent and cycle. Caller-supplied directory identity is not independently pinned or validated as canonical; the seam is not yet a production `ResolvedBundle` loader. Asset and prompt materialization, live activation versus detached reads, node references, package view, scope containment, and production integration remain open. T4–T5 and the plan-to-Lean coverage audit remain open; no completion criteria were advanced.

Final-source fmt and clippy exited 0; registry nextest passed 45, architecture nextest passed 28, inheritance passed 1, history reference passed 1 and definition edits passed 5. Logs: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/bundle-inheritance-20261129/final-checks/`. Earlier formatting failure was corrected. Formal review and workflow finalization remain downstream.

### Session: 2026-11-29 (resolved bundle asset loader)

Added a public `bundle::resolved::load_bundle` path with pinned scoped and direct readers, typed inheritance, layer-specific external node and prompt reads, package view, exclusive overlays, and shared-node activation checks. Public regressions cover inherited asset provenance, overlay no-fallback, inactive shared-node access, and rejection of unsupported shared prompt files. Shared-node prompt assets are currently rejected rather than hydrated from their detached source; complete that source-aware loading, normal scoped disk regression, and remaining T3–T5 contracts and Lean coverage audit before acceptance. No completion criteria advanced.

Final-source verification logs are under `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/resolved-loader-final-20261129/`. Formal review and workflow finalization remain downstream.

Final-source fmt and clippy exited 0; registry nextest passed 48, architecture nextest passed 28, definition filter passed 5, exact history filter passed 1, and resolved bundle tests passed 3, all with zero failures. Earlier pre-format fmt failed and was corrected.


### Session: 2026-11-29 (mutable pinned access, partial)

Added a pinned-root bundle source and a public mutable accessor with catalog and origin locks, detached full-registry capture excluding `.registry-state`, a dependency-inclusive digest recheck, deferred revision guard, and a retained sealed handle. Public tests cover live directory replacement, retained snapshot bytes and modes, deferred unchanged and changed revisions, transaction-marker preservation, and fail-closed unsupported execution and shared payloads. All completion criteria remain open.

Self-review found that path-based executable launch could be redirected by replacing a detached directory entry. No descriptor-anchored launch interface was found in the current foundation or bundle API; command and container workflows therefore fail closed. Shared-node prompt and executable asset provenance remains unsupported. Implement safe pinned execution, legacy-read compatibility, journaled replace/delete and recovery, before/after history capture, the remaining T3–T5 contracts and the plan-to-Lean audit before acceptance. Formal review and workflow finalization remain downstream.

Final-source verification in `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/verify-mutable-20261129-f/`: fmt, check and clippy exit 0; registry 53/53, architecture 28/28, history reference 1/1, definition edits 5/5, pinned loader 1/1 and mutable execution 4/4, all exit 0. Prior draft checks and superseded failures remain in adjacent evidence directories.

### Session: 2026-11-29 (pinned mutable execution binding)

Bound direct and inherited command and container asset paths to their originating sealed detached layer, with descriptor-relative type, ownership, execute-bit and path checks. The public mutable execution regression launches the R1 script after replacement by R2 and rejects old deferred revisions; an inherited command and unsafe paths are also exercised. Shared-node command and prompt-file assets remain fail-closed because the shared adapter does not expose the originating pinned reader; shared provenance and its positive execution tests remain required. Journaled replace/delete, recovery, before/after history capture, other T3–T5 work and the Lean coverage audit remain open. No overall completion criteria advanced.

Final-source verification: fmt, check and clippy exited 0; registry nextest passed 54, architecture nextest passed 28 (one leaky report), exact history passed 1, mutable execution passed 5 and definition edits passed 5, all with zero failures. Complete logs: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/verification-pinned-bind-20261129/`. Formal review and workflow finalization remain downstream.

### Session: 2026-11-29 (deferred lookup lock ordering)

Moved deferred origin lookup under the catalog lock and pending-transaction check; the origin lock and pinned capture remain protected. `mutable_deferred_lookup_acquires_catalog_lock_first` exercises contention through the public API. The existing R1 execution test still uses an out-of-band replacement and does not verify journaled replacement. Public journaled replace/delete, authenticated five-phase recovery, durable activation removal, before/after history and first-writer history initialization remain unimplemented; also retain the shared-node provenance and remaining T3–T5 and Lean coverage obligations. No completion criteria advanced.

Final-source fmt, check and clippy exited 0; registry nextest passed 55, architecture 28, exact history 1, definition 5 and mutable execution/lock ordering 6, all with zero failures. Logs: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/t4-locked-lookup-final/`. Prior moving-source verification is superseded. Formal review and workflow finalization remain downstream.

### Session: 2026-11-29 — Mutable replacement continuation

Strengthened `tests/mutable_execution.rs` to check the sealed workflow directory mode and independently reject incorrect registry digest and definition revision. This existing test still replaces the live directory out of band; it does not establish normal journaled replacement. `MutableRegistry::replace`, authenticated five-phase durable replacement and restartable recovery on locked entry remain unimplemented. Before/after history, delete and activation clearing also remain pending. No completion criteria advanced. Verification results for this session are recorded in its task-local evidence directory; formal review and workflow finalization remain downstream.

Final-source fmt, check and clippy exited 0; registry nextest passed 55/55, architecture 28/28, exact history 1/1, definition edits 5/5 and mutable execution 5/5, all with zero failures. Complete logs are in `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/verify-agent-20261129/`. The modified test file has 251 lines. No normal replacement or interruption recovery regression exists yet.

### Session: 2026-11-29 (public mutable replacement)

Implemented public `MutableRegistry::replace` with validated staged authored workflows, checksummed phase records, exclusive backup and publication, and automatic locked recovery using authenticated filesystem observations. Recovery preflights pending records and supports repeatable restoration. Five public regressions cover R1 execution after R2 replacement, stale deferred access, reopening at both requested interruption phases, tampering, and unreachable state rejection. Before/after history and first-writer initialization, delete, activation clearing, shared-node provenance, remaining T3–T5 work and the complete plan-to-Lean audit remain pending; overall completion criteria remain open.

Independent stable-source checks exited 0: fmt and clippy; registry nextest 60/60, architecture 28/28, definition edits 5/5, exact history reference 1/1, and mutable replacement 5/5. LOC check reports maximum 405 lines. Complete logs: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/independent-final/`. Formal review and workflow finalization remain downstream.

### Session: 2026-11-29 (replacement integrity continuation)

Independent review identified that the transaction digest omitted permission metadata. Replacement recovery now authenticates the root and entry modes separately from the existing deferred-execution digest. `mutable_replace_recovery_preserves_permission_tampering` exercises backup, staging and published tree root and file changes and checks preservation on rejection. Records made by the earlier content-only transaction digest fail closed. Safe first-write history remains pending: the mutable constructor does not carry a history scope, the snapshot store requires an existing pinned ownership root, and repeatable after-snapshot recovery needs a durable design. Before/after history, delete, activation clearing, remaining T3–T5 contracts and the complete Lean coverage audit remain open.

Independent final-source checks exited 0: fmt, clippy, registry nextest 61/61, architecture 28/28, definition edits 5/5, exact history reference 1/1, mutable replacement 6/6 and LOC. Complete logs and exit statuses: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/independent-continuation-2/`. Formal review and workflow finalization remain downstream.

### Session: 2026-11-29 (repeatable restore continuation)

Added `mutable_replace_recovery_restarts_during_backup_restore`, which reconstructs the authenticated filesystem states immediately before and after the restore rename from an interrupted replacement and reopens each twice. It tests reachable interruption states without terminating a process at the rename. The plan-local coverage inventory at `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/coverage-continuation-2/coverage.md` maps entry points, regressions and Lean definitions and records missing contracts. First-write history, before/after integration, delete, activation clearing and remaining T3–T5 work remain pending; overall completion criteria remain open.

Independent final-source fmt and clippy exited 0; registry nextest 62/62, architecture 28/28, definition 5/5, exact history 1/1 and mutable replacement 7/7 passed, and LOC exited 0. Complete logs and statuses: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/independent-continuation-3/`. Formal review and workflow finalization remain downstream.


### Session: 2026-11-29 (recovery lock ordering)

Recovery authenticates all replacement journals before acquiring origin locks in lexical origin order under the catalog lock. Independent source review found no concrete issue with this change. Journaled delete and activation recovery, private record staging, restartable terminal cleanup, explicit history-home and before/after snapshot integration, interruption regressions, remaining T3–T5 contracts and the complete Lean audit remain open. No completion criteria advanced.

Current-source fmt and clippy exited 0; registry nextest 62/62, architecture 28/28, definition edits 5/5, history reference 1/1 and mutable replacement 7/7 passed; LOC exited 0 (largest file 405 lines). Complete logs and exit files: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/step6-lock-order/`. These checks do not establish the missing contracts. Formal review and workflow finalization remain downstream.


### Session: 2026-11-29 (record staging and activation capture continuation)

Replacement records now publish through private record staging and retain terminal journal evidence until artifacts are removed. Recovery initializes record staging for authenticated older journals; `mutable_replace_recovery_accepts_legacy_layout` exercises reopen. `ActivationStore::record` preserves the exact prior deactivation under its lock. A history helper exists in `mutable/history.rs` but is not declared, compiled, integrated or tested; it is not a delivered history contract.

Independent review found that interruption during recursive artifact removal leaves a partial tree that fails digest authentication and cannot resume cleanup. Delete, activation rollback/removal, transaction-bound snapshots, first-writer integration, public persistence-boundary tests, broader T3–T5 work and the Lean audit remain open. No completion criteria advanced.

Final-source independent checks exited 0: fmt, clippy, registry nextest 63/63, architecture 28/28, definition 5/5, history reference 1/1, activation 3/3 and replacement 8/8 (one leaky report), plus LOC (maximum 428 lines). Complete logs and statuses: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/continuation3-verification/`. These checks do not compile or establish the unintegrated history helper. Formal review and workflow finalization remain downstream.


### Session: 2026-11-29 (delete and history continuation)

Added journaled mutable delete, activation capture and recovery, pinned activation access, first-writer history selection and transaction-bound snapshots with selected root identity checks. Public tests exercise delete interruption, mismatched trees and history root replacement. Replacement captures before and after snapshots, including after-capture on recovery. Mutations require explicit `with_history_home`; the legacy constructor leaves history unconfigured because ambient environment access violates the architecture boundary. A production boundary must supply the user's home.

Retrying cleanup after interruption within recursive artifact removal remains blocked: registry-level inventory preflight cannot authenticate each entry at deletion time with the current `noko-fsafe` API. A safe foundation primitive or equivalent authorized mechanism is needed; see `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/rust-coding-replacement/cleanup-gap.txt`. Remaining work also includes full persistence-boundary coverage, production history-home wiring, remaining T3–T5 contracts and the Lean coverage audit. No overall completion criteria advanced.

Independent final-source fmt, clippy, registry nextest 71/71, architecture 28/28, definition 5/5, history reference 1/1, activation 4/4, replacement 9/9, delete 4/4, execution 6/6, and LOC exited 0. The architecture runner reported one leaky test; maximum file length was 600 lines. Logs and statuses: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/continuation5-verification/`. Prior continuation4 clippy and architecture failures were corrected and rerun. Formal review remains downstream.

### Session: 2026-11-29 (shared-node origin continuation)

Materialize each shared node layer before local-wins merging using its declaring detached reader; consume prompt-file fields and validate executable origins. Added public two-hop prompt, local override, pinned shared executable, activation-denial and unsafe-path regressions. The default shared source fails closed when asset origin is unavailable. Independent review found a material remaining gap: `MutableRegistry::open_inner` copies the full registry twice before the live activation callback, so inactive target bytes can be physically read during capture even though `Shared::load_node` checks activation first. Selective dependency capture must preserve revision and consistency guarantees. The denial regression establishes rejection before parsing, not before physical reads. Retryable partial recursive cleanup remains open as described above. Broader Phase 5 checklist and Lean coverage audit remain open; no overall completion criteria advanced. Formal review and finalization remain downstream.

Independent final-source verification exited 0: fmt, Clippy, registry nextest 75/75, architecture 28/28, definition edits 5/5, history reference 1/1, shared materialization 4/4, and LOC (maximum 600). Complete logs and exit files: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/independent-final-2/`. Earlier fmt and obsolete assertion failures were corrected; those runs do not establish final source. Passing tests do not resolve the physical-read ordering or cleanup gaps.

### Session: 2026-11-30 (IMPL-05-CONT registry service)

Added public revision-guarded `RegistryService::update_definition` and editor settings using journaled `MutableRegistry`, with live and detached revision checks, bounded assets, copy-on-write and redacted projection. Public `registry_service_` tests cover success, stale preservation, contention, copy-on-write and redaction (3 passed). Independent source review found no additional material issue in the changed paths. An initial editor fixture failed validation and was corrected to use `nodeRegistry`; the final tests passed.

Independent final-source checks all exited 0: scoped fmt and Clippy, registry nextest 78/78, architecture 28/28, definition edits 5/5, history chunks reference 1/1, and registry service 3/3. Complete logs and exit files are under `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/final-checks-unique-3/`.

Restartable recursive terminal cleanup remains open as recorded above. The full T3–T5 deliverables and plan-to-Lean coverage audit have not been established as complete; no overall completion criteria advanced. Formal review and finalization remain downstream.

### Session: 2026-11-30 (consolidation and compact continuation)

Added ordered coordinator origin locking and a contention regression. Added pinned closure revision computation and validated atomic compact catalog save/load, with reference encoding, mode, symlink, file-cap and cache tests. These are partial prerequisites: public journaled consolidation, initial replacement publication, lock-aware backend retirement and reopen recovery remain unimplemented. Compact refresh and selection are not connected to the registry and its cards do not yet carry the reference revision and provenance. Restartable recursive terminal cleanup remains open as recorded above. Full T3–T5 coverage and Lean audit remain incomplete; no overall completion criteria advanced.

Independent verification and current-source logs are recorded under `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/`. Formal review and workflow finalization remain downstream.

Final-source independent checks exited 0: fmt, Clippy, registry nextest 82/82, architecture 28/28, definition edits 5/5, history reference 1/1 and focused compact/coordinator 8/8. Complete logs and exit statuses: `tmp/impl-05-cont-pkg-registry/p5-06-noko-registry/independent-verify-20261130-sole-9371/`. These checks do not establish the missing public consolidation and compact integration contracts.

### Session: 2026-11-30 (restartable registry retirement)

Implemented a shared transaction-bound retirement protocol for replacement publication, replacement rollback and committed deletion. Authenticated terminal records retain directory identity and retirement path before exclusive rename; recovery preflights pending transactions and the private retirement namespace, synchronizes both parents and resumes cleanup by identity. Canonical older records remain readable. Public retirement regressions cover persisted proof, rename, partial descendant removal, absence, wrong identity, symlink and ambiguous topology for the applicable operations, including activation state.

Final scoped fmt and Clippy exited 0; registry nextest passed 87/87, architecture 28/28, definition edits 5/5, and history chunks reference 1/1. LOC checks passed for both crates (maxima 739 and 727 lines). Logs and statuses: `target/IMPL-05-CONT/p5-06-noko-registry/restartable-retirement/p5-06-noko-registry/verification/final-2/`. An initial invalid test fixture was corrected; its failed run remains in the preceding verification directory.

This closes the assigned restartable terminal cleanup work subject to independent review. Broader T3–T5 deliverables and the plan-to-Lean coverage audit remain open as recorded above; no overall plan completion criteria are advanced. Formal review and workflow finalization remain downstream.

### Session: 2026-11-30 (public consolidation implementation attempt)

The public consolidation lifecycle remains unimplemented. The coordinator currently supplies lock wrappers and a recovery decision reducer, while ordinary mutable operations acquire the catalog lock themselves. Completing this task requires integrated locked publication and retirement primitives, authenticated durable phase records, recovery on ordinary coordinated access, and public interruption, rollback, mismatch and reader-isolation tests. No Rust source was changed in this attempt and no completion criteria were advanced. Formal review remains downstream.

### Session: 2026-11-30 (shared locked mutable operations)

Added a catalog session that pins the registry and state roots, owns the existing catalog lock, and runs recovery on entry. Ordinary open, replacement and deletion use the same locked bodies; deletion carries an activation guard. A focused test exercises locked replacement and nested reads, public lock contention, and recovery on ordinary reopen. Existing state-permission error variants are retained. Full consolidation and first-install publication remain open; no overall T4 completion criteria are advanced. Formal review and finalization remain downstream.


### Session: 2026-11-30 (authenticated mutable registration)

Implemented public mutable and service registration using a shared catalog, activation and exact origin lock capability. A typed checksummed journal binds the staged tree, raw definition revision, target origin and activation choice; ordinary entry recovery handles publication and restartable private retirement while preserving older transaction records. Public and internal regressions cover validation, adjacent references, exclusive publication, interruption, activation, mismatch preservation and lock reuse. This registration slice is implemented; the full four-phase public consolidation lifecycle remains open, so no overall T4 completion criterion is advanced. Formal review and workflow finalization remain downstream.

Self-check identified and repaired the pre-journal staging interruption window: durable ownership precedes copying and incomplete stages use restartable retirement. Stable-source verification passed: registry nextest 99/99, architecture 28/28, definition edits 5/5, history reference 1/1, scoped formatting, Clippy, diff check and both-crate Rust LOC. Complete logs and statuses are under `target/IMPL-05-CONT/p5-06-noko-registry/locked-mutable-registration/p5-06-noko-registry/verification/final-3/`.

### Session: 2026-11-30 (registration durability and history)

Registration recovery now syncs rename parents before advancing a live Publishing record. New registration journals bind the history home and capture an idempotent after snapshot; legacy journals remain readable. Mutable history uses an injected clock, and regressions cover interrupted publication, first-writer history, fixed timestamps and invalid IDs before replay. Final verification evidence is recorded under `target/IMPL-05-CONT/p5-06-noko-registry/registration-history-durability/p5-06-noko-registry/verification/`. Full public consolidation remains pending; no overall T4 completion criterion is advanced. Formal review and workflow finalization remain downstream.

### Session: 2026-11-30 (consolidation held-origin prerequisite)

Deletion now accepts and validates an already-held exact origin capability within the shared catalog session, avoiding recursive origin lock acquisition. The public consolidation transaction, authenticated outer journal, configured source provider, ordinary-access recovery, and interruption and rollback tests remain open. No T4 completion criteria were advanced. Verification evidence for this slice is under `target/IMPL-05-CONT/p5-06-noko-registry/consolidation-locked-lifecycle/p5-06-noko-registry/`. Formal review and finalization remain downstream.

### Session: 2026-11-30 (configured workflow catalog)

Added configured project and user authored discovery, mutable discovery under the shared catalog session, package and direct source inputs, live activation checks, public Catalog listing and RegistryService resolve/fetch. Package reads require a registry-owned verified reader capability. Scoped public regressions cover precedence, exact origins, package mismatch, mutable registration and activation, and symlink rejection. Noncanonical mutable root configurations fail closed because existing mutable origin IDs use the configured lexical path; multiple workflows in one package share the manifest name because the package view has no per-workflow name. Public consolidation and compact integration remain downstream; no overall T4 criterion is advanced. Formal review and finalization remain downstream.

Scoped fmt and Clippy passed; registry nextest passed 105/105, architecture 28/28, definition filter 5/5 and history reference 1/1. Both crate LOC checks passed. Evidence: `target/IMPL-05-CONT/p5-06-noko-registry/configured-catalog/p5-06-noko-registry/test-role/`.

### Session: 2026-11-30 (catalog session admission)

Catalog selection and pinned mutable fetch now share one catalog session, with reusable locked discovery and resolution. RegistryService binds configured reads and mutations to the same backend. Discovery ignores ordinary files and malformed siblings while retaining fail-closed origin selection, symlink and package integrity handling. Equivalent redundant mutable-root spelling preserves stored origin and journal identity; history capture uses the pinned live directory. Public regressions cover these cases. Final scoped fmt, Clippy, registry nextest (107/107), architecture nextest (28/28), definition edits (5/5), history reference (1/1), diff check, and both crate LOC checks passed; logs are under `target/IMPL-05-CONT/p5-06-noko-registry/catalog-session-admission/p5-06-noko-registry/verification/`. Public four-phase consolidation and compact refresh/selection remain pending; no overall T4 completion criterion is advanced. Formal review and finalization remain downstream.

### Session: 2026-11-30 (consolidation held-origin read)

A mutable read can now reuse an exact held origin capability under the same catalog session and activation guard; the session regression exercises the held read, a mismatched origin, and public-reader contention. This is a prerequisite only. The public consolidation operation, authenticated outer journal and ordinary-access recovery, both retirement modes, rollback and the required phase-interruption and isolation matrix remain unimplemented. Child registration and deletion recovery must be coordinated with outer preflight and durable rollback evidence. No T4 completion criterion is advanced. Final scoped verification is recorded under `target/IMPL-05-CONT/p5-06-noko-registry/consolidation-catalog-journal/p5-06-noko-registry/verification/`; formal review and finalization remain downstream.

### Session: 2026-11-30 (outer consolidation journal attempt)

No Rust changes were retained. A proposed private journal skeleton and access guard were discarded because the writer was unreachable and pending records could not be recovered. Existing child registration and deletion cannot safely be composed for the outer transaction: their finalization consumes rollback evidence. Public four-phase consolidation, authenticated preflight and recovery, both retirement modes, reader isolation, and the interruption and rollback matrix remain open. No T4 completion criteria were advanced. Task-local intent and verification evidence is under `target/IMPL-05-CONT/p5-06-noko-registry/consolidation-outer-journal/p5-06-noko-registry/`. Formal review and finalization remain downstream.

### Session: 2026-11-30 (fresh consolidation implementation attempt)

No Rust changes were retained. The public consolidation transaction and required public filesystem regressions remain unimplemented. Ordinary mutable session recovery does not have configured catalog provenance or the package verification capability needed to authenticate immutable sources; child registration and deletion consume rollback evidence. A connected implementation still needs authenticated admission on ordinary access, an independently owned durable journal and rollback artifacts, both retirement modes, phase interruption and reader-isolation tests. No T4 completion criteria were advanced. Formal review and finalization remain downstream.

Independent current-source checks exited 0: fmt, Clippy, registry nextest 107/107, architecture nextest 28/28, definition edits 5/5, history reference 1/1, diff check and both crate Rust LOC inventories. These existing tests do not establish consolidation behavior. Logs and statuses: `target/IMPL-05-CONT/p5-06-noko-registry/consolidation-fresh-runtime/p5-06-noko-registry/verification/`.

### Session: 2026-11-30 (consolidation source witnesses)

Added internal configured source witnesses with pinned identity, full content and mode digest, deterministic origin and authenticated-journal replay validation for authored, Direct and mutable sources. Package selection invokes the verified reader but witness admission fails closed: a registry-owned package port must bind a verified installed-root closure and storage-lock evidence for replay. Witnesses are not yet connected to a durable outer journal; public four-phase consolidation, both retirement modes, recovery and interruption tests remain open. No overall T4 criterion is advanced. Formal review and finalization remain downstream. Verification logs are under `target/IMPL-05-CONT/p5-06-noko-registry/consolidation-source-witnesses/p5-06-noko-registry/verification/`.

### Session: 2026-11-30 (durable Deactivate consolidation attempt)

The public Deactivate consolidation lifecycle remains unimplemented. The existing registration operation owns a child journal and applies activation before returning, so it cannot safely stand in for the required outer transaction. The configured catalog session must use the exact catalog-owned registry instance. Connected staged publication, four durable phases, ordinary-access authenticated replay, prior activation restoration, and public phase interruption and reader exclusion tests remain open. Delete and verified installed-package sources also remain pending. No Rust changes or T4 completion criteria were advanced in this attempt. Formal review and finalization remain downstream.

### Session: 2026-11-30 (public Deactivate consolidation)

The repository Rust implementation role connected the public Deactivate operation to an authenticated outer journal and ordinary registry recovery. The operation validates exact source origins, publishes the replacement exclusively, uses the existing catalog and activation locks with ordered origin locks, and restores exact prior activation records if a published replacement later goes missing. The first journal write follows lock-directory synchronization. Recovery verifies the observed layout and syncs both rename parents before applying activation changes or removing the journal.

Independent final-source formatting, Clippy, diff, and Rust file length checks passed. Registry nextest passed 118 tests, including nine public consolidation tests. Architecture nextest passed 28 tests. The regression set covers all four journal phases, same-lock reader contention, missing replacement rollback, invalid source and replacement evidence, and the rename boundary before the journal phase advances. Evidence is under `target/IMPL-05-CONT/p5-06-noko-registry/{native-deactivate-runtime/rollback-durability,independent-native-deactivate/final}/`. The Riela read-only review is in progress. Delete, verified installed-package closure evidence, compact refresh and selection, and T5 remain open.

### Session: 2026-11-30 (Deactivate consolidation review)

The read-only Riela review returned four high and one medium findings against the new Deactivate path. Required repairs cover the activation store read limit, missing catalog lock recovery, preflight of the ordinary registry retirement namespace, validating a replacement history destination before publication, and binding source root permissions. The Rust implementation role is applying and testing the repairs. Delete mode remains queued behind this recovery work.

Scoped compact catalog integration is running independently in a fresh Riela session with disjoint code ownership. No new completion criteria have been advanced.

### Session: 2026-11-30 (Deactivate recovery repairs)

The reported Deactivate recovery repairs now enforce the activation read limit, require the original catalog lock, preflight sibling retirement, validate the staged history location and existing snapshot storage before publication, and bind source root permissions. Author nextest passed 130 registry tests and independent focused nextest passed all 18 consolidation tests. Whole-crate Clippy was interrupted by the concurrent compact changes and must pass again after integration. Evidence is under `target/IMPL-05-CONT/p5-06-noko-registry/native-deactivate-repairs/history-storage/` and `target/IMPL-05-CONT/p5-06-noko-registry/independent-deactivate-history-storage/`.

Independent review identified a valid shared-node replacement that the new chunk preflight can reject. The preflight currently inventories beside the private staging directory while ordinary publication resolves beside the real registry. The follow-up will use the same detached registry context as staged bundle validation. The Riela re-review is running. Compact refresh and selection were added by the separate Riela worker and remain in scoped verification. No overall completion criteria advanced.

### Session: 2026-11-30 (configured compact catalog and Deactivate re-review)

Configured compact refresh, cache-only listing, and live selection now use the registry resolver. Selection reapplies live precedence across aliases and checks activation and the pinned streaming closure revision. Independent verification passed all 12 compact tests, 135 registry tests, 28 architecture tests, Clippy, and whitespace checks. The compact files passed rustfmt. Whole-crate formatting identified two assertions in a concurrent consolidation regression. Installed package cards still require a verified whole-closure port, and the registry-owned consumer implementation was dispatched. Evidence is under `target/IMPL-05-CONT/p5-06-noko-registry/independent-compact-final/`.

Riela closed four initial Deactivate findings. It confirmed the shared-node inventory context issue and identified two additional cases involving a history destination inside an admitted source and a later journal record exceeding its limit. The shared-node patch has been applied. The remaining corrective edits and focused verification are underway before extending Delete mode. No overall completion criteria advanced.

### Session: 2026-11-30 (combined Deactivate repair and package closure)

The three remaining Deactivate repairs now use the detached registry view for shared-node history, reject history destinations that overlap admitted sources, and reserve capacity for later durable journal forms before publication. The compact catalog accepts a verified installed-tree view through its registry-owned port and reads the exact pinned workflow while the adapter holds the verification lock. The production p5-07 package adapter and package consolidation witness remain open.

Independent combined checks passed on matching source fingerprints. Formatting, Clippy, whitespace and Rust file-length gates passed. Nextest passed 138 registry tests, 28 architecture tests, 19 compact and configured catalog tests, and 21 consolidation tests on the serial focused rerun. Complete evidence is under `target/IMPL-05-CONT/p5-06-noko-registry/independent-deactivate-and-package/`. Delete consolidation is in implementation. No overall completion criteria advanced.

### Session: 2026-11-30 (Delete implementation and Compact review)

The public Delete consolidation operation compiles with the same authenticated outer journal as Deactivate. It captures source history before retirement and includes public regressions for the four durable phases, partial retirement, rollback and restartable cleanup. Final independent verification is pending. The package consolidation witness passed two focused tests in an isolated overlay and is integrating into the worktree, including streaming whole-installation evidence.

The read-only Riela review confirmed package callback identity binding and fail-closed verification. It identified four Compact issues involving cached activation after reactivation, allowing a write larger than the read limit, an unavailable package obstructing unrelated workflows, and a cache destination invalidating an overlapping closure. The Astra–Terra repair run is in progress. The registry remains the active crate and no overall T4 completion criterion advanced.

### Session: 2026-11-30 (Delete and package witness verification)

The public Delete operation and the package witness are integrated. Independent serial nextest passed 14 Delete tests and 21 Deactivate tests. The package witness filter passed three tests. Focused source fingerprints matched and no leak marker appeared in these independent runs. The author ran 156 registry tests and 35 consolidation tests to completion. Evidence is under `target/IMPL-05-CONT/p5-06-noko-registry/{independent-delete-package,native-delete-runtime,native-package-witness}/`.

Riela is reviewing Delete and package replay. Public package consolidation regressions and the resolver precedence and alias matrix are being added. The Compact repair run reported a provisional 16-test focused pass. Combined independent formatting, Clippy, registry and architecture gates need a new run after all sources freeze. The T4 traceability checkpoint and candidate downstream package interface are recorded in ignored task-local evidence. No overall completion criterion advanced.

### Session: 2026-11-30 (frozen registry checks and Delete review)

Combined independent verification passed with matching workspace-source fingerprints. Registry nextest passed 166 tests and architecture nextest passed 28. Focused suites passed 14 Delete, 21 Deactivate, 8 package and witness, and 55 Compact, catalog, definition and history tests. Formatting, Clippy, whitespace and file-length checks exited zero. Cargo printed its existing unused manifest dependency warnings. The five public package consolidation tests cover Deactivate with an exact package origin, ordinary replay without a reader, installation drift, and Package Delete rejection. All six workflow ranks and three plugin ranks now have permutation coverage. A verified plugin resolution returns the winning manifest SHA-256 with the existing pinned executable and policy-limited scopes. Focused catalog nextest passed all seven tests. Scoped Lean replay models built successfully. Logs are under `target/IMPL-05-CONT/p5-06-noko-registry/{independent-delete-package,native-package-consolidation-test,catalog-acceptance,current-lean-runtime}/`.

The Compact repair run addressed the four prior findings and passed formatting, Clippy and its registry and architecture suites. The terminal status was the expected single-step budget cap. An independent Compact re-review is running. The independent Delete and package review established no package-witness defect and returned Delete for repair. Delete must validate the replacement against surviving dependencies, durably record before-delete history destinations before they can be affected by new history, verify the replacement snapshot before consuming committed rollback evidence, and synchronize authenticated observed moves and removals before advancing or deleting the journal. A Riela implementation run is addressing these findings. No overall T4 completion criterion advanced.

### Session: 2026-11-30 (guarded directory Update and Delete repairs)

The public `RegistryService::update` now selects a mutable workflow and pins its exact directory identity in the configured catalog session. Under the origin lock it compares the expected raw definition revision against live and detached copies, validates the staged authored directory, and enforces the 512 KiB definition bound. The result returns the verified raw revision through the existing nonserialized mutation result. The existing lower-level replacement and definition-edit paths retain their contracts. The implementation role passed 22 focused checks, with scoped formatting and Clippy. The independent source-matched run passed 23 Update, replacement and definition tests, including the five required definition edit regressions.

The Delete repair run added validation against the surviving registry, persisted pre-delete history selection before replacement history effects, verified after-snapshot evidence, and synchronized observed backup and removal states. Both positive surviving and rejected direct/transitive retiring inheritance cases passed in the independent 40-test Delete and history sweep. The independent Riela re-review is running. Combined verification will follow the Compact changes. Logs are under `target/IMPL-05-CONT/p5-06-noko-registry/{guarded-directory-update,delete-adversarial-repairs,independent-update-delete-round}/`.

The Compact re-review accepted live reactivation and the cache size guard. It identified three remaining issues involving the publication destination inode, stable package origin when files disappear, and duplicate whole-installation verification during refresh. Repairs use disjoint Compact paths. Fresh startup after disappearing package entries needs stable verified locator metadata from the p5-07 adapter, so the pending registry port must be carried into the package handoff after implementation. Overall T4 acceptance remains open.

### Session: 2026-11-30 (combined Compact check and predecessor replay review)

Compact now retains the pinned cache base and parent through publication, reuses stable observed package locators or durable verified adapter evidence when a workflow is unavailable, and performs one whole-installation verification visit per package workflow card. The focused implementation suite passed 18 tests. The same two origin regressions passed on a separate case-sensitive HFSX scratch volume. Package manager handling of durable locator evidence is recorded for p5-07. The independent read-only Compact review is running.

Independent verification matched SHA-256 manifests for all 1,150 workspace inputs. Scoped formatting, Clippy, whitespace and file-length gates exited zero. Nextest passed 175 registry, 28 architecture and 31 focused Compact/catalog tests. The five required public definition-edit cases and the exact Swift-compatible history reference each passed by name. The definition edit criterion is recorded as met at this checkpoint and will be rechecked during T5. Evidence is under `target/IMPL-05-CONT/p5-06-noko-registry/{independent-t4-combined,native-compact-placement}/`. Cargo emitted its existing manifest unused dependency warnings.

The Delete re-review found that surviving inheritance still needs validation at Prepared publication and direct Committed replay, and that a predecessor retirement record can reselect an ambiguous history destination. It also requested ordinary-reopen coverage for a missing replacement after-snapshot and deterministic sync-failure retry regressions for observed backup and removal states. The Rust implementation role is working on these four findings after the combined fingerprint completed. T4 acceptance remains open.

### Session: 2026-11-30 (predecessor recovery and same-rank origins)

Delete now validates surviving inheritance before the Prepared rename and during direct Committed replay. The journal distinguishes an explicit pre-capture state from predecessor records with missing selection evidence, and retains ambiguous predecessor evidence rather than choosing another history location. Public reopen tests restore the exact missing after-snapshot or damaged chunk before recovery can proceed. Two deterministic fault tests exercise retries after failed synchronization of the parents of already observed backup moves and removals.

Compact now fails closed before comparing origin hashes when an unavailable unknown package shares the best active rank. The new public regression failed before the fix, passed after it for both hash orderings, and verifies exact known-origin and strictly higher-ranked resolution. The independent Step 7 reviewer confirmed the behavior. The separate independent Step 6 test-integrity disposition is running to complete the workflow handoff. The Delete predecessor review is also running.

Independent combined evidence matched all 1,152 workspace fingerprints. Formatting, Clippy, whitespace and all requested file-length checks passed. Nextest passed 184 registry, 28 architecture, 32 Compact and catalog, 24 serial Delete including two sync-fault unit tests, 17 serial directory Update and replacement, five exact definition edits and one exact history reference. The full Lean build passed all 130 jobs on unchanged Lean inputs. Logs are under `target/IMPL-05-CONT/p5-06-noko-registry/{independent-t4-predecessor-and-tie,t4-formal-recheck}/`. T4 acceptance is pending the independent review dispositions.

### Session: 2026-11-30 (current case-sensitive evidence and Delete alias)

Independent Step 6 confirmed the same-rank red/green result and the guarded Update and Delete coverage. Its only test-integrity finding was that the previous case-sensitive run predated the last Compact source change. Both origin regressions have now passed on a confirmed case-sensitive HFSX shadow mount with all 1,152 workspace inputs verified against the independent combined manifest before and after. The temporary mount was detached. Evidence is under `target/IMPL-05-CONT/p5-06-noko-registry/t4-case-sensitive-current/`. The scoped Step 6 reconsideration is running.

Independent Delete review verified surviving dependency validation, after-snapshot replay, and observed-parent synchronization with retry. It identified one remaining predecessor history issue on case-insensitive filesystems. A configured path whose spelling differs can still denote the pinned default history directory, so lexical comparison can misclassify a default that the transaction itself created. The Rust implementation role is replacing that proof with descriptor-relative identity checks and a regression. T4 acceptance remains open.

### Session: 2026-11-30 (case-alias fix and Compact review acceptance)

Delete predecessor history now compares pinned directory identities of existing path prefixes with the selected default. The new public regression preserves ambiguous history and transaction evidence on the case-insensitive volume and recovers normally with separate roots on a verified case-sensitive volume. Independent combined verification matched all 1,153 inputs and passed 185 registry, 28 serial architecture, 25 serial Delete, 32 Compact/catalog, 17 directory Update/replacement, five definition and one reference history test. The current-source HFSX rerun passed all three Compact and Delete origin cases. Formatting, Clippy, file-length, artifact and whitespace checks passed. See `target/IMPL-05-CONT/p5-06-noko-registry/independent-t4-final-case/`.

Riela Step 6 and Step 7 accepted the Compact branch with its original independent test-integrity decision. The corresponding final Delete review is running. The package adapter interface and durable locator contract are recorded above for p5-07. Overall T4 acceptance remains pending Delete review.

### Session: 2026-11-30 (T4 accepted and T5 dispatched)

Riela accepted the final Delete branch after both independent test-integrity and adversarial review, closing all four Delete findings. It confirmed that ambiguous older history is preserved on the case-insensitive volume, and that distinct directories on the case-sensitive volume still recover. All 1,153 inputs matched at the end of review. Compact was previously accepted with the original independent test-integrity decision. T4 is verified. The T5 definition, routine and GraphQL-facing service scopes are now in progress on disjoint paths. Registry acceptance and p5-07 remain pending.

### Session: 2026-11-30 (T5 source implementation)

Both Riela definition attempts ended without source edits. The first needed an explicit owner for shared plan updates. After the coordinator took that ownership, the second identified that the definition service could not capture the exact authored files or enumerate its overlay through the delegated loader boundary. The Rust implementation role now owns the definition module and the minimum necessary bundle interfaces within this crate. The canonical version 1 document and pinned loader capture code are in the worktree. The definition lifecycle and combined verification are pending.

The Routine and GraphQL-facing Riela scopes are still implementing disjoint files. The current Routine draft compares original bytes before writing and serializes cooperating operations. A provisional review identified that separate reopens after lock acquisition can bind a replacement event root and that overlap edits currently rewrite an unchanged source file. The GraphQL-facing public regression has been extended to cover retaining values through node and step reorder, stale and wrong-origin rejection, legacy handles, the raw inline bound and cross-context rejection. These running-source observations are under `target/IMPL-05-CONT/p5-06-noko-registry/independent-t5-combined/`. T5 acceptance remains open.

### Session: 2026-11-30 (T5 source and transaction boundaries)

The definition capture uses an opt-in pinned bundle mode. Eight definition document and existing resolved bundle tests passed in the native focused run. Canonical document lifecycle operations now compile. Work continues on public lifecycle tests, canonical edits through the normal service and exact export outcomes. Existing-source overwrite delegates atomic publication to an authorized transaction port, and new directories publish as a complete tree with exclusive rename.

The initial Routine implementation finished with nine focused Routine tests, formatting, scoped Clippy and architecture passing. Its registry aggregate overlapped with an intermediate definition capture change and failed, so combined verification is pending. A corrective Riela scope is retaining one pinned event root with its lock for each transaction, preserving the unchanged cron inode and making the consumer store mutation conditional. The GraphQL scope also continues on the minimal necessary catalog and mutable service seams for exact-origin registration, list, delete and activation, alongside existing read/update and retain projection. No T5 acceptance criteria advanced.

### Session: 2026-11-30 (routine and definition frozen for review)

The Routine change now holds the pinned event root and lock identity together through the store commit, checks both event images, and uses an expected-record transaction. Overlap preserves the exact cron source bytes and inode. Focused nextest passed all 12 Routine and overlap tests, including root replacement, manual file changes and store conflict rollback. Formatting and scoped Clippy passed. The independent Riela review is running. Evidence is under `target/IMPL-05-CONT/p5-06-noko-registry/t5-routine-root-binding/`.

The definition source is frozen with opt-in capture, canonical authoring edits, lifecycle and export. The implementation role passed 23 focused tests, the exact five edit tests and the post-publication export durability fault regression. Its full registry run passed 215 tests with one nextest leak marker. Independent definition review is running. Evidence is under `target/IMPL-05-CONT/p5-06-noko-registry/native-t5-definition/`. The production consumers' required transaction interfaces are recorded above. The guarded GraphQL provider and its expanded public regressions are still integrating, so combined verification and T5 acceptance remain pending.

### Session: 2026-11-30 (first independent T5 combined run)

The guarded GraphQL and Ask provider now covers metadata-only user-mutable listing, exact reads, inline registration, guarded update/delete/activation and both consolidation denials. It applies the display and depth bounds and retains authorized values across node and step reordering. The implementation role passed 44 focused GraphQL and affected T4 tests. Evidence is under `target/IMPL-05-CONT/p5-06-noko-registry/native-t5-gqlprovider/`.

Independent combined verification passed all 215 registry and 28 architecture tests without leak markers. Focused suites passed 20 definition, 12 Routine, 8 GraphQL and 131 affected T4 tests. Formatting, Clippy, exact definition and history filters, file-length and whitespace checks passed with all 1,166 source inputs matched. Evidence is under `target/IMPL-05-CONT/p5-06-noko-registry/independent-t5-combined/`.

The independent Routine integrity gate raised two data-integrity findings involving retargeted configured aliases and rollback of a matching manual value that the transaction never wrote. The Rust implementation role is repairing them after the combined freeze was released. Definition and GraphQL independent reviews are running. T5 acceptance remains open.

### Session: 2026-11-30 (T5 integrity follow-ups)

The two Routine integrity fixes are now in the worktree. The routine mutation guard compares the caller's current configured alias to the retained pinned inode. Rollback tracks which files the transaction could have written and preserves exact matching manual edits on files it did not attempt. Two public regressions raised the focused passing count to 14. Final frozen evidence and renewed independent review are pending.

The independent definition integrity check found three concrete issues in the frozen source. Retention needed to protect an active history row after undo, conditional undo/redo needed a stable history target across concurrent pruning, and staged export needed to detect distinct authored names that alias on the target volume. The Rust implementation role is addressing these in definition-owned paths. GraphQL independent integrity review is running on its frozen implementation. The first independent 215-test registry result remains a checkpoint and requires a fresh combined run after these corrections.

### Session: 2026-11-30 (Routine integrity accepted and repaired scope checks)

Riela accepted both Routine test-integrity repairs on the frozen 14-test evidence. It confirmed that both new regressions were added without removing or weakening any prior test. Routine's final adversarial review is running. The GraphQL integrity review confirmed the implementation behavior and found two tests that could pass despite a regression. The test author is strengthening typed consolidation denial with valid native-admissible requests, and public Ask authoring projection with a literal-principal handle assertion.

The Definition repair regressions reproduced all four cases before production edits. They cover active cursor retention, malformed cursor rejection, edit-versus-prune interleavings, and two authored leaf names aliasing on the export filesystem. The implementation now binds conditional cursor edits to the checked transaction snapshot and stages leaves with exclusive rename. Verification is running. The prepared p5-07 T1 input uses the independent framing, archive and pinned manifest fixtures and awaits p5-06 acceptance. T5 remains open.

### Session: 2026-11-30 (Definition, GraphQL and Routine follow-up freezes)

Definition now protects the active history row, checks both cursor revisions inside the conditional store transaction, and stages every export leaf using exclusive publication. The four initial regression cases failed before the fix. All 14 lifecycle tests and five exact edits passed after the fix. The post-publication sync fault and both HFSX export spelling cases passed. Formatting and scoped Clippy passed. Evidence is under `target/IMPL-05-CONT/p5-06-noko-registry/definition-t5-integrity-repairs/`. The renewed independent review is running.

Both GraphQL consolidation requests now use valid native-admissible inputs. The public tests assert web denial and exact state preservation, then verify the native controls succeed. The public Ask test distinguishes multiline authoring from ordinary display and authenticates the literal Ask principal. The five operation tests and single public Ask test passed. Production GraphQL source did not change. Evidence is under `target/IMPL-05-CONT/p5-06-noko-registry/native-t5-graphql-integrity/`. The renewed independent review is running.

The Routine adversarial review closed both earlier findings and identified a discrepancy between the event writer and its 1 MiB verification/rollback read bound. Optional event outputs are now validated against the shared limit before journal or event publication. The boundary regression rejects growth beyond 1 MiB without changing prior state and accepts exactly 1 MiB. All 15 focused Routine tests passed with exact source hashes, formatting and strict Clippy. Evidence is under `target/IMPL-05-CONT/p5-06-noko-registry/native-t5-routine-read-bound/`. Renewed Routine review and independent combined verification are running. T5 remains open.

### Session: 2026-11-30 (independent checks after T5 follow-ups)

Independent combined verification passed with all 1,167 workspace inputs unchanged across the ordinary and HFSX runs. Nextest passed 224 registry, 28 architecture, 25 serial definition, 15 serial Routine, nine serial GraphQL, 131 touched T4, the exact five definition edits and the reference history test. No leak markers appeared. The current-source case-sensitive mount passed both Compact origin cases, mixed-case Delete and both definition export spelling cases. Formatting, strict Clippy, whitespace, artifact and per-crate file-length gates passed. Evidence is under `target/IMPL-05-CONT/p5-06-noko-registry/independent-t5-final/`.

Riela accepted all three renewed T5 test-integrity gates, including the Routine output bound. All three final adversarial reviews are running. Registry acceptance and p5-07 implementation remain pending.

### Session: 2026-11-30 (Routine accepted and two public round-trip findings)

Routine passed the final Riela test-integrity and adversarial reviews on matching source. Both event after-images are checked against the same inclusive 1 MiB limit as verification and rollback before any event publication. The three earlier identity, rollback and output-bound findings are closed. The accepted scope retains the documented limits on cross-resource crash durability and uncoordinated external path or file changes.

The Definition adversarial review confirmed the three preceding fixes and found one adjacent restore/prune case. A conditional restore must bind the selected source revision and document so that removing its row during concurrent pruning cannot promote a missing revision. The GraphQL adversarial review confirmed both preceding test repairs and found that a retained node or step ID prevented saving the provider's own projection. A submitted opaque ID must authenticate against its exact original ID pointer before rebinding the item. Both Rust repairs and public regressions are in progress on disjoint source paths. T5 acceptance remains open.

### Session: 2026-11-30 (restore repair and GraphQL red controls)

The conditional Definition write now binds the selected restore revision ID and its exact document. The red regression demonstrated restoration of a concurrently pruned target. The fixed source passed all 16 lifecycle tests and five exact edit cases, including conflict on the pruned target and successful restoration after an unrelated row is pruned. Formatting, Clippy and final owned hashes passed. Evidence is under `target/IMPL-05-CONT/p5-06-noko-registry/definition-t5-restore-integrity/`. Its independent follow-up review is running.

Both new public GraphQL cases reproduced the opaque ID failure on the previous production source. They separately exercise node and step ID retention, authenticated reordering, and state preservation on tampered, duplicate and wrong-context input. Exact original-pointer rebinding is in progress. See `target/IMPL-05-CONT/p5-06-noko-registry/native-t5-graphql-id-retain/`. Registry acceptance remains open.

### Session: 2026-11-30 (Definition accepted and registry traceability)

Riela accepted the final Definition restore change at both gates, closing the restore/prune finding. The conditional write rejects a concurrently removed source and still restores an exact surviving source. Routine had already cleared both gates.

The GraphQL opaque-ID correction passed 11 focused tests and independent test integrity. Its adversarial review verified direct node and step ID rebinding and found one adjacent case for a retained transition destination. Route comparison currently receives an opaque wrapper before it authenticates the submitted field. Repair and a public unchanged-state regression are in progress.

Independent verification passed 228 registry, 28 architecture, 27 Definition, 15 Routine, 11 GraphQL and 131 touched T4 tests with all 1,167 source hashes matching. All five HFSX regressions ran and passed on the current source. The named run and the SQLite-free dependency check are in `target/IMPL-05-CONT/p5-06-noko-registry/acceptance-traceability/`, with a requirements-to-proof matrix. The additional public D21-W6-09 registration regression rejects literal .bad and ../x while preserving the candidate, neighbors, stage and journal. It passed in the nine-test registration suite and exact two-test identifier suite at `target/IMPL-05-CONT/p5-06-noko-registry/public-id-registration-proof/`. T5 acceptance remains pending the GraphQL follow-up.

### Session: 2026-11-30 (transition repair and current named evidence)

GraphQL now authenticates retained route destinations at the original route pointer, compares the resulting exact tuple, and permits a unique source route to round-trip. The public regression failed before the fix and passed afterward. It checks unrelated edits, subsequent step and route reorder, exact revision and stored state, and failure without publication on forged, wrong-pointer or changed routing input. All 12 focused GraphQL tests passed.

Independent exact-source verification passed 230 registry and 28 architecture tests, plus serial suites of 27 Definition, 15 Routine, 12 GraphQL and 132 affected T4 tests. The five exact definition edits and single reference history test passed. The five actual HFSX tests passed against the same 1,167 fingerprints. Formatting, strict Clippy, whitespace, file-length and artifact checks passed. Evidence is under `target/IMPL-05-CONT/p5-06-noko-registry/independent-t5-transition-final/`. The acceptance matrix in `acceptance-traceability/coverage.md` references the current per-test pass log. The GraphQL final independent review is running, with the other T5 scopes already accepted.

### Session: 2026-11-30 (shared-destination review and expansion budget)

The independent test-integrity review accepted the shared-destination regression with both opaque and plaintext destinations. Exact-source verification passed 231 named registry tests and 28 architecture tests. The 13 GraphQL tests, 27 Definition tests, 15 Routine tests, 132 affected T4 tests, five case-sensitive HFSX regressions, five exact edit regressions and the history reference all passed. Scoped formatting, strict Clippy, diff, file-length and artifact checks passed with 1,167 matching input fingerprints. Logs are under `target/IMPL-05-CONT/p5-06-noko-registry/independent-t5-shared-transition-final/`.

Independent adversarial review closed the shared-destination finding and identified late enforcement of the inline replacement budget during retained-value expansion. The repair will enforce compact JSON size before copying output and verify exact-limit acceptance and rejection without publication. The registry acceptance gate and package dependency step remain pending.

### Session: 2026-11-30 (budget and staging verified)

The expanded definition budget now counts compact JSON delimiters, keys and escaped values before materializing retained output. The public Ask boundary fixture confirms that 512 KiB saves exact JSON and revision, and one extra expanded byte leaves workflow, history, journal, detached workspaces and both registry staging paths unchanged. The focused unit confirms budget failure during preparation. The independent integrity gate accepted those assertions.

Final-source expanded-budget staging checks passed 233 named registry, 28 architecture, 15 GraphQL, 27 Definition, 15 Routine, 132 affected T4, five case-sensitive HFSX, five exact definition edit and one history compatibility tests. Scoped format, Clippy, artifact, diff and LOC checks passed with 1,167 identical input fingerprints. Logs are under `target/IMPL-05-CONT/p5-06-noko-registry/independent-t5-expansion-budget-staging-final/`.

The next independent adversarial finding identified repeated route authentication while the registry catalog lock is held. The current follow-up indexes original retained route handles once per transition array, preserving the exact contextual checks and byte budget. Registry and package sequencing remain pending that repair and independent review.

### Final p5-06 acceptance

The public Ask regression reverses two routes with one destination and different retained predicates. Both opaque and plaintext destination fixtures preserve the exact saved document and revision. Mixing opaque destination and condition handles from separate routes preserves the live bytes, history and journal. The expansion budget is enforced before copying retained output. An exact 512 KiB public update succeeds and a one-byte-over attempt preserves the live document, history, journal, detached-workspace entries and registry staging. Indexed route selection visits original values once, authenticates the selected route at its original pointers and preserves the budget. Riela accepted the frozen GraphQL scope at the independent test-integrity and adversarial gates, closing the last T5 finding.

Final checks against 1,167 matching inputs passed 235 registry tests with 235 named PASS records and 28 architecture tests. Serial checks passed 27 Definition, 15 Routine, 17 GraphQL and 132 affected T4 tests. All five exact definition edits, the history compatibility reference, and five regressions on a verified case-sensitive HFSX shadow passed. The shadow detached and the base-image hash matched. Formatting, strict Clippy, whitespace, artifact and LOC checks exited zero. The largest registry source is 975 lines. The Lean build passed 130 jobs. See `target/IMPL-05-CONT/p5-06-noko-registry/independent-t5-route-index-final/`, `acceptance-traceability/` and `t4-formal-recheck/` for named results, independent decisions and model coverage.

The registry adapter is accepted for p5-07. Combined Phase 5 checks and archive remain at serial integration.
