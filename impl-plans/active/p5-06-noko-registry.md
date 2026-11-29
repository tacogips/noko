# IMPL-05-CONT Wave 1: Workflow & Plugin Registry Crate (`crates/core/noko-registry`)

**Plan ID**: `p5-06-noko-registry`
**Status**: Ready
**Parent Umbrellas**: `impl-plans/active/p5-pkg-registry.md` (T3–T5)
**Plan Path**: `impl-plans/active/p5-06-noko-registry.md`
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
| T3 | Build §3.1 core/view, locking and activation, then §3.2 snapshot history and bundle loading. Export the registry-owned view through `src/lib.rs`. | Ready |
| T4 | Use T3's view, lock token and snapshots for §3.3 mutable registry, catalog, consolidation, revision-guarded edits and compact reads. | After T3 |
| T5 | Build §3.4 definition, routine and GraphQL-facing services on the T3–T4 contracts. Verify the normal registry APIs with in-memory store ports. | After T4 |

`noko_registry::PackageManifestView` is the public, registry-owned package description shared between waves. It carries package name, version, normalized kind, workflow entries, integrity status (`verified`, `mismatch`, `unverified`) and plugin action views. Each action binds plugin ID, action name, workflow IDs, pinned executable and declared host scopes as modeled by `PluginActionBinding` in `formal/NokoSpec/Runtime/PkgRegistryResolve.lean`. Package decoding and digest verification belong to `noko-pkg`. Catalog selection, ambiguity and effective-scope decisions belong to `noko-registry`. A higher-ranked mismatch must reach the resolver as a failure, never disappear from the candidates.

Publish the implemented view, its workflow/action entry types and the public catalog interface in the wave handoff with exact paths and signatures. p5-07 consumes that API. Use `crates/core/noko-dirtxn/src/dirtxn/recovery.rs:decide_mutable_recovery` for the recovery pattern and `crates/foundation/noko-fsafe/src/ops.rs:seal_execution_readonly` for execution snapshots.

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
- [ ] The five public definition-edit regressions demonstrate atomic version checks and nonblank reasons, with complete content and ordered history preserved on rejection.
- [ ] All `noko-registry` modules (T3–T5) implemented under `unsafe_code = "forbid"` with zero SQL and every `.rs` file `< 1000` lines
- [ ] All `PkgRegistryResolve.lean`, `DirTxnAtomicity.lean`, `D20`, `D16`, and `D21-W6-09` regressions pass
- [ ] All verification commands exit `0` and Progress Log updated
- [ ] Record every §§1, 3 and 4 requirement and each completion item against a normal public entry point, a named regression with its observed result, and the corresponding Lean definition/theorem where modeled. Explain filesystem and other integration assertions outside the model. Keep the coverage record with the task-local evidence.
- [ ] Independent defensive source review confirms the public paths enforce the contracts. Fix findings, repeat the relevant checks, and record the final logs and positive executed count in this plan's progress log.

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
