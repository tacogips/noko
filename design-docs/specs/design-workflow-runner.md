# Workflow Engine, Runner Core, Distributed Execution, and Specialist Stack Design

This document specifies the Phase 4 Rust workflow engine architecture for `noko`: workflow modeling and validation, memory and versioned history, relational session persistence, loop convergence engineering, the sequential and nested/fanout workflow runner, distributed controller/worker execution, specialist supervisor coordination, session observability, control-surface parity, and the corresponding Lean 4 formal specifications under `formal/NokoSpec/Core/`.

Node Stall Watchdog and Escalating Recovery (D18) is specified in detail in [design-node-stall-recovery.md](design-node-stall-recovery.md) and integrated into the runner lifecycle defined here.

---

## 1. Overview and Binding Architectural Decisions

`noko` delivers complete capability parity with the read-only reference repositories (`vemna` and `riela`) while implementing an optimal, idiomatic **Rust** workspace architecture with **Lean 4** formal specifications per [decisions.md](decisions.md) (D1–D21):

| Decision | Impact on Phase 4 Design |
|---|---|
| D1–D13 | Preserves upstream capabilities and security invariants: fail-closed validation, symlink-safe pinned I/O, secret redaction, environment injection (no ambient `std::env::var`), no `kaiba`/`monja` integrations, and no `"gateway"` in user-facing surface (D12). |
| D14 | Primary binary `noko`, companion binaries `noko-*`, runtime dir `.noko` (reading `.vemna` / `.riela` fallbacks), env vars `NOKO_*` (reading `VEMNA_*` / `RIELA_*` fallbacks), built-in plugin ids `noko/<name>` (accepting legacy `vemna/<name>` and `riela/<name>` aliases during deserialization). |
| D15 & D19 | Idiomatic Rust-native design rather than literal Swift or Go translation: Cargo workspace crates for compile-time isolation, algebraic `enum` state machines and newtypes, `thiserror` typed errors, `serde` derives, `tokio` structured concurrency (`CancellationToken`, `JoinSet`, `Semaphore`, `watch`/`mpsc`), injected `Clock` and `RuntimeEnv` traits. Drops Swift-isms (`swiftjson`, Foundation date quirks) and Go-isms (`context.Context` plumbing, `internal/` mirroring, sentinel error strings). |
| D16 | Apple macOS commands (`noko-apple-*`) are standalone macOS CLI tools only and are **never** built-in `noko` workflow plugins or surface rows in the workflow plugin catalog. |
| D17 | Complete, sorry-free Lean 4 formal specifications and proofs under `formal/NokoSpec/Core/` (10 modules imported via `formal/NokoSpec/Core.lean` and `formal/NokoSpec.lean`) verified with `cd formal && lake build` (`-DwarningAsError=true`) before Rust production code begins. |
| D18 | Built-in Node Stall Watchdog with workflow-default and per-node/per-step `stall_threshold_seconds`, `nudge` / `rerun` primary recovery, bounded nudges (`<= max_nudges`, default `2`), progress-reset, and deterministic escalation to fresh-session handover-prompt restart, proved in `formal/NokoSpec/Core/NodeStallWatchdog.lean`. |
| D20 | Rename `addon` to **`plugin`** throughout `noko` (CLI, docs, configs, Rust types/crates, surface catalog, and Lean 4 specs). Adopt **`herdr`-style manifest-and-subprocess plugins** (`noko-plugin.toml` with `[[build]]`, `[[actions]]`, `[[events]]`, `[[startup]]`, subprocess execution with injected `NOKO_*` environment variables, managed via `noko plugin {install,uninstall,update,link,unlink,enable,disable,list,config-dir,action,log}`). All former gateway-class add-ons live in loosely-coupled official plugin crates executable both as `noko` plugins and standalone `noko-<tool>[-tier]` CLIs; `noko-runner` invokes both built-in runtime workflow plugins and manifest plugins exclusively through the injected `PluginResolver` trait with zero coupling to plugin crates. |
| D21 | Zero-omission traceability across `riela` and `vemna`, substantive sorry-free Lean 4 verification, and **upstream defect remediation**: never port upstream bugs, fragilities, or insecure patterns from `riela` or `vemna`. Section 12 documents every Phase 4 upstream defect remediated in `noko` for inclusion in `design-docs/specs/design-verification-cutover.md`. |

### Explicit Exclusions

- `kaiba` and `monja` integrations (`kaiba/*` plugins, `kaiba.instance-*` surface rows, `graphql.note-document`).
- Apple macOS commands as built-in workflow plugins (standalone macOS CLI tools only per D16).
- Any `"gateway"` terminology in user-facing CLI commands, help text, surface catalogs, error prose, or documentation (D12).
- Swift migration bookkeeping (`SwiftDeletionReadiness`, `SwiftPackagingReadiness`), C shims, and Swift-emitter golden capture tooling.
- Production Rust code in `src/` and edits to `Cargo.toml` (out of scope for the planning and Lean 4 specification wave).

### Persisted and Wire Contract Continuity

Workflow packages and external callers rely on established JSON wire keys and structural payload conventions. `noko` preserves workflow-facing runtime keys (`_rielaInput`, `$rielaElidedKeys`, `$rielaSameAs`, `$rielaSpilled`, `_rielaCrossWorkflow`, `_rielaHistoryContract`, `dynamicWorkflowResult`, `fanoutJoin`, `loopGuardOutcome`, `stallRecovery`, `git_finalization_evidence_invalid:`) and canonical sorted-key SHA-256 digests, while using native `serde_json` + RFC 3339 UTC timestamps in Rust types, canonical `plugin` naming throughout Rust APIs/CLI/Lean specs/new schemas (accepting legacy `"addon"` / `"addonId"` / `vemna/<name>` / `riela/<name>` workflow JSON aliases strictly at the deserialization boundary per D14/D20), and clean `noko` naming in user-facing diagnostics and prompt command guidance (`noko memory ...`, `noko plugin ...`).

---

## 2. Rust Workspace Crate Topology and Dependency Boundaries

Compile-time Cargo crate boundaries enforce module isolation cleanly (replacing Go link-time import checks):

```mermaid
flowchart TD
    S["noko-surface (zero deps)"]
    WF["noko-workflow (includes leaf types)"]
    MEM["noko-memory"]
    SES["noko-session (pure traits & models)"]
    SQL["noko-store-sqlite (SQLite runtime stores)"]
    LOOP["noko-loop"]
    DIST["noko-distributed"]
    RUN["noko-runner (no sqlite/memory/bot deps)"]
    SPEC["noko-specialist"]
    OBS["noko-observe"]

    WF --> SES
    WF --> SQL
    SES --> SQL
    MEM --> SQL
    WF --> LOOP
    WF --> DIST
    SES --> LOOP
    SES --> DIST
    SES --> SPEC
    SQL --> SPEC
    SES --> OBS
    LOOP --> OBS
    WF --> RUN
    SES --> RUN
    LOOP --> RUN
    DIST --> RUN
    SQL -.->|tests/ E1 harness & binary root| RUN
    MEM -.->|tests/ E1 harness & binary root| RUN
```

| Crate | Responsibility | Phase 4 Implementation Plan |
|---|---|---|
| `noko-workflow` | Authored & materialized workflow models, raw/typed/semantic validation, `extends` inheritance, requirements, retry, branch expressions, input filters, fanout waves/change evidence, dynamic workflow policy, instances, callee/temporary resolution, 6-field cron, event overlap, failure diagnostics, plus cycle-free leaf types (`placement`, `loop_model`, `loop_evidence`, `handover`, `review_finding`). | `impl-plans/active/p4-workflow-model-validate.md` |
| `noko-memory` | Per-id SQLite memory record store, versioned history engine, reverse-delta migration, CAS snapshots, history retirement, KV store + 2-slot write-intent store, bounded retrieval cache, routine store, retention planner & data GC. | `impl-plans/active/p4-memory-history.md` |
| `noko-session` | Pure, SQLite-free session & message models, store traits (`SessionStore`, `NestedInvocationStore`, `RuntimeTx`, `SnapshotLoader`), in-memory `MemStore`, output schema validator, staged publication, adapter/followup/prompt/nodepayload/runevent contracts. | `impl-plans/active/p4-session-store.md` |
| `noko-store-sqlite` | Concrete SQLite persistence crate implementing `noko-session` traits: runtime/message/definition stores (`Tx` caller-transaction handle), schema lock, content-addressed execution rows & payload release, nested invocation journal, family deletion, startup identities, web summaries. | `impl-plans/active/p4-session-store.md` |
| `noko-loop` | Pure loop engine depending on `noko-workflow` and `noko-session`: gate parser, finding fingerprinting, convergence tracker, completion-review routing reconciliation, terminal corridor selector, loop policy evaluator, saturating cost accounting, recovery lineage, evidence projector/diff/regression verdict, notifications, workflow stats. | `impl-plans/active/p4-loop-convergence.md` |
| `noko-runner` | Sequential runner core, node dispatch, prompt guard, monitored step execution, optional step supervisor, memory & activity traits, mock scenario adapter, Node Stall Watchdog (D18), nested/cross-workflow/dynamic/fanout execution, loop guard & terminal reserve, rerun/preserved history, git finalization evidence, operator cancellation. Library `[dependencies]` exclude `noko-store-sqlite`, `noko-memory`, and bot crates completely; E1 integration tests live under external `noko-runner/tests/` targets using `[dev-dependencies]`. | `impl-plans/active/p4-runner-core.md`, `p4-node-stall-recovery.md`, `p4-runner-nested-fanout.md` |
| `noko-distributed` | Worker/job/lease/artifact models, cross-process `StoreLock`, atomic snapshot & job archive, no-follow artifact store, file-backed `JobController`, `QueuedNodeExecutor` with stop-proof, confined `WorkerExecutor` & `WorkerLoop`. | `impl-plans/active/p4-distributed-controller-worker.md` |
| `noko-specialist` | Specialist supervisor relational store (depending on `noko-session` and `noko-store-sqlite` for shared runtime DB + caller-tx), pure deterministic request router, launch phase fencing, head-of-line outbox & fenced delivery, monitor control polling, service lease, status replies & continuations. | `impl-plans/active/p4-specialist-surface-observe.md` |
| `noko-observe` | Read-only progress digests, cycle-safe session rollup tree, backend activity classifier and `Probe` registry (consumes `SnapshotLoader` trait from `noko-session`; zero SQLite dependency). | `impl-plans/active/p4-specialist-surface-observe.md` |
| `noko-surface` | Zero-dependency control-surface parity catalog, structural invariant checker, and `check_surface` bijection gate. | `impl-plans/active/p4-specialist-surface-observe.md` |

### Structural Boundary Rules

1. **Feature-unification-proof storage & bot isolation in `noko-runner`**: Concrete SQLite stores live in a dedicated `noko-store-sqlite` crate rather than behind a Cargo feature on `noko-session`. Because Cargo unifies features across combined workspace and binary builds, splitting `noko-session` (pure traits/models) from `noko-store-sqlite` (SQLite implementation) guarantees that `noko-runner/src/` cannot reference concrete SQLite store types, `rusqlite`, `noko-memory` concrete stores, or bot crates in **both** standalone builds and combined binary/workspace builds (e.g., binaries linking `noko-runner` alongside `noko-specialist`). The E1 integration harness lives in external integration test targets (`noko-runner/tests/`) consuming `noko-store-sqlite` and `noko-memory` via `[dev-dependencies]`, which are invisible to `noko-runner`'s library target at compile time; verified independently via `CARGO_TERM_QUIET=true cargo tree -p noko-runner -e normal`.
2. **Strict acyclic Cargo crate DAG**: Leaf data types (`placement`, `loop_model`, `loop_evidence`, `handover`, `review_finding`) live in `noko-workflow` so `noko-workflow -> noko-session -> {noko-store-sqlite, noko-loop, noko-distributed} -> {noko-runner, noko-specialist, noko-observe}` is strictly acyclic; `noko-surface` imports no `noko-*` crate.
3. **No ambient globals**: Clocks (`Clock`), randomness/IDs (`IdGenerator`), environment maps (`RuntimeEnv`), and filesystem roots (`PinnedRoot`) are injected explicitly.
4. **File size discipline**: Every Rust source file stays under 1,000 lines, split cleanly by domain responsibility.

---

## 3. Workflow Model, Validation, and Evaluation (`noko-workflow`)

### 3.1 Authored vs. Materialized Workflow Graph

`AuthoredWorkflow` models raw `workflow.json` inputs (optional `steps` synthesized 1:1 from `nodes`, `extends` inheritance declaration, `defaults`, `nodes[]`, `steps[]`, `transitions[]`, `loop`, `trigger_defaults`, `admission`). Materialization produces an immutable `WorkflowDefinition` containing:

- Validated newtypes (`WorkflowId`, `NodeId`, `StepId`, `TransitionLabel`) and normalized built-in plugin names (`noko/<name>`, accepting legacy `vemna/<name>` and `riela/<name>` aliases during deserialization, rejecting `kaiba/` and standalone Apple commands per D16/D20).
- Node contracts (`Agent`, `Command`, `Container`, `Plugin` [accepting legacy wire alias `"addon"`], `Projection`, `Sleep`) with declarative `SandboxPolicy`, `CommandLocks`, `PluginContainerPolicy`, `BackendPolicy`, `FailureDiagnosticsPolicy`, `StallRecoveryPolicy`, `MemoryDeclaration`, `InputFilter`, `Placement`, `HandoverDeclaration`, `StepRetryPolicy`, and `StepLoopMetadata`.
- Transition variants modeled as an algebraic `enum TransitionTarget`:
  - `Local { to_step_id, condition, label }`
  - `CrossWorkflow { workflow_id, entry_step_id, resume_step_id, condition, label }`
  - `DynamicWorkflow { resume_step_id, policy, condition, label }`
  - `Fanout { fanout_decl, target_step_id, join_step_id, external_workflow_id, condition, label }`

### 3.2 Three-Boundary Validation Pipeline

Validation preserves exact separation between structural, typed, and resolved semantic checks:

1. **Raw JSON Layer (`validate_authored_bytes`)**: Operates on `serde_json::Value` to distinguish missing fields, explicit `null`, strict integer vs. float, booleans, and unknown keys inside strict objects (`nodes`, `steps`, `sessionPolicy`, `nodeRef`, `inputFilters`, `memories`, `retry`, `triggerDefaults`, `stallRecovery`).
2. **Typed Authored Layer (`validate_authored_typed`)**: Enforces typed step/node contracts, effective session policy, typed fanout declarations, field-local `stallRecovery` bounds, and overlap settings.
3. **Materialized Semantic Layer (`DefaultValidator::validate` / `validate_with_payloads`)**:
   - Duplicate node/step ID rejection (every occurrence reported).
   - Reference closure: `entry_step_id`, manager references, local `to_step_id`, `resume_step_id`, and `join_step_id` must all exist in `steps`.
   - Mutual exclusions: `plugin.sandbox` and `plugin.container` cannot be combined; `projection` cannot combine with remote `placement`; native structured output cannot combine with incompatible session reuse.
   - Resolved `stallRecovery` check per materialized step (`stall_threshold_seconds >= check_interval_seconds`; see [design-node-stall-recovery.md](design-node-stall-recovery.md)).
   - Output contract schema preflight (`jsonSchema` / `jsonSchemaFrom`, reserved `handover` key, conditional-label schema rules), literal plugin template dependency walk (stop set: `git-commit`, `git-push`, `git-publish-branch`), and mutually exclusive session entry mode validation (`fresh`, `resume`, `rerun`).
   - **Trusted Plugin & Manifest Action Validation (`ValidationContext`)**: The runner/composition root supplies `ValidationContext` with both (a) the built-in/official plugin catalog (canonical `noko/<name>`, accepting legacy `vemna/`/`riela/` aliases at deserialization) and (b) a trusted, pre-resolved set of enabled `herdr`-style manifest plugin actions (`ResolvedPluginAction { canonical_id, package_id, action_name, version, integrity_digest, manifest_root, entrypoint, enabled }`) produced by the host's package resolution layer (never discovered ad-hoc from inside a node sandbox). Every `Plugin` node reference MUST resolve unambiguously to either:
     1. an allowed built-in/official catalog entry (subject to tier validation and D16/kaiba exclusions), OR
     2. **exactly one** (`matches.len() == 1`) **enabled** manifest action in `ValidationContext` matching by `action_name` or `<package_id>/<action_name>`, matching the declared `version` when supplied, and satisfying verified `integrity_digest` / checksum commitments when supplied (preserving the uniqueness and integrity verification semantics of `riela/Sources/RielaCLI/WorkflowInstalledAddonRequirements.swift` adapted to D20 `herdr`-style manifests without reviving Swift native-bundle ABI or relaxing D16 exclusions).
     Missing, disabled, ambiguous (`matches.len() > 1`), version-mismatched, integrity-mismatched, `kaiba/*`, or standalone Apple (`noko-apple-*`) references fail preflight before any dispatch. Preflight binds the resolved `AuthorizedPluginTarget` (built-in canonical ID or verified manifest action identity `{ package_id, action_name, version, integrity_digest }`) onto the validated step context so dispatch consumes the exact identity verified at preflight.

### 3.3 Resolution and Evaluation Engines

- **Inheritance (`inherit`)**: Acyclic `extends` resolution merging defaults, node registries, steps, and replacements with deterministic conflict diagnostics.
- **Requirements (`requirements`)**: Computes required backends, environment variables, and runtime capabilities (`unsupported_features(def, supports_live_cross_workflow)`).
- **Branch Expressions (`expr`)**: Pure lexer and recursive-descent evaluator over routing flags (`when`) and payload fields (`==`, `!=`, `<`, `<=`, `>`, `>=`, `&&`, `||`, `!`, membership, null checks).
- **Input Filters (`inputfilter`)**: Deterministic mention/channel filters plus pluggable embedded JS evaluator trait (`JsEvaluator`) yielding `Allow | Skip(reason)` with structured issue logging.
- **Retry & Template Refs (`retry`)**: Exponential backoff with deterministic jitter, retry classification, `[rielaRetry ...]` diagnostic suffix, and template reference dependency classification.
- **Fanout Waves & Change Evidence (`fanout`)**: RFC 6901 JSON Pointer extraction (`items_from`, `context_from`), dependency-aware wave scheduling (`select_wave`), and workspace file-change snapshot/reduction (`ChangeEvidence`).
- **Dynamic Policy & Instances (`dynamic`, `resolve`, `instance`)**: Bounds resolution, allowlist enforcement, temporary workflow payload decoding/materialization, authored overlays, and workflow instance patching.
- **Cron & Event Overlap (`cron`, `overlap`)**: Six-field cron parser/matcher (`PreviousOccurrence` up to 9-year lookback with DST handling, `MaximumCatchUpSeconds = 3600`, `ExpressionEvery` shorthand) and binding > workflow > default overlap resolution (`Skip | CancelRunning | Queue(max_queued) | Concurrent(max_concurrent)`).

---

## 4. Memory, Versioned History, KV/Write-Intent, Cache, and Retention (`noko-memory`)

### 4.1 Memory Record Store and Evolution History

- **Storage isolation**: One SQLite database per validated `memory_id` under `<root>/<memory_id>.sqlite`. Distinct pragma profile: `busy_timeout = 5000`, `foreign_keys = ON`, `auto_vacuum = INCREMENTAL` on new DBs, non-WAL journal mode, schema version `7` (supporting migrations `3->4->5->6->7`).
- **Access audit**: `load`, `load_all_workflows`, and `search` append `memory_entry_references` rows with a shared `referenced_at` timestamp; missing database reads return empty results without creating files or directories.
- **Attachments**: Files copied under private directories with SHA-256 integrity checks and symlink/hardlink refusal.
- **Versioned History Engine (`HistoryEngine`)**:
  - Reusable across `noko-memory` (external head mode: live `memory_entries` row verified by SHA-256 and byte length) and `noko-store-sqlite` definition store (stored head mode).
  - Canonical sorted-key JSON encoding and SHA-256 digests; supports commit, undo, redo, version reconstruction, JSON diff, chain import, retention (`apply_retention`, `retain_versions`), and lazy conversion of legacy schema 4..6 reverse-delta chains.
  - Irreversible history retirement executes in `BEGIN EXCLUSIVE` with `busy_timeout = 0` and `PRAGMA locking_mode = EXCLUSIVE`.
  - Compare-and-swap snapshots (`MemorySnapshot`) compute canonical scope SHA-256 over standardized symlink-resolved roots and enforce expiring retention pins.

### 4.2 KV Store, Write-Intent Store, and Retrieval Cache

- **KV Store (`KvStore`)**: Per-`store_id` SQLite DB (`busy_timeout = 5000`, no WAL, `user_version = 0`), keyed by `(scope, key)` with UTF-8 byte caps (`scope <= 512`, `key <= 1024`), prefix range scans, and `BEGIN IMMEDIATE` `compare_exchange` (`expected == None` requires absence, distinct from JSON `null`).
- **Write-Intent Store (`WriteIntentStore`)**: Two-slot alternating record (`write-intents-v1`, payload `<= 16 MiB`) over `KvStore` with `owner_sha256` verification, 8-attempt CAS contention bound (`IntentError::Contended`), absolute canonical root enforcement, `0700` directory / `0600` regular single-link file verification.
- **Retrieval Cache (`RetrievalCache`)**: Disposable bounded cache with `RICH` `application_id` ownership check (`user_version` in `0..=2`, else fail-closed `ForeignDatabase`), `journal_mode = DELETE`, `auto_vacuum = FULL`, `secure_delete = ON`, `0700`/`0600` permissions, fixed TTL (`1..=31_536_000s`, default `86_400s`), shared byte cap (`1..=68_719_476_736`, default `256 MiB`) with LRU eviction, revision-checked delete/protect, protected-capacity guard, bounded maintenance, and reserved `x-plugin-` (with legacy `x-gateway-` wire-compatibility recognition, never exposed in user-facing diagnostics per D12/D20) cache ID detection.

### 4.3 Routine Store, Retention Planner, and Data Garbage Collector

- **Routine Store**: SQLite persistence for scheduled routines (`Active | Disabled | Completed`), run counts, completion criteria/notes, overlap settings, and event source/binding linkage.
- **Retention & GC**: Pure retention configuration parser, log retention planner, terminal retention planner (producing deletable session families respecting pins and active runs), and safe garbage collector over aged logs, handover artifacts, git refs, and task scratch directories.

---

## 5. Session Model, Relational Persistence, and Publication (`noko-session`, `noko-store-sqlite`)

### 5.1 Domain Model and State Machine

- **Newtypes**: `SessionId` (`^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`, no `/` or `..`), `ExecutionId`, `CommunicationId`, `WorkflowId`, `StepId`, `NodeId`.
- **Algebraic Status Types**:
  - `SessionStatus`: `Created | Running | Suspended | Completed | Failed | Cancelled` (terminal iff `Completed | Failed | Cancelled`).
  - `ExecutionStatus`: `Running | Completed | Failed | Cancelled`.
  - `FailureKind`: `AdapterFailure | PolicyBlocked | NodeTimeout | PromptTooLarge | MaxStepsExceeded | BudgetExceeded | LoopNotConverging | Stalled | CrossWorkflowDispatchFailed | FanoutDispatchFailed | Cancelled | InvalidOutput | Unknown(String)`.
  - `MessageLifecycleStatus`: `Delivered | Consumed`; `MessageDeliveryKind`: `Direct | Broadcast | Fanout | CrossWorkflow`.
- **Inbox Resolution & Elision**: Resolves `_rielaInput` per step execution with `$rielaElidedKeys` / `$rielaSameAs` structural deduplication, review finding extraction (`ReviewFinding`), and `Snapshot::project` diagnostics.

### 5.2 Unified SQLite Runtime Store and Relational Invariants (`noko-store-sqlite`)

The runtime store manages `<root>/runtime-message-log.sqlite` (schema generation `13`) shared across session snapshots, execution rows, content-addressed payloads, message logs, nested invocation journals, workflow definitions, startup identities, and specialist/work/bot tables via a unified caller-transaction handle (`Tx<'_>`, never nesting `BEGIN`/`COMMIT`/`ROLLBACK` when supplied by a caller):

```rust
// Caller-transaction seam shared by session, definition, work, and specialist stores
pub trait RuntimeTx {
    fn save_snapshot_tx(&mut self, snap: &SessionSnapshot) -> Result<(), StoreError>;
    fn load_snapshot_tx(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError>;
    fn delete_family_tx(&mut self, family_ids: &[SessionId]) -> Result<u64, StoreError>;
}
```

#### Binding Relational Store Invariants (Formally Proved in `SessionStore.lean`)

1. **Schema Lock & Migrate-or-Discard**:
   - Writable opens acquire `<root>/.noko/runtime-schema.lock` (falling back to `.vemna`/`.riela` if present); read-only opens acquire it only when the DB is absent/empty; strict read-only opens take no lock.
   - Prepared-schema cache validates `(dev, ino, schema_version, user_version)` plus JSONB availability.
   - **Full Migration Chain Eligibility (`has_complete_path`)**: Registered step sources are `{2, 3, 9, 10, 11, 12}` targeting current generation `13`. `has_complete_path(stamped, 13, sources)` holds iff `stamped == 13` or every integer `g` in `stamped..13` is present in `sources`. Consequently:
     - Generations `9, 10, 11, 12` have an unbroken chain to `13` -> migrate (`GenerationMigrate`).
     - Generations `0` (unstamped with pre-stamping tables `workflow_runtime_snapshots` or `cli_workflow_sessions`), `1`, `2`, `3`, `4`, `5`, `6`, `7`, `8` have **no complete path to `13`** (the registered `2->3->4` steps stop at `4`, with no `4..8` bridge to `9`) -> `GenerationNoPath`.
     - Unstamped (`0`) with no pre-stamping tables -> `GenerationFresh` (stamp `13`).
     - `stamped > 13` -> `GenerationNewer` (hard error, never discard).
   - **Pure Discard Eligibility (`decide_discard`)**: A writable open may discard **if and only if** `stamped < 13`, `!has_complete_path(stamped, 13, sources)` (including stamps `2` and `3`), `definition_heads` is absent or empty, and at least one qualifying legacy table exists (`workflow_runtime_snapshots` OR `cli_workflow_sessions` OR `workflow_messages`). Non-empty `definition_heads`, `stamped >= 13`, migratable stamps (`9..=12`), unreadable databases, and read-only / strict-read-only opens **never** discard.
   - **Verified-Authority Confined Discard Guard**: Because POSIX `flock(2)` is advisory (binding only cooperating processes to an open file description) and `unlinkat(2)` removes directory entries by pathname rather than inode identity, neither directory ownership/mode (`0700`) nor advisory locks nor `same_file(before, after)` can exclude an independent same-UID process with directory write access from replacing `runtime-message-log.sqlite` or its `-wal`/`-shm` sidecars between final stat and removal (D21 `U-P4-09`). Automatic discard is therefore gated strictly on **established exclusive directory control** through probe and removal, with locks, mode checks, and identity checks acting only as **supporting checks**:
     1. **Runtime Exclusive-Control Precondition (Required; Fail-Closed by Default)**: Automatic discard is permitted **if and only if** the runtime root `<root>` operates under an established, attested **exclusive mutation boundary** (`ExclusiveRootAuthority`, absent/disabled by default on shared host directories) in which **no independent process retains write access to `<root>`'s database or sidecar directory entries** across probe and removal — specifically an OS-enforced isolation boundary (such as a dedicated service UID owning a `0700` `<root>` with no independent processes running under that UID, or a private mount/container/sandbox namespace whose `<root>` is unshared with independent writers) attested explicitly at store construction. Whenever an independent writer retains mutation access to `<root>` (including any ambient/shared owner-writable directory where another same-UID process can mutate directory entries), `ExclusiveRootAuthority` CANNOT be established: automatic discard MUST **fail closed with zero removals** (leaving the database and all sidecars untouched) and return a structured `StoreError::IncompatibleSchemaRequiresManualDiscard { path, stamped_generation }` error so an operator can intervene explicitly.
     2. **Supporting Checks & Strict Distinction Between Approved Database and Associated Sidecars**: Only when `ExclusiveRootAuthority` is established does the store execute the supporting checks under the exclusive cross-process `schemalock` (re-entered if already held by caller) inside `PinnedRoot` (`PinResolvedBase`, resolving only the root directory once, verified via `fstat` as owned by current EUID with `(mode & 0o022) == 0`):
        - *Approved Database (`runtime-message-log.sqlite`)*: Open `O_NOFOLLOW`, verify via `fstat` that it is a regular single-link file (`is_file() && nlink == 1`, owned by current EUID), record `db_before = (dev, ino)`, acquire non-blocking exclusive `flock(LOCK_EX | LOCK_NB)` on that fd across the read-only `O_NOFOLLOW` probe (`decide_discard == true`), and re-verify `same_file(db_before, db_after)` immediately before removal.
        - *Associated Sidecars (`runtime-message-log.sqlite-wal`, `runtime-message-log.sqlite-shm`)*: Strictly distinguished from the approved database and **never** blindly unlinked by name. Before unlinking the approved database, inspect each present sidecar entry in `PinnedRoot` with `O_NOFOLLOW`: every present sidecar MUST be a regular single-link file (`is_file() && nlink == 1`, owned by current EUID, never a symlink or directory), with its identity `sidecar_before = (dev, ino)` confirmed unchanged (`same_file(sidecar_before, sidecar_after)`) immediately before removal. If any present sidecar is a symlink, directory, hardlinked (`nlink != 1`), foreign-owned, or drifts in identity, **abort the entire discard with zero removals** (never removing an unrelated/symlinked sidecar and never leaving a partial delete).
     3. **Ordered Removal, Failure Handling, and Partial-Discard Reopen Recovery**: Because separate `unlinkat(2)` calls across the database and its sidecars are **not** all-or-nothing — and because a SQLite WAL may hold committed changes absent from the main database file — `noko` never removes the WAL while the main database remains reopenable, never ignores removal errors (remediating `vemna/internal/store/session/discard.go:82-85,108-120`), and never permits `GenerationFresh` or a discard-success report on a partial file set:
        - *Removal order (main database first, verified sidecars second)*: Under established `ExclusiveRootAuthority` and passing supporting checks for both the approved database and every verified present sidecar, unlink the **approved main database FIRST** (`runtime-message-log.sqlite`), and only after that succeeds unlink each **verified present sidecar** (`runtime-message-log.sqlite-wal`, `runtime-message-log.sqlite-shm`), checking every `unlinkat` return value.
        - *Failure during removal*:
          - **Zero-removal failure (`partial: false`)**: If unlinking the approved main database fails (e.g., `EIO`/`EACCES`), stop immediately without touching `-wal` or `-shm`, keeping the main database and its committed WAL state intact together on disk; return `Err(StoreError::DiscardRemovalFailed { path, partial: false, source })` without emitting a discard warning or permitting `GenerationFresh`.
          - **Post-removal failure (`partial: true`)**: If the main database is removed and a subsequent sidecar `unlinkat` fails (e.g., `-wal` or `-shm` returns `EIO`), the retired main database can no longer be reopened with missing WAL frames; invalidate the prepared-schema cache, close the held fd, and return `Err(StoreError::DiscardRemovalFailed { path, partial: true, source })` — never reporting discard success and never creating a fresh store on top of leftover sidecars.
        - *Verified clean outcome*: Only when the main database and every verified present sidecar are unlinked cleanly with zero remaining target entries (`runtime-message-log.sqlite`, `-wal`, `-shm`) in `PinnedRoot` does the store invalidate the prepared-schema cache, close the held fd, emit the discard warning, report `DiscardOutcome::Discarded`, and permit `GenerationFresh`.
        - *Interruption and orphan-sidecar reopen rule*: If a process exits before the main database `unlinkat` completes, both the main database and its committed WAL survive intact together for normal re-evaluation on reopen. If a process exits **after** unlinking the main database while leftover `-wal` or `-shm` sidecars remain, `GenerationFresh` is **blocked** on reopen (preventing SQLite from replaying stale WAL frames into a fresh database): without `ExclusiveRootAuthority`, fail closed with zero removals (`Err(StoreError::OrphanSidecarsPresent { .. })`); under established `ExclusiveRootAuthority` + `schemalock` + private single-owner `PinnedRoot`, verify every present orphan sidecar (`O_NOFOLLOW`, regular single-link EUID-owned non-symlink) and unlink all verified orphan sidecars checking every error — permitting `GenerationFresh` **only** once zero target entries remain clean in `PinnedRoot` (failing closed with `Err(StoreError::DiscardRemovalFailed { .. })` on any verification or unlink error).
2. **Terminal-Write Guard (`decide_terminal_write`)**:
   - **Work-Attempt Scope**: The guard applies **only** when a `work_attempts` row binds the session (`has_attempt == true`). Sessions without a `work_attempts` row bypass the guard (`Allowed`) so unrelated sessions and resumable fanout flows remain unaffected.
   - **Pending-Cancellation Gate (incoming terminal writes only)**: When `has_attempt == true`, incoming `status.is_terminal()`, and an unacknowledged `work_cancellations` row exists (`pending || pending_handover`):
     - Ordinary non-terminal writes (`Running`, `Suspended`, etc.) are permitted while cancellation is pending.
     - Incoming terminal writes fail with `StoreError::CancellationPending` **unless** one of two explicit settlement exceptions holds:
       1. `is_cancellation == true` (the write is the cancellation settlement itself), OR
       2. `status == Failed && failure_kind == Some(FailureKind::Stalled) && pending_handover == true` (a stalled failure expected by a pending handover).
   - **Stored-Terminal Immutability Gate**: When `has_attempt == true` and the currently stored snapshot is terminal (`Completed | Failed | Cancelled`), **any** write — including a non-terminal write such as `Running`, a differing terminal `(status, failure_kind)`, or a stale timestamp `incoming.updated_at < stored.updated_at` — fails with `StoreError::TerminalSnapshotConflict`. Only a rewrite satisfying `incoming.is_terminal() && incoming.status == stored.status && incoming.failure_kind == stored.failure_kind && stored.updated_at <= incoming.updated_at` is admitted.
3. **Content-Addressed Execution Rows & Reference-Counted Payload Release**:
   - Snapshots store header JSON (`_rielaExecutionStorage: "rows"`, canonical write witness, new execution count) plus per-ordinal rows in `workflow_runtime_executions`, content-addressed blobs in `workflow_runtime_payloads` keyed by `(root_session_id, sha256)`, and fragment edges in `workflow_runtime_payload_refs`.
   - Delta saves execute only when cached execution IDs are a prefix of the new execution list and the canonical witness matches.
   - A payload is eligible for deletion **if and only if** zero references exist in `workflow_runtime_executions`, `workflow_nested_invocation_refs`, and `workflow_runtime_payload_refs`. Recursive release sweeps unreferenced roots, deletes orphaned fragment edges, and sweeps again; it never deletes any reachable payload and always terminates.
4. **Family Deletion (`delete_family_tx`)**:
   - Pure guard `decide_family_deletion` refuses any family containing a `Running` session, a pinned session, or a session referenced by any snapshot/journal outside the deletion set.
   - On approval, deletes session rows, execution rows, nested journal rows/refs, and sweeps newly unreferenced payloads within the caller's transaction while leaving all external families bit-for-bit unchanged.
5. **Nested Invocation Journal**:
   - Invocation key: lowercase hex SHA-256 over big-endian `u64` length-prefixed `(parent_session_id, source_step_execution_id, branch_id)` (fanout receipt uses `"fanout-join"` as the third element; parent `communication_id` is `nested-<first 32 hex>`).
   - Phase precedence: `RecoveryRequired > Delivered > ChildTerminal > Prepared`.
   - Reservation is idempotent on structural equality and fails with conflict on divergence; parent messages publish at most once per key; recovery fencing rejects post-fence child execution and cannot be set once a parent message is delivered.
   - Child snapshots and immutable callees are stored by reference (`roles: reservation | terminal | callee`) with digest verification on hydration.
6. **Definition Store, Startup Identities, and Web Summaries**:
   - Definition store manages versioned workflow bundles via `HistoryEngine`, session pins, and retention pruning.
   - Startup identity projections use SQLite triggers for O(1) cold-start reads; web summaries enforce bounded limits (`1..=200` summaries, `1..=500` messages).

### 5.3 Output Schema Validation, Publication, and Core Contracts

- **Output Schema Validator (`outputschema`)**:
  - Checks `completion_passed == true` first, validates schema definition (21 supported JSON Schema keywords; top-level schema must admit `object`), and validates payload values using grapheme-cluster `minLength`/`maxLength`, integer/float semantics, `anyOf`/`oneOf`/`allOf`, `uniqueItems`, and `pattern`.
  - **Bounded Pattern Evaluation**: Workflow-supplied `pattern` regular expressions evaluate under one **canonical `noko` pattern dialect** — Rust `regex-syntax` / `fancy-regex` Unicode semantics (default when no dialect is specified, governing deterministically whenever `riela` ICU `NSRegularExpression` and `vemna` `regexpx` both compile a pattern and disagree on `status: "differs"` entries in `vemna/internal/regexpx/testdata/dialect.json`, recorded as a D15 intentional divergence) augmented with bounded syntax-aware normalization of `riela`-accepted possessive quantifiers — while executing every match under a strict per-match resource budget (`pattern_match_timeout` / bounded backtrack-step limit configurable via `ValidatorOptions`, with a safe non-zero default):
    - **Canonical Conflict Resolution (`differs` Cases, D15)**: Without `(?s)`, `.` matches any Unicode scalar value except `\n` (U+000A), agreeing with `vemna` `regexpx` and Rust `regex`/`fancy-regex` rather than ICU's multi-character line-terminator exclusion. Pinned regression case (`dialect.json:2391-2409`): `a.b` without flags **matches** `"a\rb"` (containing a carriage return `\r`, U+000D) and yields an **ordinary non-match** on `"a\nb"`.
    - **Fast-Path Selection & Engine Agreement Invariant**: Both the linear-time Rust `regex` DFA fast path and the bounded `fancy-regex` engine share identical `regex-syntax` parsing and matching semantics (including `.` matching carriage return `\r`, anchors, flags, and Unicode properties `\p{...}`). The `regex` DFA fast path is selected **only** when the pattern contains no advanced constructs outside `regex`'s syntax (no atomic groups `(?>...)`, possessive quantifiers, lookaround, or backreferences); for every pattern eligible for fast-path evaluation, fast-path and fallback evaluation are guaranteed to produce the **exact same verdict** so engine choice can never change validation outcomes.
    - **Bounded Advanced Dialect Evaluation & Possessive Normalization**: Patterns using constructs accepted by `riela` (ICU) or `vemna` (`regexpx`) beyond `regex`'s DFA subset execute on step/time-bounded `fancy-regex` (explicit backtrack-step and timeout limits). Explicitly supports:
      - **Atomic groups** `(?>...)` (pinned regression cases: `(?>a+)b` matches `"aaab"`, `(?>a+)a` yields ordinary non-match on `"aaa"`, per `dialect.json:402-429`).
      - **Possessive quantifiers** (`X++`, `X*+`, `X?+`, `X{m,n}+`), preserved via bounded syntax-aware normalization to semantically identical atomic groups `(?>X+)`, `(?>X*)`, `(?>X?)`, `(?>X{m,n})` (respecting escapes, character classes `[...]`, and grouping boundaries) before bounded `fancy-regex` evaluation (pinned regression cases from `dialect.json:336-399`: `a{1,2}+a` matches `"aaa"` and yields ordinary non-match on `"aa"`; `a++b` matches `"aaab"`; `a*+a` yields ordinary non-match on `"aaa"`; `a?+a` matches `"aa"` and yields ordinary non-match on `"a"`).
      - **Lookaround**, **backreferences**, and **Unicode property escapes** (`\p{...}`).
    - **Three Distinct Outcomes**: The validator strictly distinguishes:
      1. *Invalid pattern syntax* (failing declared-dialect compilation after bounded possessive normalization): deterministic rejection (`output contract <path> pattern must be a valid regular expression`).
      2. *Ordinary non-match within budget*: deterministic `ValidationStatus::Rejected` (`output contract <path> must match the declared pattern`).
      3. *Match budget exhaustion*: returns a distinct `Err(OutputSchemaError::PatternMatchTimeout { path, .. })` with **no** validation verdict, failing closed so the candidate can **never** be published and is never misrouted as a normal schema mismatch.
- **JSON Extraction & Candidate Staging**: Extracts candidate JSON objects in order (complete trimmed JSON -> fenced code block preferring `json` -> balanced `{...}` string-aware scanner); stages candidate files through `PinnedRoot` (`O_NOFOLLOW`).
- **Staged Publication (`Publisher`)**: Runs `RoutingReconciler` -> branch predicate evaluation -> `RoutingDecider` -> `StagePublication` -> `PreCommitHook` -> `CommitPublication` or atomic `CommitNestedPublication`.
- **Core Runtime Contracts**: `NodeAdapter`, `StdioNodeExecutor`, `FollowUpSender`, `RunEndObserver`, `PluginResolver` (+ optional `FinalizationAcknowledger` / `TerminalRecorder`), `AttachmentProjector`, `PromptTemplate`, `NodePayload` + `ToolPolicy` presets, `HandoverContract`, and typed `RunEvent` enum (9 core events + 5 stall events).

---

## 6. Loop Engineering and Convergence (`noko-loop`)

All loop engineering logic is pure, deterministic, and side-effect-free:

- **Authored Loop Metadata (`loop_model`)**: `Metadata`, `EvidenceRequirement`, `Policies` (`Mutation`, `Process`, `Network`, `Redaction`), `Convergence` (`enabled`, `max_gate_visits`, `max_repeated_finding_rounds`, `on_stall: Fail | Warn`), `Budget` (`max_total_tokens`, `max_wall_clock_ms`, `max_session_attempts`, `on_exceeded: Fail | Warn`), `Concurrency` (`max_active`, `on_busy: Fail | Skip`), `Notifications`, `Gate` (`accept_when`), `SelfEvolution`, and `StepMetadata` (`role`, `gate_id`, `evidence_tags`).
- **Gate Parsing & Fingerprinting**:
  - Parses review-gate step outputs into `GateResult { decision: Accepted | Rejected | NeedsWork | Skipped, severity_counts, blocking_findings, residual_risks, diagnostics }`. Missing/unknown decision defaults to `NeedsWork`; advisory-failed/skipped steps yield `Skipped`.
  - `accept_when` violations synthesize blocking findings with IDs `gate-policy-decision`, `gate-policy-max-high-findings`, `gate-policy-max-medium-findings`.
  - Fingerprint: `id:<id>` unless `id` starts with `gate-policy-`, otherwise `message:<file_path>\0<whitespace_collapsed_message>`.
- **Convergence Tracker**:
  - `Accepted` visits do not increment `blocking_visit_count` and clear consecutive rejection streaks.
  - Compares rejected/needs-work finding fingerprint sets for set equality; increments `repeated_rounds` on repeated sets.
  - Emits `ConvergenceViolation { GateVisitsExceeded | RepeatedFindingsStall }` with at most 8 sorted diagnostic fingerprints.
- **Completion-Review Routing Reconciliation**: When `goalAchieved` is present or `decision` is `needs_work`/`needs_replan`/`accepted`, reconciles `when` flags so `always: true` cannot bypass `needs_work` or `needs_replan`, recording one diagnostic per correction.
- **Terminal Corridor Selector**: Identifies the unique linear chain of unconditional local steps (label absent, `always`, or `true`) ending at a transition-less sink; computes `acyclic_remaining_step_bound` and `has_reachable_dispatch_boundary`.
- **Loop Policy Evaluator**: Evaluates preflight and per-step policies, including boundary-aware nested-process detection (`(^|[\s;&|()])<name>($|[\s;&|()])`, case-insensitive) to prevent unauthorized nested runner/agent spawning, write-root allowlists, allowed backends, and redaction compliance.
- **Cost, Lineage, Evidence, and Regression**: Saturating `i64` token/cost accumulator, `RecoveryLineage`, `EvidenceManifest` projector, structural JSON diff, `RegressionVerdict`, outcome notification payload builder, session overview, and workflow statistics.

---

## 7. Workflow Runner Core (`noko-runner`, Plan 5 & Plan 6)

### 7.1 Execution Lifecycle and Concurrency

```mermaid
flowchart LR
    Entry["Preflight + Entry Mode"] --> Recover["Pre-Resume Nested Recovery"]
    Recover --> Loop["Step Loop (Budget Check)"]
    Loop --> Replay{"Staged Pending Route?"}
    Replay -->|Yes| PubReplay["Replay Publication Hooks"]
    Replay -->|No| Dispatch["Dispatch + Supervisor + Stall Watchdog"]
    Dispatch --> PubFresh["Validate + Publication Hooks"]
    PubReplay --> Next["Advance Cursor / Nested Dispatch"]
    PubFresh --> Next
    Next -->|More Steps| Loop
    Next -->|Terminal| End["RunEndObserver + RunResult"]
```

- **Preflight**: Runs `DefaultValidator`, `requirements::unsupported_features`, mutually exclusive entry-mode validation, resolved `stallRecovery` cross-field validation (including `req.stall_recovery`) before any store mutation, step budget resolution (`req.max_steps` -> `Cli`, else `max(1, steps.len() + effective_max_loop_iterations)` -> `ComputedDefault`), and optional admission hook **before** persisting a new `Created` session row (or atomically rolling back on rejection per D21 so rejected runs never leak orphaned `Created` rows).
- **Node Dispatch**:
  - `Agent`: resolves variants, output contract, tool policy, sandbox (applying `BotContext.force_read_only_sandbox` on the execution copy only), environment injection, and validation retries.
  - `Stdio` (`command`/`container`): executes via `StdioNodeExecutor` after loop process-policy evaluation.
  - `Projection`: controller-only projection step.
  - `Plugin`: derives deterministic operation ID, projects attachments, passes the preflight-bound `AuthorizedPluginTarget` (never re-resolving by bare unverified name) into `PluginResolver` (covering both built-in runtime workflow plugins and `herdr`-style subprocess manifest plugins per D20; rejecting missing, disabled, ambiguous, or version/integrity-mismatched actions before invocation), and runs best-effort finalization acknowledgement / terminal recording.
  - `Sleep`: wall-clock deadline wait driven by injected `Clock`.
  - **Placed Execution**: steps declaring `placement` route to `DistributedNodeExecutor` with execution key `<session_id>/<step_execution_id>`, with zero silent fallback to local execution.
- **Monitored Step Execution (Node Stall Watchdog, D18)**:
  - Every eligible `Agent` and `Stdio` (`command`/`container`) attempt executes through `execute_monitored_step_attempt`, which activates the Node Stall Watchdog whenever the resolved `StallRecoveryPolicy` has `enabled == true` — **independently of whether `deadline_ms` or `retry` is configured**.
  - When no `deadline_ms` or `retry` is set, the watchdog still monitors the attempt under the parent `CancellationToken` and executes bounded nudges, reruns, fresh-session handover restarts, or terminal `FailureKind::Stalled` exhaustion per [design-node-stall-recovery.md](design-node-stall-recovery.md).
- **Optional Step Supervisor & Structured Concurrency**:
  - Independently of watchdog enablement, steps declaring `deadline_ms` or `retry` wrap execution in `StepSupervisor`, racing each attempt against step and per-attempt deadlines via the injected `Clock` and coordinating bounded retries.
  - When both `StepSupervisor` and the Node Stall Watchdog are active, race precedence strictly preserves `parent_cancel > expired_supervisor_deadline > normal_completion > watchdog_claim`.
  - Every spawned task is joined/drained before step return. `is_run_cancellation` matches ONLY parent run-token cancellation, never step/attempt timeouts.
- **Cancellation Finalization**: Executes store persistence outside cancelled tokens (unmasked finalization), with reason precedence: `handover trigger (stalled | leaseLost | cancelled) > operator CancellationReason > mapped error`. If terminal persistence fails, logs `riela.workflow.finalize.failure` and emits `session_completed` from an in-memory snapshot copy.

### 7.2 Security-Sensitive Guards and Integrations

- **Prompt Size Guard**:
  - Budget: `node.prompt_max_bytes ?? defaults.agent_prompt_max_bytes ?? 400_000`, measured in UTF-8 bytes as `system.len() + fresh.len().max(resumed.len())`.
  - Spilling allowed ONLY for local, unsandboxed, unrestricted CLI agent steps. Spills smallest candidate (`>= 4096` bytes) covering excess (else largest) until within budget.
  - Validates `session_id` and `step_id` as single safe path components; creates `0600` files under `<workdir>/tmp/riela-prompt-spill/<sessionId>/<stepId>/<sha256>.json` through a `PinnedRoot` (`O_NOFOLLOW`); existing file with differing content fails with `FailureKind::PolicyBlocked`; stub preview caps at 256 extended grapheme clusters.
  - `append_bot_memory` re-applies `BotContext.memory_block` after every compaction pass.
- **Memory Integration**:
  - **Declaration Merging & Deduplication (`effective_node_memories`)**: Collects declarations in precedence order (`workflow.node_registry` matching `step.node_id` -> `workflow.nodes` matching `step.id` or `step.node_id` -> `node_payload.memories` -> `workflow.memories`), deduplicating by `memory.id` in first-seen order and filling only unset (`None`) optional fields (`description`, `purpose`, `data_schema`, `scope`, `default_limit`, `history_retention`) from lower-precedence declarations.
  - **Root Precedence & Confinement**: `req.memory_root` > `variables.workflowInput.memoryRoot` > `variables.memoryRoot` > `NOKO_MEMORY_ROOT` > `VEMNA_MEMORY_ROOT` > `RIELA_MEMORY_ROOT` > store default (`<workspace>/.noko/memory`, falling back to `.vemna`/`.riela`). Relative request roots are anchored to `workspace_root` and rejected with `FailureKind::PolicyBlocked` on symlink or `..` traversal escape.
  - **Inbox & Outbox Write Flow** (via injected `MemoryStore` trait; no concrete SQLite dependency in `noko-runner`):
    - *Exclusion*: Skipped when `effective_node_memories` is empty OR when the step executes any of the 6 built-in memory plugins (`chat-persona-memory-read`, `chat-persona-memory-write`, `memory-save`, `memory-update`, `memory-load`, `memory-search`) under `noko/`, `vemna/`, or `riela/`.
    - *Pre-dispatch Inbox (`record_memory_inbox`)*: Immediately before node dispatch (projection, plugin, agent, or stdio), registers metadata (`register_metadata`) and saves (`save`) one `"inbox"` record per effective memory ID carrying `source: "riela-node-manager"`, `direction: "inbox"`, `workflowId`, `sessionId`, `stepId`, `nodeId`, `executionIndex`, and sanitized `input` (resolved step input payload).
    - *Post-outcome Outbox (`record_memory_outbox`)*: Immediately after the node outcome — for **both** successful completion and terminal node error — registers metadata and saves one `"outbox"` record per effective memory ID carrying the same workflow/session/step/node/executionIndex linkage plus: on success, sanitized accepted output payload under `output`, `executionId`, `status`, `publishedMessages`, `when`, and `isRootOutput`; on failure, `output: null`, `status: "failed"`, and `failureReason`.
  - **Sanitization & Help**: Value sanitization caps nesting depth at `6`, array items at `20`, and strings at `2,000` characters; prompt guidance names `noko memory ...`.
- **Activity Threading**: Strict ordering: `record_step_execution` -> `recorder.step_started` -> `RunEvent::StepStarted` -> receipted `BackendEvent` (forward activity only after store receipt succeeds) -> `recorder.settle` exactly once.
- **Mock Scenario Adapter & E1 Library Harness**:
  - `ScenarioAdapter` (`noko-runner::scenario`) supports per-node response arrays/objects, strict vs. fallback mode, sequence consumption index `max(consumed + 1, max(1, execution_index + attempt - 1))`, forced provider errors, and usage event emission.
  - E1 integration harness (`noko-runner/tests/`) executes real `WorkflowRunner` + real `noko-store-sqlite::RuntimeStore` + `noko-memory` + injected `FakeClock` across scripted runs, 4 reopened-SQLite resume boundaries (suspension, staged-publication replay, unaccepted running orphan, retryable failed step), full Node Stall Watchdog escalation/no-deadline/reopen cases, and child-process/lock leak checks.

---

## 8. Nested Runner, Fanout, Loop Guard, Rerun, and Git Finalization (`noko-runner`, Plan 7)

### 8.1 Nested Invocations, Pre-Commit Hook, and Recovery Fencing

- **Deterministic Child Session ID**: `nested-v1-<sha256>` over big-endian `u64` length-prefixed UTF-8 strings: `"riela.nested-session.v1"`, `"3"`, `parent_session_id`, `source_execution_id`, `branch_id` (`cross-workflow`, `dynamic-workflow`, `fanout-<branch_id>`).
- **Universal Publication Hooks**: One shared attachment helper wires `RoutingReconciler`, `RoutingDecider`, `CarriedPayloadFields` (`loopGuardOutcome`), and `PreCommitHook` across all 6 publication sites (agent, stdio, plugin, projection, input-filter skip, and staged-route replay).
- **8 Ordered Recovery Checkpoints**: `Prepared` -> `BeforeChildNodeEffect` -> `AfterChildEffect` -> `AfterChildNodeResult` -> `ChildTerminalPersisted` -> `ParentIntentPersisted` -> `BeforeParentPublication` -> `ParentPublicationPersisted`. `Prepared` fires strictly AFTER canonical parent+reservation commit (never inside `AfterCanonicalCommit`, avoiding spurious parent abort).
- **Runnable-Parent Preservation**: On `NestedRecoveryInterruption`, `FanoutDispatchPending`, or a fanout-branch resumable `MaxStepsExceeded`, the runner skips `mark_session_failed` so the parent stays `Running` with its committed cursor and journal intact.
- **Pure Recovery Decision (`decide_nested_recovery`)**: Total function over `(kind, child_status, terminal_receipt, parent_message, recovery_reason)`:
  - Recorded `recovery_reason` -> fence failure.
  - Delivered `parent_message` -> no-op (sync receipt).
  - Terminal receipt present -> replay parent delivery (respecting failure-return semantics).
  - Fanout branch `Suspended` or `Failed(MaxStepsExceeded)` -> resumable non-final (never record terminal receipt; resume exact same `child_session_id`).
  - Child `Running` without terminal receipt -> settle ONLY if local fanout branch satisfies full join-boundary + inner-nested-handoff completion checks; otherwise call `require_nested_invocation_recovery` and fence.
  - Child `Created` -> launch from immutable callee snapshot stored in reservation.

### 8.2 Cross-Workflow and Dynamic Workflow Dispatch

- **Cross-Workflow Dispatch**: Max depth `8`. Callee target validation (`validate_cross_workflow_targets`: missing resume/join step, unresolvable callee, mismatched `workflow_id`, missing callee entry step) runs ONLY on fresh and rerun entry, **never** on resume so pinned journal reservations remain runnable even if live resolution changes. Result messages attach `_rielaCrossWorkflow: { workflowId, sessionId, status }`.
- **Dynamic Workflow Dispatch**:
  - On staged replay, checks for an existing `dynamicWorkflowResult { outcome: "invalid" }` receipt for `current_execution_id` BEFORE counting iterations.
  - Counts `prior_deliveries` strictly from earlier `ExecutionCompleted` source executions; `iteration = prior_deliveries + 1 > max_iterations` fails with `FailureKind::BudgetExceeded`.
  - Validates via `dynamic::check`, materializes temporary payload, stamps emitting node's `agent_sandbox` and `agent_tool_policy` onto every generated agent node (preventing privilege escalation), clamps `node_timeout_ms` and `max_loop_iterations` to parent bounds, validates resulting `WorkflowDefinition`, and computes canonical `definition_digest`.
  - Invalid under `OnFailureReturn`: delivers single idempotent `dynamicWorkflowResult { outcome: "invalid", childSessionId: null, diagnostics }` with zero child sessions and zero journal rows; under `OnFailureFail`: fails parent immediately.

### 8.3 Fanout, Join, and Local Boundary Settlement

- **Wave Selection & Metadata Persistence**: Validates `items_from` (JSON array) and `context_from` (pointer `<= 1,024B`, value `<= 8 MiB`).
  - *Empty wave*: flushes durable staged parent checkpoint, publishes single idempotent empty `fanoutJoin` receipt (`branches: []`, `allBranchesCompleted`), then commits cursor advance.
  - *Non-empty wave (`k >= 1`)*: reserves branches `0..k-2` idempotently while parent is staged and commits branch `k-1` atomically with parent cursor advance via `CommitNestedPublication`, storing the full wave descriptor in `DispatchMetadata`. Recovery reads `DispatchMetadata` directly and never re-evaluates branch expressions.
- **Write Ownership & Change Tracking**: `ReadOnly` and `SharedWorkspace` allowed; `IsolatedWorkspace` rejected; `DisjointPaths` rejects unsafe/absolute/`..` paths and symmetric prefix overlaps. When `change_tracking` is enabled, captures snapshots at dispatch and per-branch step boundaries and reduces into `fanoutJoin.changeEvidence`.
- **Bounded Concurrency & Failure Policies**: Uses `tokio::sync::Semaphore`, `JoinSet`, and `CancellationToken` with concurrency `max(1, min(selected.len(), directive.concurrency, req.max_concurrency))`. Supports `FailFast` (cancels and drains siblings), `CollectAll`, and `CollectPartial`.
- **Unified Branch State Classifier (`classify_fanout_branch_state`)**: Used identically across fresh dispatch and recovery. Checks resumable states (`Suspended`, `Failed(MaxStepsExceeded)`) BEFORE generic terminal checks so those branches never receive terminal receipts and always resume on the same `child_session_id`.
- **Local Join-Boundary Settlement**: Same-workflow branches run with `stop_before_step_id = join_step_id` and `complete_at_stop_before_step = true`. Before terminalizing at `join_step_id`, settles all inner nested invocations first; persists completion with `completes_root_without_output = true` while preserving `last_exec.accepted_output`; constructs `RootOutput` deterministically via `build_nested_child_terminal_snapshot` from the latest delivered message addressed to `join_step_id` (falling back to `last_exec.accepted_output.payload`).

### 8.4 Loop Guard, Rerun, Git Finalization, and Operator Cancellation

- **Loop Guard & Terminal-Step Reserve**: Pure `effective_convergence_policy` returns `Authored | Default(4, 2) | Disabled | Inactive`. Under `Default`, convergence violation reroutes to `corridor.entry_step_id` (`loop_guard_terminal`) with `loopGuardOutcome` (`accept-with-residual-risks`), or emits `loop_stall` when no corridor exists. Terminal-step reserve holds `max(3, corridor.steps.len())` steps and redirects via `terminal-step-reserve` when remaining budget reaches the reserve. Loop budgets check `max_session_attempts` at entry and token/wall-clock limits after step boundaries (emitting `budget_exceeded` at most once).
- **Rerun, Carried Inbox, and Preserved History**: Validates target step via `validate::rerun_target`, computes forward reachability graph (`to_step_id`, `resume_step_id`, `fanout.join_step_id`), validates recorded `_rielaInput.communicationIds`, builds time-cut carried inbox, rejects `Created`/`Running` source ONLY when evidence/history would be imported, applies `review_finding::replay_variables`, and when `preserve_history == true` verifies `_rielaHistoryContract` 4-tuple SHA-256 digests (`Workflow`, `Payload`, `Input`, `Variables`) before atomic `import_accepted_history`.
- **Git Finalization Evidence Policy**: Scoped to `codex-design-and-implement-review-loop` / `workflow-output`. Appends compact JSON predecessor evidence to prompts and validates exact `{ "git": {...} }` terminal output against accepted `noko/git-commit` and `noko/git-push` (`vemna/` and `riela/` accepted) evidence (`commitHash` 40/64 lowercase hex matching across commit and push, `workflowMode`, optional `base-branch-integrate` fields), failing mismatches with `InvalidOutput` prefixed `git_finalization_evidence_invalid:`.
- **Operator Cancellation**: Thread-safe first-writer-wins latch formatting `"operator_cancelled by <actor>: <reason>"` and cancelling the parent `CancellationToken`.

---

## 9. Distributed Controller, Queued Dispatcher, and Confined Worker (`noko-distributed`)

### 9.1 Architecture and File Layout

Placed steps execute remotely via a file-backed `JobController` synchronized by a cross-process advisory `StoreLock` (`flock`, re-entrant via token/guard):

- `<file>`: canonical sorted-key JSON snapshot (`version = 1`, workers, jobs, last-seen, attachments, archive refs), atomically written (`0600` temp file -> `fsync` -> rename).
- `<file>.lock`: cross-process lock file.
- `<file>.history/<digest>`: digest-addressed terminal job archives (retaining newest 16 eligible terminal jobs inline in snapshot; unacknowledged cancelled claimed jobs are excluded from archiving until `stopped_at` is recorded).
- `<file>.artifacts/<sha256>`: `0700` no-follow directory; controller authorizes all returned artifacts against the job's stored export contract and validates count (`<= 16`), total size (`<= 512 KiB`), path safety, and SHA-256 **before** materializing any file, naming every stored artifact strictly by its own computed SHA-256 over received bytes (never trusting worker-supplied strings).

### 9.2 Fenced Exactly-Once Worker Delivery Invariants (Proved in `DistributedLeaseFence.lean`)

1. **Job Lifecycle & Absorbing Terminal States**:
   - Transitions: `Queued -> Leased | Cancelled` (`Cancel` transitions an unclaimed `Queued` job directly to `Cancelled` with `lease == None`, establishing stop-proof immediately with no worker acknowledgement); `Leased -> Succeeded | Failed | Cancelled | Lost`.
   - All terminal statuses (`Succeeded | Failed | Cancelled | Lost`) are absorbing: no operation transitions out of a terminal status (`AcknowledgeStopped` only stamps `stopped_at` on an already-`Cancelled` claimed job).
2. **Separated Authority Gates (Live Lease vs. Persisted Completion Replay vs. Stop Acknowledgement)**:
   - Each job holds at most one active `Lease { worker_id, incarnation, token, expires_at }`. `Register` mints a fresh `IncarnationId` and marks all prior leased jobs of that worker `Lost`.
   - **Live-lease operations (`Renew`, `AppendEvents`, first-time `Complete`)**: Require valid current worker incarnation (`StaleWorker` otherwise), non-expired `JobStatus::Leased` (after `expire(now)`), and matching `(worker_id, incarnation, token)` (`StaleLease` otherwise).
   - **Persisted completion verification (`Complete`)**: Validates worker incarnation (`StaleWorker`), expires overdue leases, and verifies matching lease credentials `(worker_id, incarnation, token)` on the job (`StaleLease` on mismatch). If `job.result` is already persisted (including after lease expiry or archival lookup): an identical `JobResult` returns idempotently without mutation, and a differing `JobResult` fails with `ConflictingResult`. Only when `job.result` is absent does `Complete` require an active non-expired `JobStatus::Leased`.
   - **Cancelled-assignment stop acknowledgement (`AcknowledgeStopped`)**: Validates current worker incarnation (`StaleWorker`), rejects archived jobs (`StaleLease`), and requires `job.status == Cancelled` with matching original lease `(worker_id, incarnation, token)` (`StaleLease` on mismatch) **without** rejecting an expired lease timestamp, so a legitimately stopped worker can still establish stop-proof after expiry while stale incarnations and mismatched tokens remain fenced. Idempotent when `stopped_at` is already set.
3. **Export-Contract Artifact Authorization (Pre-Materialization)**:
   - Before writing any artifact file or mutating the job snapshot, `decide_complete(job, result)` validates `result.outcome` in `{"succeeded", "failed"}`, encoded result size within `MaxResultEncodedBytes`, and returned `result.artifacts` against the job's stored request payload:
     - *Successful typed `NodeRequest` job*: returned artifact paths MUST match the exact set of unique, safe requested `exports` (no missing required export, no undeclared/extra path, no duplicates).
     - *Failed job (typed or untyped)* or *untyped raw job*: MUST return **zero** artifacts (`artifacts.is_empty()`).
   - Any export-contract, count, size, path, or digest violation returns `InvalidJob` leaving both the job snapshot and `<file>.artifacts/` untouched.
4. **Capacity, Limits, and Contiguous Events**: Active leased jobs per worker never exceed `registration.capacity` (`1..=1024`). Store limits (`10,000` jobs, `32` active, `16` retained terminal, `512 MiB` snapshot, `1 GiB` archive, `5 MiB` job, `1 MiB` payload, `1,024` workers) fail closed with `StoreCapacityExceeded`. `AppendEvents` accepts `<= 16` events (`<= 16 KiB` each), enforces contiguous sequence numbers (idempotent on identical replays, `ConflictingJob` on divergent sequence replays), retains the trailing `128` events, and preserves exact total `event_count`.
5. **Archive Exclusion Fence & Cancellation Stop-Proof**: `select_for_archive` retains all unacknowledged cancelled claimed jobs (`status == Cancelled && lease.is_some() && stopped_at.is_none()`) inline in the snapshot until acknowledged. `proves_cancellation_stopped(session_id, now, remote_steps, tree)` performs a cycle-safe traversal over `session_id` and all durable nested child reservations via `SessionTreeReader` (`nested_child_session_ids`, `load_strict_read_only`), recording `visited` session IDs. When `remote_steps` (mapping `workflow_id -> Set<step_id>` of placed steps) is non-empty, it inspects each visited session's executions and derives `expected_jobs` as all `<visited_session_id>/<execution_id>` where `imported_from.is_none() && status != ExecutionStatus::Skipped && remote_steps[workflow_id].contains(step_id)` (imported and skipped executions create **no** expected jobs). Any unreadable session tree, snapshot, or controller store error fails closed (`Err` / `false`). After expiring overdue leases at `now`, let `owned_jobs` be all controller jobs whose `<session_id>/` prefix is in `visited`. `proves_cancellation_stopped` returns `true` **if and only if**:
   - **Expected-job completeness**: every job ID in `expected_jobs` is present in `owned_jobs` (a missing expected job in the parent or any nested child yields `false`), AND
   - **Owned-job stop predicate**: every job in `owned_jobs` is `Succeeded`, `Failed`, or `Cancelled` with `(lease.is_none() || stopped_at.is_some())` (`Queued`, `Leased`, `Lost`, and unacknowledged claimed `Cancelled` jobs all yield `false`).

### 9.3 Queued Dispatcher and Confined Worker

- **`QueuedNodeExecutor`**: Enforces future deadline (default `300s`), validates export paths pre-attach, polls every `100ms`, emits `riela-worker` events (`remote.assignment`, `remote.event_gap`, relayed events, `remote.artifact`), cancels with attachment token on any error, and on caller cancellation waits up to `20s` outside the cancelled token for a proven worker stop (failing with `"remote cancellation has no proven worker stop"` if unproven).
- **`WorkerExecutor` & `WorkerLoop`**:
  - Maps controller paths into a `PinnedRoot` worker workspace using `O_NOFOLLOW` traversal (any symlink or lexical escape fails with `PolicyBlocked`).
  - **Worker-Controlled Default-Deny Plugin Authorization**: `WorkerExecutor` holds an operator-configured `allowed_plugins: BTreeSet<PluginId>` allowlist that defaults to **empty** (default-deny). Incoming plugin identifiers (both built-in and manifest-backed) are normalized from legacy wire aliases (`vemna/<name>`, `riela/<name>` -> canonical `noko/<name>`) before authorization. The remote job request **cannot** grant, override, or expand worker plugin permissions. Before invoking `PluginResolver`, the worker requires all three conditions: (1) a `PluginResolver` is configured, (2) the normalized canonical plugin identity is explicitly present in `allowed_plugins`, and (3) the canonical identity is **not** in the privileged denylist (`noko/git-commit`, `noko/git-push`, `noko/workflow-create-register-run`, blocking legacy `vemna/`/`riela/` aliases equally). Any failure (absent permission, absent resolver, or privileged identity) returns `FailureKind::PolicyBlocked` with **zero** calls to `PluginResolver`. Any plugin output carrying a `runtime_finalization_token` is also rejected with `PolicyBlocked`.
  - Worker loop registers, claims, renews lease at `lease / 3`, relays events in batches of `<= 16`, cancels execution immediately on stale lease, completes, and acknowledges stop at most once on cancellation. Verified by a two-process integration test.

---

## 10. Specialist Supervisor, Observability, and Control-Surface Parity (`noko-specialist`, `noko-observe`, `noko-surface`)

### 10.1 Specialist Supervisor Store and Pure Router (`noko-specialist`)

Shares `<root>/runtime-message-log.sqlite` and `RuntimeTx` with `noko-store-sqlite`. Every persisted timestamp is whole-second UTC ISO 8601 (`YYYY-MM-DDTHH:MM:SSZ`) for exact lexicographic SQL comparison.

- **Pure Request Router (`settle`)**: Total, deterministic, order-independent settlement over `(route, decisions, eligible_ids, priority)`:
  - `Status`/`Cancel` routes always settle as `RoutingOutcome::Status`.
  - Ineligible specialist decisions are ignored; claimants are deduplicated and sorted.
  - Both `Status` and `Claim` decisions -> `RoutingClarification`.
  - One or more claimants -> selects highest-priority claimant (earliest in `priority`, unlisted last, ties broken lexicographically by `specialist_id`) -> `NewWork(owner)`.
  - Otherwise `NeedsClarification` if any clarification decision exists, else `Unclaimed`.
- **Relational Store Invariants (Proved in `SpecialistStore.lean`)**:
  1. **Optimistic Concurrency**: Every task mutation increments `version` by `1`; stale `expected_version` fails with `TaskVersionConflict` and zero state change.
  2. **Capacity Cap**: An owner holds at most `capacity` tasks across `{Queued, Running, NeedsClarification, CancelRequested}`.
  3. **Dispatch & Launch Fencing**: Launch phases advance strictly in order (`Preflighted -> LaunchAuthorized -> MonitorBound -> NodeStarted`). A dispatch not in `Prepared` is never relaunched; `reopen_unstarted` succeeds only when the child session is `Created` with zero executions; `ReserveDispatch` saves the child `Created` snapshot atomically via `save_snapshot_tx`.
  4. **Outbox Head-of-Line & Fenced Delivery**: Pending selection enforces head-of-line ordering per `(task_id, destination)` (no later event dispatched while an earlier one is undelivered). `complete_delivery` requires matching generation; a receipt transitions to `Delivered` at most once per `(event_id, destination)`; stale `Delivering` receipts are fenced to `Uncertain`; `Uncertain` deliveries are **never** auto-retried; backoff is bounded to `[1, 60]` seconds.
  5. **Service Lease & Monitor Control**: Single lease holder per generation; takeover allowed only after `stale_after` with strictly higher generation; stale renew/release is a no-op. `decide_monitor_poll` returns `Cancel` iff task is `CancelRequested` and rejects mismatched control-token hashes without mutating state.
  6. **Status Replies & Continuations**: Status observation classifies `Fresh | Stale | Unavailable` at `300s`, derives deterministic event/continuation IDs, and supports clarification continuations and capacity-wait reopening.

### 10.2 Session Observability (`noko-observe`)

- **`ProgressDigest`**: Summarizes status, failure kind, current step/stage, new execution count, effective step budget, gate visit counts, latest backend event age, and active backend.
- **Cycle-Safe Session Rollup (`rollup`)**: Groups children by `parent_session_id` (ordered by `created_at`, then `session_id`), cuts cyclic parent references via a visited set so every session is visited at most once, emits truncation metadata only when `include_children == true`, and enforces `is_terminal_node` iff the session and all descendants are terminal.
- **Backend Activity Classifier & Probes**: Total classifier over `(active_threshold_ms = 30_000, stalled_threshold_ms = 180_000)` producing `Active | Quiet | StalledSuspect | Unknown` with correlated-artifact double-condition gating for `StalledSuspect` and a pluggable `ProbeRegistry`.

### 10.3 Control-Surface Parity Catalog (`noko-surface`)

Zero-dependency static data table enumerating every supported CLI, GraphQL, Web API, and library capability row (including `noko plugin {install,uninstall,update,link,unlink,enable,disable,list,config-dir,action,log}` per D20, and excluding `kaiba`, `monja`, Swift-migration entries, `"gateway"` family names per D12, and Apple commands as built-in workflow plugins per D16), paired with:
- `invariant_violations(&catalog)` verifying ID uniqueness, required surface mappings, exclusion rules, and **zero `"gateway"` or `"addon"` user-facing surface leakage** (D12/D20).
- `check_surface(surface_kind, enumerated_ids)` bijection validator consumed by Phase 6–8 CLI/GraphQL/Web test suites.

---

## 11. Formal Verification Architecture (`formal/NokoSpec/Core/`, D17 & D21)

All 10 core Lean 4 specification and proof modules live under `formal/NokoSpec/Core/`, reuse `NokoSpec.Common.{AssocMap, ListLemmas, Rel}`, are aggregated via `formal/NokoSpec/Core.lean` (importing all 10 `NokoSpec.Core.*` modules) and imported at the root via `formal/NokoSpec.lean` (retaining all 6 existing `NokoSpec.Common.*` imports and adding `import NokoSpec.Core`), and MUST compile cleanly under Lean 4.36.0 with `-DwarningAsError=true` and zero `sorry` or `admit`. In Wave 5, both `formal/NokoSpec/Core.lean` and `formal/NokoSpec.lean` are explicitly within the authorized writable scope and owned by a dedicated wiring child task once all 10 Core modules are authored.

| Lean 4 Module (`formal/NokoSpec/Core/`) | Modeled Domain & Owning Plan | Mandatory Proved Theorems |
|---|---|---|
| `WorkflowGraph.lean` | Graph reachability, acyclic `extends`, terminal corridor (`p4-workflow-model-validate.md`) | Reachability reflexivity/transitivity, corridor step uniqueness and sink termination, acyclic step bound soundness. |
| `WorkflowValidate.lean` | Raw/typed/semantic validation rules & resolved stall policy (`p4-workflow-model-validate.md`) | Admitted workflow has unique step IDs, valid entry/transition/join targets, no sandbox+container conflict, and `stallThresholdSeconds >= checkIntervalSeconds` on every materialized step. |
| `SessionStore.lean` | Relational store on `Common.Rel` (`p4-session-store.md`) | Full-chain `hasCompletePath` & verified-authority migrate-or-discard safety (`DiscardAuthority` explicitly separates required `exclusiveDirectoryControl` — no independent writer retains write access to DB/sidecar directory entries — from supporting checks `holdsSchemaLock`, `privateOwnerRoot`, approved-database `dbEntryVerified`, and independent `sidecarsVerified`; models ordered multi-step **main-DB-then-sidecars** removal with `DiscardOutcome := noOp \| discarded \| failed(partial)` and `canCreateFreshStore` requiring `mainDbAbsent ∧ walAbsent ∧ shmAbsent`; proves unestablished exclusive control or any precheck/sidecar failure yields `noOp` with zero removals, main-DB removal failure yields `failed(partial := false)` preserving both main DB and committed WAL intact together, post-main-DB sidecar removal failure yields `failed(partial := true)` leaving no reopenable main DB and blocking `canCreateFreshStore`, `discarded` implies clean zero-entry state permitting `GenerationFresh`, and orphan sidecars with missing main DB block `GenerationFresh` until cleanly removed under `exclusiveDirectoryControl`; stamps `2`/`3` in no-path; read-only, non-empty `definition_heads`, and newer-gen never discard), work-attempt-scoped terminal-write guard (rejecting non-terminal-over-terminal and stale rewrites; incoming-terminal-only pending-cancellation gate with cancellation-settlement and pending-handover-stalled exceptions), reference-counted payload release soundness (never frees referenced payload) & termination, family-deletion guard (never deletes running/pinned/externally-referenced session). |
| `LoopPolicy.lean` | Effective convergence policy, boundary process matcher, budgets (`p4-loop-convergence.md`) | Policy classification totality, boundary matcher soundness, budget violation totality & single-trigger monotonicity. |
| `LoopConvergence.lean` | Convergence tracker, review routing reconciliation, terminal reserve (`p4-loop-convergence.md`) | Accepted gate visits never consume blocking visit cap, repeated rejected fingerprint stall detection, `always` override suppression on `needs_work`/`needs_replan`, terminal reserve preservation. |
| `RunnerCore.lean` | Step budget, outcome race precedence, staged replay, prompt guard (`p4-runner-core.md`) | Step execution count bounded by effective budget, race precedence (`parentCancel > supervisorDeadline > normalComplete > watchdogRecovery`), staged replay idempotency, prompt-size spill loop termination & post-compaction bound. |
| `NodeStallWatchdog.lean` | Watchdog decision function & recovery trace (`p4-node-stall-recovery.md`, D18) | Disabled no-op, bounded nudges (`<= maxNudges`, default `2`), progress-reset (both on delivery success and on delivery error/timeout when genuine progress occurred during send, preserving `handoverRestarts` with zero restart charge even at cap), deterministic escalation to fresh-session handover restart selecting both `SessionMode.fresh` and `RestartPrompt.handoverSynthesized` (distinguished from rerun `.original`), recovery-ready exhaustion to `FailStalled` (preserving pre-threshold `.none`), shared restart cap invariant, resume charge conservation. |
| `NestedFanout.lean` | Nested journal, recovery fencing, fanout branch classifier (`p4-runner-nested-fanout.md`) | Journal phase monotonicity, idempotent reservation / conflict on divergence, at-most-once parent delivery, post-fence child-effect exclusion, resumable fanout branch (`Suspended`/`MaxStepsExceeded`) never terminalized, local boundary settlement requires all inner handoffs delivered. |
| `DistributedLeaseFence.lean` | Controller state machine, leases, fencing, export authorization, stop-proof (`p4-distributed-controller-worker.md`) | `Queued -> Cancelled` without lease and absorbing terminal statuses, at most one active lease per job, separated live-lease vs. post-expiry `AcknowledgeStopped` vs. persisted `Complete` replay/conflict rules, stale incarnation/token no-op, export-contract artifact validation before materialization, worker active leases `<= capacity`, archive exclusion of unacknowledged cancelled claims, `ProvesCancellationStopped` soundness and expected-job completeness (missing expected job or `Lost` job yields `false`; imported/skipped executions create no expected jobs; complete stopped tree yields `true`). |
| `SpecialistStore.lean` | Pure request router & relational specialist store (`p4-specialist-surface-observe.md`) | `settle` totality, determinism, and order-independence; optimistic `version` increment & stale-version no-op; owner capacity bound; launch phase order; head-of-line outbox selection; fenced at-most-once delivery & no auto-retry of `Uncertain`; single service lease holder & strictly increasing takeover generation. |

### Verification Gate

```bash
rg -qx 'import NokoSpec\.Core' formal/NokoSpec.lean \
  && (for module in WorkflowGraph WorkflowValidate SessionStore LoopPolicy LoopConvergence RunnerCore NodeStallWatchdog NestedFanout DistributedLeaseFence SpecialistStore; do \
        rg -qx "import NokoSpec\.Core\.${module}" formal/NokoSpec/Core.lean || exit 1; \
      done) \
  && (cd formal && lake build && ! grep -rnE '\b(sorry|admit)\b' NokoSpec NokoSpec.lean)
```

---

## 12. Upstream Defect Remediation Ledger (D21)

Per binding decision D21, `noko` does **not** port buggy, fragile, insecure, or poorly designed upstream behavior from `riela` or `vemna`. Each Phase 4 defect below is remediated directly in this design (and mirrored into `design-docs/specs/design-verification-cutover.md` during traceability closure):

| ID | Upstream Source (`riela` / `vemna`) | Upstream Defect / Weakness | `noko` Remediation | Owning Plan / Lean Spec |
|---|---|---|---|---|
| `U-P4-01` | `vemna/internal/runner/stall_watchdog.go:60` | Crash-resume `HandoverRestart` passes an empty `ComposedPrompts{}` to `stallHandover`, dropping the original node objective and output contract after a crash. | Recompose the step's `ComposedPrompts` from the step definition, variables, and resolved input snapshot before calling `build_stall_handover_prompt` on crash-resume handover. | `p4-node-stall-recovery.md` / `NodeStallWatchdog.lean` |
| `U-P4-02` | `vemna/internal/runner/stall_watchdog.go:72-128` | `ProgressTracker` defines `UpdateWorkspaceFingerprint`, yet the watchdog tick loop never polls workspace changes, causing false stalls on silent file-writing builds. | Wire an optional, non-blocking, timeout-bounded `WorkspaceFingerprintProbe` trait into the watchdog tick loop for workspace-writing nodes. | `p4-node-stall-recovery.md` |
| `U-P4-03` | `vemna/internal/runner/stall_handover.go:49-51,85-104` | Raw byte slicing `text[len(text)-8192:]` splits multi-byte UTF-8 codepoints; `stallGitSummary` uses uncancelled `context.Background()`, real wall-clock `2s` timeout, and hardcoded `PATH=/usr/bin:/bin` (failing when `git` is in `/opt/homebrew/bin` or mise/Nix). | Truncate strictly on UTF-8 char boundaries (`<= 8192` bytes) and route git summary collection through an injected `WorkspaceSummaryProvider` honoring `Clock`, `CancellationToken`, and configured `RuntimeEnv` paths. | `p4-node-stall-recovery.md` |
| `U-P4-04` | `vemna/internal/runner/stall_watchdog.go:89-106,149-179` | Ad-hoc goroutines per timer tick and follow-up send with manual `timerConsumed` channel drains risk leaks on complex cancel paths. | Use Tokio structured concurrency (`tokio::select!`, `CancellationToken`, `JoinSet`) so dropped timers and follow-up futures terminate deterministically with zero orphan tasks. | `p4-node-stall-recovery.md`, `p4-runner-core.md` |
| `U-P4-05` | `vemna/internal/runner/run.go:82-86` | `SessionExecutionAdmission` executes after `CreateSession` persists a `Created` session row in SQLite, leaking orphaned `Created` rows whenever admission rejects. | Evaluate admission before persisting `Created` (or atomically roll back on rejection) so admission-rejected runs leave zero orphaned session rows. | `p4-runner-core.md` |
| `U-P4-06` | `riela/Sources/RielaCore/RuntimeOutputValidation.swift:414-420`, `vemna/internal/outputschema/validator_test.go:54-67`, `vemna/internal/regexpx/testdata/dialect.json:2,336-429,2391-2409` | Swift `riela` used unbounded `NSRegularExpression` (no match timeout, ReDoS risk) with ICU line-terminator rules (`a.b` does not match carriage return `"a\rb"`) and possessive quantifiers (`a{1,2}+a`); Go `vemna` already returned a public `ErrMatchTimeout` error without a verdict and matched `a.b` against `"a\rb"`, but rejected ICU-valid possessive patterns (`status: "rejected"`) and routed all patterns through backtracking. | Establish one canonical `noko` dialect (Rust `regex-syntax`/`fancy-regex` Unicode semantics per D15, where `a.b` without flags deterministically matches carriage return `"a\rb"` and rejects `"a\nb"` identically across fast-path and fallback); select linear-time Rust `regex` DFA only when no advanced constructs are present (guaranteeing identical verdicts to fallback); evaluate atomic groups `(?>...)`, possessive quantifiers (`X++`/`X*+`/`X?+`/`X{m,n}+` via bounded syntax-aware normalization to `(?>...)`, preserving `a{1,2}+a` matching `"aaa"` and ordinarily rejecting `"aa"`), lookaround, backreferences, and Unicode properties under step/time-bounded `fancy-regex` returning distinct fail-closed `Err(OutputSchemaError::PatternMatchTimeout { path, .. })` with no verdict on exhaustion. | `p4-session-store.md` |
| `U-P4-07` | `vemna/internal/surface/rows_registry.go` (`gatewayRows()`), `rows_registry_first.go` | Exposes `"gateway"` family, `"node add-on management"`, and Apple commands under the workflow registry, violating D12, D16, and D20. | Replace with `herdr`-style `plugin` rows (`noko plugin ...`), exclude Apple tools from workflow plugins (D16), and enforce D12/D20 exclusions in `noko-surface::invariant_violations`. | `p4-specialist-surface-observe.md` |
| `U-P4-08` | `vemna/internal/runner/arch_test.go`, `internal/swiftjson`, `internal/swiftstring` | Storage/bot isolation relied on Go test-time AST checks; error formatting and JSON codecs carried Swift Foundation quirks (`swiftjson`, `swiftstring.DebugQuote`). | Enforce feature-unification-proof storage/bot isolation at compile time via Cargo crate boundaries (`noko-session` vs. `noko-store-sqlite`); use idiomatic `serde_json`, RFC 3339 UTC, and `thiserror` typed errors (D15/D19). | All `p4-*.md` plans |
| `U-P4-09` | `vemna/internal/store/session/discard.go:66-85,108-120` | Discard relied on advisory `schemalock` and `os.SameFile(before, after)` on the main DB followed by name-based `unlinkat` of the DB and unverified `-wal`/`-shm` sidecars (even symlinks), silently ignored `unlinkat` errors, and permitted fresh open over partial/leftover sidecars. | Require established `ExclusiveRootAuthority` (fail closed with zero removals and `IncompatibleSchemaRequiresManualDiscard` when unestablished), treat `schemalock`/mode/`flock`/`same_file` as supporting checks, verify present `-wal`/`-shm` sidecars independently, unlink the approved main DB **before** its verified `-wal`/`-shm` sidecars (so committed WAL state is never lost while the main DB remains reopenable) while checking every `unlinkat` error (`DiscardRemovalFailed { partial: false \| true }`), block `GenerationFresh` whenever orphan sidecars remain until cleanly removed under authority (`OrphanSidecarsPresent`), and formalize main-DB-then-sidecars removal + clean-state gating in `SessionStore.lean` (`DiscardAuthority`, `DiscardOutcome`, `canCreateFreshStore`). | `p4-session-store.md` / `SessionStore.lean` |
| `U-P4-10` | `vemna/internal/runner/stall_watchdog.go:148,197-204` | On follow-up delivery error or delivery-only timeout, `vemna` jumped directly to `stallFallback` without checking whether genuine progress arrived during delivery against the pre-send baseline, discarding healthy attempts or hitting terminal `FailureStalled` at the restart cap. | Compare current progress against the pre-send baseline after higher-priority outcomes on both error and delivery-only timeout; if genuine progress occurred, clear `consecutive_nudges = 0` and continue the attempt with zero restart charge, falling back only when no progress occurred. | `p4-node-stall-recovery.md` / `NodeStallWatchdog.lean` |

---

## 13. Phase 4 Implementation Plan Traceability

| # | Implementation Plan (`impl-plans/active/`) | Rust Crate(s) | Reference Sources (`vemna` / `riela`) | Lean 4 Module(s) |
|---|---|---|---|---|
| 1 | `p4-workflow-model-validate.md` | `noko-workflow` | `vemna/internal/workflow/*`, `internal/diagnostics`, `internal/cron`, `internal/routine/overlap*`; `riela/Sources/RielaCLI/WorkflowInstalledAddonRequirements.swift`, `Sources/RielaAddons/*` | `WorkflowGraph`, `WorkflowValidate` |
| 2 | `p4-memory-history.md` | `noko-memory` | `internal/{memory,history,kvstore,cache,retention,routine}` | (history/retention invariants covered via `SessionStore` family/retention rules) |
| 3 | `p4-session-store.md` | `noko-session`, `noko-store-sqlite` | `internal/{session,store,publication,outputschema,regexpx,prompt,nodepayload,handover,runevent}`; `riela/Sources/RielaCore/RuntimeOutputValidation.swift` | `SessionStore` |
| 4 | `p4-loop-convergence.md` | `noko-loop` | `internal/loop/*`, `formal/VemnaSpec/Loop/*` | `LoopPolicy`, `LoopConvergence` |
| 5 | `p4-runner-core.md` | `noko-runner` | `internal/runner/*` (core), `internal/adapter/*`, `internal/e2e`; `riela/Sources/RielaCLI/WorkflowInstalledAddonRequirements.swift` | `RunnerCore` |
| 6 | `p4-node-stall-recovery.md` | `noko-workflow`, `noko-session`, `noko-runner` | `design-node-stall-recovery.md`, `internal/runner/stall*` | `NodeStallWatchdog` |
| 7 | `p4-runner-nested-fanout.md` | `noko-runner`, `noko-session` | `design-run06a.md`, `internal/runner/{nested,crossworkflow,dynamic,fanout,loop_*,entry_rerun,gitfinal,operator_cancel}*` | `NestedFanout` |
| 8 | `p4-distributed-controller-worker.md` | `noko-distributed` | `internal/distributed/*`, `internal/store/schemalock` | `DistributedLeaseFence` |
| 9 | `p4-specialist-surface-observe.md` | `noko-specialist`, `noko-surface`, `noko-observe` | `internal/{specialist,surface,observe}/*` | `SpecialistStore` |

## References

- [design-docs/specs/decisions.md](decisions.md) (D1–D21)
- [design-docs/specs/design-node-stall-recovery.md](design-node-stall-recovery.md)
- Read-only reference repositories: `/Users/taco/gits/tacogips/vemna` and `/Users/taco/gits/tacogips/riela`
