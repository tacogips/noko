# IMPL-05 Wave 4: Workflow & Plugin Registry Crate (`crates/core/noko-registry`)

**Plan ID**: `p5-06-noko-registry`
**Status**: Ready
**Parent Umbrellas**: `impl-plans/active/p5-pkg-registry.md` (T3–T5)
**Depends On**: `p5-01-workspace-scaffolds-archtest`, `p5-02-noko-fsafe-ops`, `p5-05-noko-dirtxn`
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

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo fmt -p noko-registry -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-registry --all-targets --locked --offline -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-registry --locked --offline`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest --locked --offline`

### Completion Criteria
- [ ] All `noko-registry` modules (T3–T5) implemented under `unsafe_code = "forbid"` with zero SQL and every `.rs` file `< 1000` lines
- [ ] All `PkgRegistryResolve.lean`, `DirTxnAtomicity.lean`, `D20`, `D16`, and `D21-W6-09` regressions pass
- [ ] All verification commands exit `0` and Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-29 (IMPL-05 Step 4 Plan Creation)
**Tasks Completed**: Authored Wave 4 `noko-registry` implementation plan.
**Notes**: Depends on `p5-05-noko-dirtxn`.
