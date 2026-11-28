# Wave 5 Child Plan: Phase 4 Plans for Session/SQLite Store & Loop Convergence

**Plan ID**: `wave5-p4-plans-session-loop`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Design References**: `design-docs/specs/design-workflow-runner.md` (§2, §5, §6, §11, §12, §13), `design-docs/specs/decisions.md` (D1–D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author two complete, idiomatic Rust Phase 4 implementation plan documents covering `noko-session` + `noko-store-sqlite` and `noko-loop`:
1. `impl-plans/active/p4-session-store.md`
2. `impl-plans/active/p4-loop-convergence.md`

These plans encode every relational store invariant (including W5-DES-03/W5-DES-07 `ExclusiveRootAuthority` + main-DB-first discard + orphan-sidecar gate), canonical bounded output-schema pattern evaluation (W5-DES-06/W5-DES-08), pure trait/SQLite crate separation (`U-P4-08`), and pure loop convergence/policy/evidence/cost engines.

### Reference Sources to Imitate / Trace (Read-Only)
- Plan format & template: `impl-plans/templates/plan-template.md`, `impl-plans/README.md` (keep each plan < 600 lines, hard cap < 1,000 lines, no full function bodies).
- `noko-session` + `noko-store-sqlite` upstream refs: `/Users/taco/gits/tacogips/vemna/internal/{session,store,publication,outputschema,regexpx,prompt,nodepayload,handover,runevent}/*`, `vemna/internal/regexpx/testdata/dialect.json`, `vemna/impl-plans/active/p4-core-sessionstore-{core,rows}.md`, `vemna/impl-plans/completed/p4-core-{session,contracts,publication,definition-history}.md`, `/Users/taco/gits/tacogips/riela/Sources/RielaCore/RuntimeOutputValidation.swift`.
- `noko-loop` upstream refs: `/Users/taco/gits/tacogips/vemna/internal/loop/*`, `vemna/formal/VemnaSpec/Loop/*`, `vemna/impl-plans/completed/p4-core-loop.md`.

### Explicit Non-Goals & Forbidden Changes
- Do NOT write Rust production code in `src/` or edit `Cargo.toml`, `mise.toml`, `design-docs/`, `formal/`, `impl-plans/README.md`, `AGENTS.md`, or `CLAUDE.md`.
- Do NOT write to `/Users/taco/gits/tacogips/vemna` or `/Users/taco/gits/tacogips/riela`.
- Do NOT put `rusqlite` or SQLite stores behind a Cargo feature on `noko-session`; keep `noko-store-sqlite` a separate crate for feature-unification-proof isolation (`U-P4-08`).
- Write in English with zero emojis. Do NOT run git commits, branches, or worktrees.

---

## Deliverables and Exact Technical Requirements

### Deliverable 1: `impl-plans/active/p4-session-store.md` (Crates: `noko-session`, `noko-store-sqlite`)
Must specify subtasks, module trees (`crates/noko-session/src/...`, `crates/noko-store-sqlite/src/...`), key Rust signatures, invariants, pitfalls, and test matrices covering:
1. **`noko-session` (Pure, SQLite-free crate)**:
   - Validated newtypes (`SessionId` matching `^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`, `ExecutionId`, `CommunicationId`, `BackendSessionId`).
   - Algebraic status enums (`SessionStatus`, `ExecutionStatus`, `FailureKind`, `MessageLifecycleStatus`, `MessageDeliveryKind`).
   - Inbox resolution & `_rielaInput` `$rielaElidedKeys`/`$rielaSameAs` structural deduplication, `ReviewFinding` extraction, `Snapshot::project`.
   - Pure store traits (`SessionStore`, `NestedInvocationStore`, `RuntimeTx`, `SnapshotLoader`) and in-memory `MemStore`.
   - Core runtime contracts: `NodeAdapter`, `StdioNodeExecutor`, `FollowUpSender`, `RunEndObserver`, `PluginResolver` (receiving `AuthorizedPluginTarget` per D20/W5-DES-04, + optional `FinalizationAcknowledger` / `TerminalRecorder`), `AttachmentProjector`, `PromptTemplate`, `NodePayload` + `ToolPolicy`, `HandoverContract`, typed `RunEvent` enum (9 core + 5 stall events).
   - **Output Schema Validator (`outputschema`)** (W5-DES-06, W5-DES-08, `U-P4-06`):
     - `completion_passed == true` first, 21 JSON Schema keywords, top-level object check, grapheme-cluster `minLength`/`maxLength`, integer/float semantics, `anyOf`/`oneOf`/`allOf`, `uniqueItems`.
     - **Canonical `noko` Pattern Dialect & Bounded Evaluation**: single canonical dialect (Rust `regex-syntax` / `fancy-regex` Unicode semantics per D15: `.` without `(?s)` matches any scalar except `\n`, so `a.b` deterministically matches carriage return `"a\rb"` and rejects `"a\nb"` identically across fast-path and fallback), linear-time `regex` DFA fast path ONLY when no advanced constructs appear (guaranteed verdict equality with fallback), step/time-bounded `fancy-regex` for atomic groups `(?>...)`, lookaround, backreferences, Unicode properties, and syntax-aware bounded normalization of `riela`-accepted possessive quantifiers (`X++`/`X*+`/`X?+`/`X{m,n}+` -> `(?>X+)` etc., respecting escapes, `[...]`, and grouping boundaries).
     - Strict 3-way outcome distinction: syntax rejection vs. ordinary `ValidationStatus::Rejected` vs. fail-closed `Err(OutputSchemaError::PatternMatchTimeout { path, .. })` with no verdict and zero publication.
     - Required pinned regression test vectors in the test matrix: `a.b` on `"a\rb"` (match) & `"a\nb"` (non-match); `a{1,2}+a` on `"aaa"` (match) & `"aa"` (non-match); `a++b` on `"aaab"` (match); `a*+a` on `"aaa"` (non-match); `a?+a` on `"aa"` (match) & `"a"` (non-match); `(?>a+)b` on `"aaab"` (match); `(?>a+)a` on `"aaa"` (non-match); catastrophic backtracking timeout returning `Err(PatternMatchTimeout)` with no verdict.
   - JSON candidate extraction & `PinnedRoot` (`O_NOFOLLOW`) staging; `Publisher` staged publication pipeline (`RoutingReconciler` -> branch eval -> `RoutingDecider` -> `StagePublication` -> `PreCommitHook` -> `CommitPublication` / `CommitNestedPublication`).
2. **`noko-store-sqlite` (Concrete SQLite persistence crate)**:
   - Unified `<root>/runtime-message-log.sqlite` (schema generation `13`) with caller-transaction handle `Tx<'_>` (never nesting `BEGIN`/`COMMIT`/`ROLLBACK`).
   - **Schema Lock, Migrate-or-Discard, and Verified-Authority Guard (W5-DES-03, W5-DES-07, `U-P4-09`)**:
     - `schemalock`, prepared-schema cache `(dev, ino, schema_version, user_version)`, `has_complete_path` (`sources = {2, 3, 9, 10, 11, 12}` -> `13`, so `9..=12` migrate while `0..=8` including `2`/`3` are `GenerationNoPath`), `decide_discard` (requires writable open, `stamped < 13`, `!has_complete_path`, absent/empty `definition_heads`, qualifying legacy table).
     - **Verified-Authority Confined Discard Guard**: requires established OS-enforced `ExclusiveRootAuthority` (absent/disabled by default -> zero removals + `StoreError::IncompatibleSchemaRequiresManualDiscard`), supporting checks (`schemalock`, private single-owner `PinnedRoot` `(mode & 0o022) == 0`, `O_NOFOLLOW` `nlink == 1` EUID-owned DB + held exclusive `flock` + `same_file`, independent `O_NOFOLLOW` `nlink == 1` EUID-owned non-symlink verification of present `-wal`/`-shm` sidecars), **main-DB-first then verified-sidecars** ordered removal checking every `unlinkat` error (`StoreError::DiscardRemovalFailed { partial: false | true }`), `DiscardOutcome::Discarded` and `GenerationFresh` gated on verified zero remaining target entries, and **orphan-sidecar reopen rule** blocking `GenerationFresh` on missing main DB + leftover sidecars (`StoreError::OrphanSidecarsPresent` without authority; verified cleanup required under authority).
   - **Terminal-Write Guard (`decide_terminal_write`)**: work-attempt scoped (`has_attempt == true`), incoming-terminal-only pending-cancellation gate (exceptions: cancellation settlement or `Failed(Stalled)` under `pending_handover`), stored-terminal immutability rejecting non-terminal writes, differing `(status, failure_kind)`, and stale `updated_at`.
   - **Content-Addressed Execution Rows & Reference-Counted Payload Release**: `_rielaExecutionStorage: "rows"`, delta save prefix/witness check, recursive unreferenced-payload sweep over executions, nested refs, and payload refs.
   - **Family Deletion (`delete_family_tx`)**: refuses `Running`, pinned, or externally referenced sessions; preserves external families bit-for-bit.
   - **Nested Invocation Journal**: SHA-256 length-prefixed invocation key (`nested-<first 32 hex>`), phase precedence (`RecoveryRequired > Delivered > ChildTerminal > Prepared`), idempotent reservation/conflict on divergence, recovery fencing, digest-verified hydration.
   - **Definition Store, Startup Identities (triggers), and Web Summaries (`1..=200`, `1..=500`)**.
3. **Lean 4 Traceability**: Cross-reference `formal/NokoSpec/Core/SessionStore.lean`.

### Deliverable 2: `impl-plans/active/p4-loop-convergence.md` (Crate: `noko-loop`)
Must specify subtasks, module tree (`crates/noko-loop/src/...`), pure side-effect-free Rust signatures, invariants, and test matrices covering:
1. **Gate Parsing & Fingerprinting** (`gate.rs`, `fingerprint.rs`): `GateResult { decision: Accepted | Rejected | NeedsWork | Skipped, severity_counts, blocking_findings, residual_risks, diagnostics }`, default `NeedsWork` on missing/unknown decision, `accept_when` synthesized blocking findings (`gate-policy-decision`, `gate-policy-max-high-findings`, `gate-policy-max-medium-findings`), fingerprint rule (`id:<id>` unless prefixed `gate-policy-`, else `message:<file_path>\0<whitespace_collapsed_message>`).
2. **Convergence Tracker** (`convergence.rs`): `Accepted` never increments `blocking_visit_count` and clears consecutive rejection streak; fingerprint set equality increments `repeated_rounds`; emits `ConvergenceViolation { GateVisitsExceeded | RepeatedFindingsStall }` with at most 8 sorted diagnostic fingerprints.
3. **Completion-Review Routing Reconciliation** (`routing.rs`): suppresses `always: true` bypass when `needs_work` or `needs_replan` is active, recording one diagnostic per correction.
4. **Terminal Corridor Selector** (`corridor.rs`): unique linear chain of unconditional local steps (`None | "always" | "true"`) ending at a transition-less sink; `acyclic_remaining_step_bound`, `has_reachable_dispatch_boundary`.
5. **Loop Policy Evaluator** (`policy.rs`): preflight and per-step policy checks, boundary-aware nested-process detection (`(^|[\s;&|()])<name>($|[\s;&|()])`, case-insensitive), write-root allowlists, allowed backends, redaction compliance, `effective_convergence_policy`, budget violation classification & single-trigger monotonicity.
6. **Cost, Lineage, Evidence, Regression, Notifications, and Stats** (`cost.rs`, `lineage.rs`, `evidence.rs`, `diff.rs`, `regression.rs`, `notify.rs`, `stats.rs`): saturating `i64` accumulator, `RecoveryLineage`, `EvidenceManifest` projector, structural JSON diff, `RegressionVerdict`, outcome notification builder, session overview, workflow stats.
7. **Lean 4 Traceability**: Cross-reference `formal/NokoSpec/Core/LoopPolicy.lean` and `formal/NokoSpec/Core/LoopConvergence.lean`.

---

## Parallel Execution and Edit Safety Protocol
- Read the latest `design-docs/specs/design-workflow-runner.md` before writing.
- Touch ONLY this plan's declared `writePaths`:
  - `impl-plans/active/p4-session-store.md`
  - `impl-plans/active/p4-loop-convergence.md`
  - `impl-plans/active/wave5-p4-plans-session-loop.md`

---

## Verification Commands and Required Evidence

```bash
test -s impl-plans/active/p4-session-store.md \
  && test -s impl-plans/active/p4-loop-convergence.md \
  && wc -l impl-plans/active/p4-session-store.md impl-plans/active/p4-loop-convergence.md \
  && rg -n 'ExclusiveRootAuthority|DiscardRemovalFailed|OrphanSidecarsPresent|PatternMatchTimeout|a\{1,2\}\+a|carriage return|decide_terminal_write|SessionStore\.lean' impl-plans/active/p4-session-store.md \
  && rg -n 'ConvergenceViolation|TerminalCorridor|LoopPolicy\.lean|LoopConvergence\.lean|gate-policy-' impl-plans/active/p4-loop-convergence.md
```
Expected evidence: both files exist and are non-empty, each line count is `< 1000`, and both `rg` checks exit `0`.

---

## Completion Criteria
- [x] `impl-plans/active/p4-session-store.md` written covering `noko-session` and `noko-store-sqlite`, all relational invariants, W5-DES-03/06/07/08 contracts, test matrices, and verification commands.
- [x] `impl-plans/active/p4-loop-convergence.md` written covering `noko-loop` pure engines, test matrices, and Lean traceability.
- [x] Verification command passes with exit status `0` and both files under 1,000 lines.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.

### Session: 2026-11-28 (Step 6)
**Tasks Completed**: Authored session/store and loop convergence Phase 4 plans; recorded their invariant and test matrices, signatures and verification commands.
**Verification**: Assigned nonempty, line-count and contract-token gate recorded in plan-local evidence.
**Blockers**: None. Formal review, integration and finalization remain downstream.

### Session: 2026-11-28 (Adversarial review revision)
**Tasks Completed**: Corrected F-SESS-01/02 and F-LOOP-01/02: follow-up binding and cancellation, workflow-owned leaf types, and selected-transition signatures. Re-ran the assigned static gate and finding-specific assertions.
**Review**: Independent re-review and integration remain downstream.
