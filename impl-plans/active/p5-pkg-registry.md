# P5 Package Manager (`crates/core/noko-pkgmanager`) and Workflow/Plugin Registry (`crates/core/noko-registry`) Implementation Plan

**Plan ID**: `p5-pkg-registry`
**Status**: Planning (Gated by Global D17 & D21 Prerequisite)
**Design Reference**: `design-docs/specs/design-work-pkg-registry.md#1-crate-topology-dependency-dag-and-cross-cutting-invariants`, `#5-subsystem-4-package-manager-cratescorenoko-pkgmanager`, `#6-subsystem-5-workflow-and-plugin-registry-cratescorenoko-registry`, `#74-formalnokospecruntimepkgregistryresolvelean`, `#8-phase-5-implementation-plan-partitioning-and-child-task-sizing`, `#9-upstream-defect-remediation-ledger-d21-and-intentional-divergences-d15-d19-d20`, `#10-inline-clarifications-baseline-reconciliations-and-residual-open-items`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Global D17/D21 Gate

This plan specifies the Rust-native **Package Manager** (`crates/core/noko-pkgmanager`) and **Workflow/Plugin Registry** (`crates/core/noko-registry` modules beyond `pinfs`/`dirtxn`), delivering 100% capability parity with `vemna/impl-plans/active/p5-{pkgmanager-runner,registry-fs,registry-history,registry-mutable,registry-service,registry-definition}.md`, `vemna/impl-plans/completed/{p5-pkgmanager-sources,p6-addon-package}.md`, and `riela/Sources/{RielaWorkflowRegistry,RielaAddons}/`, governed by `formal/NokoSpec/Runtime/PkgRegistryResolve.lean` and `formal/NokoSpec/Runtime/DirTxnAtomicity.lean`.

**Global D17 & D21 Production Start Gate**: Per `design-docs/specs/decisions.md` (`D17`, `D21`), **no Rust code or `Cargo.toml` edit in this plan executes during PLAN-WAVE-6**. Implementation begins only after Wave 6 Lean 4 specifications (`w6-lean-pkg-registry-resolve`, `w6-lean-dirtxn-atomicity`), Phase 0-4 crates, and `p5-dirtxn-retention` T1-T3 (`noko-registry::{pinfs,dirtxn}`) land.

### Acyclic Crate Boundary and Phase 6 Seams (`D19`, `D20`, `W6-REC-04`)

- `noko-registry` defines the lightweight `PackageManifestView` descriptor struct/trait with **zero dependency on `noko-pkgmanager`**.
- `noko-pkgmanager` depends strictly one-way on `noko-registry` (`noko-pkgmanager -> noko-registry`) to reuse `pinfs`/`dirtxn` and supply `PackageManifestView` values.
- `noko-registry::{definition, routine, gqlprovider}` and `noko-pkgmanager::WorkflowExecutor` define small consumer-side traits with **zero SQL** and **zero Phase 6 crate imports** (`noko-graphql`, `noko-events`, `noko-bot`, `noko-ask`, `noko-plugin`, `noko-adapter`).

### Non-Goals and Pitfalls to Avoid

- NEVER load legacy `native-bundle` C-ABI shared libraries via `dlopen` (`D20`, `D21-W6-09`); inspect as metadata only and fail closed before execution.
- NEVER invoke external `ditto`, `zip`, `unzip`, or `zipinfo` subprocesses; use pure-Rust `zip`/`tar`/`flate2` with bounded extraction limits.
- NEVER emit two separate files for `.pkg-txn.json` + `.pkg-txn.json.sha256` (split-brain window on rename); `.pkg-txn.json` is ONE single self-checksummed atomic file published via `write_atomic` and retired via single `unlink_at`.
- NEVER attempt ordinary `rename(backup, live)` over an occupied nonempty replacement directory during overwrite rollback (`ENOTEMPTY` on POSIX/macOS); ALWAYS classify `(live, backup)` first, vacate `live` to sibling `.noko-*-discard-<txn>/<key>` via `rename_at` + `fsync(parent)`, then restore via `rename_exclusive(backup, live)` + `fsync(parent)`.
- NEVER expose package state to any reader (writable or read-only) while `.pkg-txn.json` exists.
- NEVER rebase execution-bearing mutable workflow paths (`command.executable`, scripts, containerfiles, deferred prompts) onto the live mutable directory, and NEVER seal `Arc<PinnedExecutionRoot>` files as data-only `0444` (strips approved execute bits); use `noko-fsafe::seal_execution_readonly` (`0500` dirs, `0500` owner-executable files, `0400` non-executable files).
- NEVER allow a higher-precedence package with a `DigestMismatch` to fall through silently to a lower-precedence shadowed entry.
- NEVER merge git `stderr` into `stdout` when reading `rev-parse HEAD`, and never hardcode timestamps (`D21-W6-07`).

---

## 2. Subtasks and Deliverable Specifications

### T1: `noko-pkgmanager` — Manifests, `noko-pkg-sha256-v1` Integrity, and Pure-Rust Archives
**Parallelizable**: Yes (depends on `p5-dirtxn-retention` T1 `pinfs`)
**Files**: `crates/core/noko-pkgmanager/Cargo.toml`, `crates/core/noko-pkgmanager/src/{lib.rs,error.rs,manifest.rs,plugin_manifest.rs,integrity.rs,legacy_md5.rs,archive.rs}`

- **Manifests (`manifest.rs`, `plugin_manifest.rs`)**:
  - `noko-package.json` (fallback `riela-package.json`; coexisting both fails closed with `DUPLICATE_MANIFEST`): strict unknown-key rejection (`DecodeError::UnsupportedKey { path, key }`), `PackageKind::{Workflow, Plugin}` (legacy `"node-addon"` normalized to `Plugin`), safe package name regex, `minNokoVersion` (legacy `minimumRielaVersion`), `plugins` (legacy `addons`), `integrity` explicitly permitting `{ algorithm: "sha256", format?: "noko-pkg-sha256-v1", digest: "sha256:<64-hex>", signatures?: [...] }` (`format` REQUIRED on newly emitted `noko` manifests, optional/absent ONLY on legacy `riela-package.json`, unknown `format` rejected with `INVALID_MANIFEST`), legacy `checksum`/`checksumAlgorithm` read-only compat, `loop` metadata, `environmentVariables`, and legacy `native-bundle` read-only inspection (`cache_status = "unsupported_legacy_dlopen"`, fail-closed before execution).
  - D20 `noko-plugin.toml` (`toml` + `TomlSubset` duplicate-key rejection): `id`, `name`, `version`, `min_noko_version`, `description`, `platforms`, `[[build]]`, `[[actions]]` (`name`, `executable`, `args`, `workflow_ids`, `host_scopes`, `description`), `[[events]]`, `[[startup]]`. Supports workflow-only, plugin-only, and combined shapes.
- **Framed SHA-256 Package Integrity (`integrity.rs`, `D21-W6-06`)**:
  - Walks package tree through fd-pinned `noko-fsafe::Root` (`O_NOFOLLOW`), skipping `.DS_Store`, `__MACOSX`, `.git`, `.hg`, `.svn` and excluding root manifest file(s) from raw `files` (bound canonically in `meta`). Symlinked root or any symlink/FIFO/socket/device -> `PkgError::UnsafeEntry`.
  - Normalizes every relative path to Unicode NFC (`unicode-normalization`); duplicate NFC paths -> `PkgError::DuplicateNormalizedPath { normalized, first_raw, second_raw }`.
  - Exact framed byte stream (`noko-pkg-sha256-v1`): `"noko-pkg-sha256-v1\0"` + `"meta\0"` + `u64_be(meta_bytes.len())` + `meta_bytes` + `"files\0"` + `u64_be(file_count)` + sorted entries (`"file\0"` + `u64_be(rel.len())` + `rel_utf8` + `u8(exec_bit)` + `u64_be(content.len())` + `content`), where `meta_bytes` is compact UTF-8 byte-sorted JSON of one explicit typed wrapper:
    - Workflow-only: `{"packageShape":"workflow","workflowManifest":<canonical_workflow_manifest>}` (omitting ONLY `integrity`, `checksum`, `checksumAlgorithm`)
    - Plugin-only: `{"packageShape":"plugin","pluginManifest":<canonical_plugin_manifest>}`
    - Combined: `{"packageShape":"combined","pluginManifest":<canonical_plugin_manifest>,"workflowManifest":<canonical_workflow_manifest>}`
  - Isolated read-only `legacy_md5.rs` (`verify_legacy_md5`) for legacy `.rielapkg`/`riela-package.json` only.
- **Pure-Rust Archives (`archive.rs`)**: `.nokopkg`/`.rielapkg`/`.zip` via Rust `zip` crate enforcing `MAX_ENTRIES = 100_000`, `MAX_EXPANDED_BYTES = 4 GiB`, `MAX_ENTRY_BYTES`, rejecting `..`, absolute/Windows-absolute paths, symlinks, special files, stripping set-id/sticky bits, skipping `__MACOSX`/`.DS_Store`, re-walking extracted tree via `noko-fsafe::Root`.

### T2: `noko-pkgmanager` — Lockfiles, Registry Selection/Search/Refresh/Index, Run/Temp-Run, GitHub/Publish, Scanner/Skills, and Unified Recoverable `pkgtxn`
**Parallelizable**: No (depends on T1)
**Files**: `crates/core/noko-pkgmanager/src/{lockfile.rs,registries.rs,search.rs,index.rs,runner.rs,github.rs,publish.rs,scanner.rs,pluginverify.rs,loop_readiness.rs,skills.rs,pkgtxn.rs}`

- **Lockfile (`lockfile.rs`)**: `noko-lock.json` (fallback `riela-lock.json`), `LockFile { lockfile_version: 1, generated_by: "noko", packages: BTreeMap<String, LockEntry> }`, deterministic serialization.
- **Registry Selection, Search, Refresh, Index (`registries.rs`, `search.rs`, `index.rs`; `p5-pkgmanager-runner.md` TASK-002, TASK-008)**:
  - `select_registries` precedence (`--registry-url` -> `--registry <id>` -> `--local-path` -> all configured), ordered candidate roots (`--local-path` -> configured `localPath` -> `<wd>-packages/packages` -> `$HOME/.noko/registries/<key>`), `registry-index.json` precedence over dir scan.
  - Cache refresh via `noko-httpx` (`GET https://raw.githubusercontent.com/<owner>/<repo>/<branch>/registry-index.json`, triggered by `--refresh` or `search` with zero local/sibling/cached roots and no `--local-path`), atomic write via `noko-fsafe`.
  - Case-insensitive search, `--tag`/`--backend` any-match, sorted `(name ASC, directory ASC)`, `--limit`, text/table layouts, `Next:` hints.
  - `generate_index`: validates manifests AND verifies `noko-pkg-sha256-v1` digests (`D21-W6-06`), single-percent-encoded `archiveURL`, `--check` staleness error, dual-schema reader (`read_subset`, `read_archive_entries`).
- **`run` and `temp-run` (`runner.rs`; `p5-pkgmanager-runner.md` TASK-003, TASK-008, TASK-009)**: resolves installed/local/archive source (temp extraction in `<wd>/.noko/tmp/nokopkg/<uuid>` with RAII `Drop` cleanup), `--dry-run`, consumer-side `WorkflowExecutor::run_package_workflow`, propagates exact `exit_code`, rejects `--scope direct` with exit `2`.
- **GitHub Source & Publish (`github.rs`, `publish.rs`; `TASK-006`, `D21-W6-07`)**: strict GitHub URL validation, argv-only `noko-procrun` honoring `NOKO_GIT_EXECUTABLE` (fallback `RIELA_GIT_EXECUTABLE`) in both checkout & publish, stdout-only `rev-parse HEAD` validated against `^[0-9a-f]{40}$`, publish staging under `<wd>/.noko/`, `--dry-run` non-mutating `PublishRecord`, `Direct`/`PullRequest` (`noko/publish-<key>`) transport using injected `Clock`.
- **Scanner, Plugin Verification, Loop Readiness, Skills (`scanner.rs`, `pluginverify.rs`, `loop_readiness.rs`, `skills.rs`)**: `Off|Warn|Reject`, 7 static rules (`<= 512 KiB` UTF-8 via `noko-fsafe::Root`), `[REDACTED]` excerpts, `pluginverify` digest & action binding check, `loop_readiness_issues`/`loop_notification_warnings`, 5-vendor skill projection (`codex|claude|cursor|agents|gemini`).
- **Unified Recoverable `pkgtxn` Commit Protocol (`pkgtxn.rs`, `D21-W6-05`)**:
  - Exclusive `noko-flock` on `<scope-root>/packages/.packages.lock` + startup `recover_pkg_txn()` sweeping stale `.pkg-txn.json.tmp-*`.
  - Single self-checksummed atomic journal `<scope-root>/packages/.pkg-txn.json` (`{ schemaVersion: 1, digest: "sha256:<64-hex>", record }`, ZERO separate sidecar file) published/transitioned via single-file `write_atomic` and retired via single `unlink_at(".pkg-txn.json") + fsync(parent)`.
  - Forward apply (`ApplyingTrees`): vacates overwritten/removed live targets to `.noko-*-backup-<txn>` via `rename_exclusive` + `fsync(parent)`, then publishes staged targets via `rename_exclusive(stage, live)` + `fsync(parent)`.
  - Dual-path single durable commit point: `lock_changed == true` -> `rename(staged_lockfile, noko-lock.json) + fsync(parent)` in `CommittingLock`; `lock_changed == false` (unchanged-lock `ci`) -> single-file `write_atomic(".pkg-txn.json", Committed)` after verifying live trees & lockfile digest.
  - **Idempotent Rollback (`Preparing | ApplyingTrees`, or `CommittingLock && lock == before_lock_digest`)**:
    - Step A: Pre-mutation no-follow classification of every `(live_path, backup_path)` against `(before_digest, after_digest)` (any unexplained state fails closed `AmbiguousPackageTransaction` mutating nothing).
    - Step B: Fresh install vacates `live == A` to `.noko-*-discard-<txn>` via `rename_at` + `fsync(parent)`. Overwrite/remove (`before_digest == Some(B)`): (1) occupied uncommitted replacement (`backup == B`, `live == after_digest`): vacate `live` via `rename_at(live, .noko-*-discard-<txn>/<key>) + fsync(parent)` then restore via `rename_exclusive(backup, live) + fsync(parent)` (zero `ENOTEMPTY`); (2) absent live + `backup == B`: `rename_exclusive(backup, live) + fsync(parent)`; (3) absent backup + `live == B`: idempotent no-op; (4) other: rejected in Step A.
    - Step C: verify `noko-lock.json == before_lock_digest`, sweep `.noko-*-discard-<txn>`, `.noko-*-stage-<txn>`, `.noko-*-backup-<txn>`, `.pkg-txn.json.tmp-*` + `fsync(parent)`, single `unlink_at(".pkg-txn.json") + fsync(parent)`.
  - **Universal Reader Isolation**: under `LockMode::Shared`, stat `.pkg-txn.json` no-follow (ignoring unreferenced `.pkg-txn.json.tmp-*`); if `.pkg-txn.json` exists: read-only stores fail closed (`PendingPackageTransaction`); writable stores drop `Shared` -> acquire `Exclusive` -> run `recover_pkg_txn()` -> re-acquire `Shared` -> re-verify `.pkg-txn.json` absent -> read.

### T3: `noko-registry` — Lock Hierarchy, Activation, Workflow History, and Bundle Loader
**Parallelizable**: Yes (depends on `p5-dirtxn-retention` T1 `pinfs`)
**Files**: `crates/core/noko-registry/src/{lib.rs,package_view.rs,reglock.rs,activation.rs,wfhistory/{mod.rs,chunks.rs,identity.rs,inventory.rs,snapshots.rs},bundle/{mod.rs,loader.rs,extends.rs,noderef.rs}}`

- `PackageManifestView` (lightweight registry-side descriptor with zero `noko-pkgmanager` dependency).
- `reglock::Held` (non-global lock-holder token over `noko_flock::HeldToken`; strict global order `Catalog < Activation < sorted origin_ids`; `LockOrderViolation` on out-of-order acquire).
- `ActivationStore`: `<workflow_home>/workflow-state/activation.json` (`deactivated: BTreeMap<OriginId, ActivationRecord>`), `OriginId = "wfo_" + sha256hex(...)`, read-without-mkdir, atomic write requiring `Held::activation()`.
- `wfhistory`: Splitmix64 256-entry Gear CDC (`len >= 2048 && (rolling & 0x1fff == 0 || len == 16384)`, `"sha256-chunks-v1"`), `BundleIdentity`/`HistoryRoot` (contained, no symlinks, disjoint from `ownership_root`), ownership walk + `.noko-shared-nodes` (legacy `.riela-shared-nodes`), immutable `snapshots/<id>/` & `chunks/` (`0444`/`0555`, schema 1 & 2 reads, newest-first pagination `1..=1000`, non-overwriting restore, never repairs corrupt chunks).
- `bundle`: `ResolvedBundle`, containment (except `Direct`), `AuthoredOverlay`, `extends` cycle detection (`<id>@<canonicalDir>`), cross-workflow `nodeRef` (`^[a-z0-9][a-z0-9-]{1,63}$`, cycle detection `a:b -> c:d`, local-wins merge, `SharedNodeActivationPolicy` against live registry root).

### T4: `noko-registry` — Mutable Registry (`PinnedExecutionRoot`), Catalog, Coordinator/Consolidation, Service, and Compact Catalog
**Parallelizable**: No (depends on T3 and `p5-dirtxn-retention` T3 `dirtxn`)
**Files**: `crates/core/noko-registry/src/{mutable/{mod.rs,store.rs,recovery.rs,pinned_exec.rs},catalog/{mod.rs,workflow.rs,plugin.rs},coordinator/{mod.rs,consolidate.rs},service/{mod.rs,editor_settings.rs},compact.rs}`

- **Mutable Registry & Verified-Revision Execution Boundary (`mutable/*`, `D21-W6-09`)**:
  - Unified safe workflow ID grammar `^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$` (excluding `.registry-state`; legacy entries on disk remain readable).
  - 5-phase journaled replace & delete + `decide_mutable_recovery` (`ActAmbiguous` fail-closed).
  - Detached snapshot loading: configured paths (`configured_workflow_directory`, `origin_id`) are **display metadata only** and NEVER opened for execution or deferred reads.
  - **`Arc<PinnedExecutionRoot>` & `RegistryService::open_pinned_for_execution`**: sealed via `noko-fsafe::seal_execution_readonly` (`0500` dirs, `0500` owner-executable files where `source_mode & 0o100 != 0`, `0400` non-executable files where `source_mode & 0o100 == 0`, stripping `0o7277`). All execution-bearing bundle-relative paths resolve strictly beneath `PinnedExecutionRoot`. `Drop` cleans up via `remove_sealed_tree` (unless transaction marker exists). Deferred `open_pinned_for_execution(origin_id, expected_mutable_registry_digest, expected_definition_revision)` verifies under workflow lock and returns `seal_execution_readonly`-sealed `Arc<PinnedExecutionRoot>` or fails closed with `RevisionChangedBeforeLaunch`.
- **Deterministic Multi-Scope Workflow & Plugin Catalog (`catalog/*`, `D20`, `D16`)**:
  - Workflow precedence ranks `0..5` (`ProjectAuthored < UserAuthored < ProjectPackage < UserPackage < UserMutable < Direct`), scope filters, `INVALID_ORIGIN`, `WORKFLOW_DEACTIVATED`, fail-closed `DigestMismatch` (zero silent fallthrough to lower-precedence shadow).
  - Plugin precedence ranks `0..2` (`ProjectPlugin < UserPlugin < EmbeddedOfficialManifest`), `noko/<name>` & legacy `riela/<name>` aliases, `PluginDisabled`, `ExcludedStandaloneOnly` (`noko/apple-*`, `riela/apple-*`), `DigestMismatch`, `AmbiguousBinding`, pinned executable independent of runtime args, `effective_scopes = manifest.host_scopes ∩ caller_policy_ceiling`.
- **Coordinator, 4-Phase Consolidation, Revision-Guarded Service, Editor Settings, Compact Catalog**:
  - `Coordinator::coordinated` (`Catalog -> Activation`), 4-phase consolidation (`Prepared -> ReplacementPublished -> RetiringSources -> Committed`) + fail-closed `decide_consolidation_recovery`.
  - `DefinitionRevision = sha256(raw workflow.json bytes)`, inside-lock + detached-copy `expected_definition_revision` CAS (`REGISTRY_CONFLICT`, 512 KiB cap), `EditorNodeSettings` copy-on-write (`asset_revision`, web redaction), `CompactCatalog` (`specialist-catalog.json`, streaming `ClosureRevision`, cursor pagination `1..=200`).

### T5: `noko-registry` — Definition Service, Routine Service, and GraphQL Provider Seams
**Parallelizable**: Yes (depends on T4; zero SQL, zero Phase 6 crate imports)
**Files**: `crates/core/noko-registry/src/{definition/{mod.rs,patch.rs,drift.rs,service.rs},routine/mod.rs,gqlprovider/{mod.rs,retain.rs}}`

- `definition`: consumes `DefinitionStore` trait (zero SQL); strict RFC 6902 JSON Patch subset (`add|remove|replace|test`, RFC 6901 `~0`/`~1`, no leading-zero indices, root `remove` rejected); canonical `Document` (`formatVersion: 1`); `classify_drift`, `sync_from_source_if_untouched` (`"service-auto-sync"`), `seed_if_absent`, `import_definition`, `update`/`update_prompt`/`restore`/`undo`/`redo` (non-blank `reason`, `expected_version_id`), `diff`, `prune`/`purge_history`, atomic `export`.
- `routine`: consumes `RoutineStore`, `noko-cron`, `noko-routine`, optional `bot_exists`; atomic SQLite + `<event_root>/sources/<id>-cron.json` + `bindings/<id>-binding.json` with rollback on partial failure; `set_overlap_policy` 3-key surgical patch; `complete` disables files and calls `Activator`.
- `gqlprovider`: Phase 6 traits (`noko-graphql`/`noko-ask`), web-principal guard (user scope + `origin_id`, inline `<= 512 KiB`, mandatory `expected_definition_revision`, denies `consolidate`), constant-time HMAC-SHA256 `$nokoRetain` (accepts `$rielaRetain`) bound to `principal_id || 0x00 || origin_id || 0x00 || revision || 0x00 || pointer || 0x00 || sha256(canonical(value))`, `/nodes` & `/steps` ID rebinding, Ask `authoring_projection`.

---

## 3. Required Test Cases (`input -> expected outcome`)

- **`noko-pkg-sha256-v1` & Manifest Strictness (T1, `W6-DES-02`, `D21-W6-06`)**:
  - Exact canonical byte vectors for workflow-only, plugin-only, and combined packages -> all three produce distinct deterministic digests matching across producer and verifier.
  - Modifying workflow-selection field in `noko-package.json` OR `actions[0].executable` / `workflow_ids` / `host_scopes` in `noko-plugin.toml` -> changes digest and fails `ci`/resolution verification.
  - Collision fixture `{"a": "alpha\npath:b\nbeta"}` vs `{"a": "alpha", "b": "beta"}` -> distinct digests.
  - Standalone NFC `"caf\u{00e9}.txt"` vs NFD `"cafe\u{0301}.txt"` -> identical digest; archive/dir containing BOTH -> fails closed with `DuplicateNormalizedPath`.
  - Newly emitted `noko-package.json` with `integrity.format = "noko-pkg-sha256-v1"` -> passes strict unknown-key decode; unknown `format` -> `INVALID_MANIFEST`; both `noko-package.json` and `riela-package.json` present -> `DUPLICATE_MANIFEST`; symlink root/entry -> `UnsafeEntry`.
- **Package Parity & Recoverable `pkgtxn` Matrix (T2, `W6-DES-03`, `W6-DES-06`, `D21-W6-05`, `D21-W6-07`)**:
  - Search with zero local/sibling/cached roots -> auto-refreshes `registry-index.json` atomically; `temp-run` with nonzero workflow exit -> propagates exact exit code and removes temp dir on `Drop`; `--dry-run` publish -> writes zero remote/checkout mutations.
  - `pkgtxn` single-file `.pkg-txn.json` crash matrix: interrupt before/after initial `Preparing` rename, before/after `ApplyingTrees -> Committed` swap (unchanged-lock `ci`!), before/after lockfile rename (`lock_changed == true`), and before/after single `unlink_at(".pkg-txn.json")` -> every case cleanly rolls back or finishes cleanup with zero mismatch.
  - Nonempty-directory overwrite rollback (A v1 in backup, A v2 live): interrupt (a) before vacating live, (b) immediately after vacating live to `.noko-pkg-discard-<txn>`, (c) immediately after `rename_exclusive(backup, live)` -> every restart restores v1 + old lockfile + retires `.pkg-txn.json` with zero `ENOTEMPTY`; unexplained live v3 -> `AmbiguousPackageTransaction` mutating nothing.
  - Universal reader isolation: crashed writer leaves `.pkg-txn.json` -> read-only store fails closed (`PendingPackageTransaction`); writable store recovers under exclusive lock before exposing consistent state; corrupt/tampered `.pkg-txn.json` -> `AmbiguousPackageTransaction`.
  - GitHub checkout/publish: stderr warning on `rev-parse HEAD` never contaminates `git_revision`; `NOKO_GIT_EXECUTABLE` honored in both paths; `FakeClock` timestamps.
- **Mutable `PinnedExecutionRoot` & Resolution (T4, `W6-DES-05`, `D20`, `D16`, `D21-W6-09`)**:
  - Resolve mutable R1 containing `0755` `command.executable` and `0644` prompt asset -> `PinnedExecutionRoot` seals executable as `0500` (directly runnable) and asset as `0400` (non-executable); concurrently replace live registry with R2 before launch -> immediate launch runs R1 only; deferred `open_pinned_for_execution` with R1 digest fails closed (`RevisionChangedBeforeLaunch`); deferred open while R1 unchanged returns `0500`/`0400` sealed snapshot.
  - Higher-precedence package with `DigestMismatch` when valid lower-precedence shadow exists -> fails closed (`DigestMismatch`), never falls through.
  - Two enabled plugins in winning scope binding same `workflow_id` -> `AmbiguousBinding`; `noko/apple-mail` -> `ExcludedStandaloneOnly`; runtime args never change pinned executable or exceed `policyCeiling`.

---

## 4. Verification Commands and Completion Criteria

Executed only after the global D17 & D21 gate is satisfied:

1. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-pkgmanager -p noko-registry` -> exits `0`.
2. `CARGO_TERM_QUIET=true cargo clippy -p noko-pkgmanager -p noko-registry --all-targets -- -D warnings` -> exits `0`.
3. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest` -> exits `0` (verifies acyclic `noko-pkgmanager -> noko-registry`, zero Phase 6 imports, zero SQL in `definition`/`routine`/`gqlprovider`, zero `unsafe`, every `.rs` file `< 1000` lines).

### Completion Criteria

- [ ] T1-T2 (`noko-pkgmanager`) and T3-T5 (`noko-registry`) implemented cleanly under `unsafe_code = "forbid"` and `< 1000` lines/file
- [ ] All `PkgRegistryResolve.lean` and `DirTxnAtomicity.lean` invariants and `D21-W6-05`/`D21-W6-06`/`D21-W6-07`/`D21-W6-09` remediations verified by automated tests
- [ ] All verification commands exit `0`
- [ ] Progress Log updated

---

## 5. Progress Log

### Session: 2026-11-28 (PLAN-WAVE-6 Step 4 Plan Authoring)
**Tasks Completed**: Authored gated Phase 5 Package Manager & Workflow/Plugin Registry implementation plan from accepted `design-docs/specs/design-work-pkg-registry.md`.
**Notes**: Gated by D17/D21; Rust implementation begins after Wave 6 Lean 4 specifications (`w6-lean-pkg-registry-resolve`, `w6-lean-dirtxn-atomicity`) and `p5-dirtxn-retention` T1-T3 land.

## Related Plans

- **Governed By**: `impl-plans/completed/w6-lean-pkg-registry-resolve.md` (`formal/NokoSpec/Runtime/PkgRegistryResolve.lean`), `impl-plans/completed/w6-lean-dirtxn-atomicity.md` (`formal/NokoSpec/Runtime/DirTxnAtomicity.lean`)
- **Depends On**: `p5-dirtxn-retention.md` (T1-T3 `pinfs`/`dirtxn`), `p0-foundation-workspace.md`, `p0-foundation-fs-flock.md`, `p0-foundation-http-retry.md`, `p0-foundation-sqlite-process.md`
