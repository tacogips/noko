# Wave 5 Child Plan: Lean 4 Core Specification for SessionStore

**Plan ID**: `wave5-lean-session-store`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Design References**: `design-docs/specs/design-workflow-runner.md` (§5.2, §11, §12 `U-P4-09`), `design-docs/specs/decisions.md` (D17, D19, D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author one comprehensive, sorry-free, warning-free Lean 4.36.0 specification and proof module:
1. `formal/NokoSpec/Core/SessionStore.lean` (namespace `NokoSpec.Core.SessionStore`)

This module formalizes the four binding relational store invariants on top of `NokoSpec.Common.{AssocMap, ListLemmas, Rel}`:
1. Full-chain schema migration (`hasCompletePath`), pure discard eligibility (`decideDiscard`), verified-authority guard (`DiscardAuthority`), ordered main-DB-then-sidecars multi-step removal (`DiscardOutcome`), orphan-sidecar reopen blocking, and clean-state fresh creation (`canCreateFreshStore`) (W5-DES-03, W5-DES-07, `U-P4-09`).
2. Work-attempt-scoped terminal-write guard (`decideTerminalWrite`).
3. Content-addressed reference-counted payload release soundness & termination.
4. Family-deletion safety guard (`decideFamilyDeletion`) and external-family preservation.

### Existing Code Patterns to Imitate (Read-Only)
- `formal/NokoSpec/Common/Rel.lean` (`Table`, `Table.lookup`, `Table.upsert`, `Table.erase`, `Table.upsert_frame`, `Table.erase_frame`, `Txn`, `error_rollback`)
- `formal/NokoSpec/Common/AssocMap.lean` (`Map`, `Unique`, `lookup_erase_other`)
- `formal/NokoSpec/Common/ListLemmas.lean` (`fold_invariant`)

### Explicit Non-Goals & Forbidden Changes
- Do NOT edit `formal/NokoSpec/Core.lean`, `formal/NokoSpec.lean`, `formal/lakefile.toml`, `formal/NokoSpec/Common/*`, `design-docs/`, `src/`, `Cargo.toml`, or any sibling `.lean` / `impl-plans/` file.
- Import ONLY `NokoSpec.Common.{AssocMap, ListLemmas, Rel}` and Lean stdlib (no cross-`NokoSpec.Core.*` imports).
- Do NOT run `lake build` in Wave 1 (use `lake env lean -DwarningAsError=true` only).
- Zero `sorry`, zero `admit`, zero vacuous theorems, zero warnings under `-DwarningAsError=true`.
- Write in English with zero emojis. Do NOT run git commands.

---

## Deliverables and Exact Theorem Contracts

### Deliverable 1: `formal/NokoSpec/Core/SessionStore.lean`
- **Namespace**: `NokoSpec.Core.SessionStore`
- **Part 1 — Schema Migration, Verified-Authority Discard, and Ordered Main-DB-Then-Sidecars Removal**:
  - `currentGeneration : Nat := 13`, `registeredSources : List Nat := [2, 3, 9, 10, 11, 12]`.
  - `hasCompletePath (stamped target : Nat) (sources : List Nat) : Bool`: true iff `stamped == target` or `(stamped < target ∧ ∀ g ∈ [stamped .. target-1], g ∈ sources)`.
  - `decideDiscard (writable : Bool) (stamped : Nat) (sources : List Nat) (hasDefinitionHeads hasQualifyingLegacyTable : Bool) : Bool`: true iff `writable = true ∧ stamped < currentGeneration ∧ hasCompletePath stamped currentGeneration sources = false ∧ hasDefinitionHeads = false ∧ hasQualifyingLegacyTable = true`.
  - `DiscardAuthority` structure separating required `exclusiveDirectoryControl : Bool` from supporting checks `holdsSchemaLock`, `privateOwnerRoot`, `dbEntryVerified`, `sidecarsVerified`.
  - `DiskFiles` structure (`mainDbPresent`, `walPresent`, `shmPresent`, `walCommittedIntact : Bool`) and `RemovalFaults` (`mainUnlinkFails`, `walUnlinkFails`, `shmUnlinkFails : Bool`).
  - `DiscardOutcome`: `noOp | discarded | failed (partial : Bool)` and `canCreateFreshStore (f : DiskFiles) : Bool := !f.mainDbPresent && !f.walPresent && !f.shmPresent`.
  - `executeDiscard (auth : DiscardAuthority) (eligible : Bool) (files : DiskFiles) (faults : RemovalFaults) : DiscardOutcome × DiskFiles`:
    - If `¬ (auth.exclusiveDirectoryControl && auth.holdsSchemaLock && auth.privateOwnerRoot && auth.dbEntryVerified && auth.sidecarsVerified && eligible)` -> `(.noOp, files)` (zero removals).
    - Else attempt main DB unlink FIRST: if `faults.mainUnlinkFails` -> `(.failed false, files)` (zero removals; both main DB and committed WAL remain intact together!).
    - Else set `mainDbPresent := false`; attempt present `-wal` unlink (if `faults.walUnlinkFails` -> `(.failed true, { files with mainDbPresent := false })`); attempt present `-shm` unlink (if `faults.shmUnlinkFails` -> `(.failed true, ...)`).
    - If all targeted unlinks succeed -> `(.discarded, { mainDbPresent := false, walPresent := false, shmPresent := false, walCommittedIntact := false })`.
  - `reopenOrphanSidecars (exclusiveDirectoryControl holdsLock privateRoot sidecarsVerified : Bool) (files : DiskFiles) (faults : RemovalFaults)` handling `mainDbPresent = false ∧ (walPresent ∨ shmPresent)`.
  - **Mandatory Proved Theorems (Part 1)**:
    1. `migratable_gens_complete`: `hasCompletePath 9 13 registeredSources = true` (and `10, 11, 12, 13`).
    2. `legacy_two_three_no_path`: `hasCompletePath 2 13 registeredSources = false ∧ hasCompletePath 3 13 registeredSources = false` (plus `0, 1, 4..8`).
    3. `discard_never_readonly_or_defs_or_newer`: `writable = false ∨ hasDefinitionHeads = true ∨ stamped ≥ currentGeneration ∨ hasCompletePath stamped currentGeneration registeredSources = true -> decideDiscard writable stamped registeredSources hasDefinitionHeads hasLegacy = false`.
    4. `discard_requires_exclusive_control`: `auth.exclusiveDirectoryControl = false -> executeDiscard auth eligible files faults = (.noOp, files)` (zero removals).
    5. `discard_requires_verified_sidecars`: `auth.sidecarsVerified = false -> executeDiscard auth eligible files faults = (.noOp, files)` (zero removals).
    6. `discard_main_failure_preserves_db_and_wal`: if `faults.mainUnlinkFails = true` and `executeDiscard` enters removal, result is `(.failed false, files)` (zero removals, `mainDbPresent` and `walPresent` and `walCommittedIntact` all preserved unchanged).
    7. `discard_sidecar_failure_blocks_fresh_and_retires_main`: when main succeeds and WAL/SHM fails, outcome is `.failed true`, resulting `mainDbPresent = false` (cannot reopen stale main DB without WAL), and `canCreateFreshStore resFiles = false`.
    8. `discard_success_iff_clean_fresh`: `(executeDiscard auth eligible files faults).1 = .discarded -> canCreateFreshStore (executeDiscard auth eligible files faults).2 = true ∧ auth.exclusiveDirectoryControl = true ∧ eligible = true`.
    9. `orphan_sidecars_block_fresh_without_authority`: when `files.mainDbPresent = false ∧ (files.walPresent = true ∨ files.shmPresent = true)`, `canCreateFreshStore files = false` and `reopenOrphanSidecars false ...` leaves `files` unchanged (zero removals).

- **Part 2 — Work-Attempt-Scoped Terminal-Write Guard (`decideTerminalWrite`)**:
  - `SessionStatus` (`created | running | suspended | completed | failed | cancelled`), `isTerminal`, `FailureKind` (`stalled | cancelled | other`).
  - `TerminalWriteDecision`: `allowed | cancellationPending | terminalSnapshotConflict`.
  - `decideTerminalWrite (hasAttempt : Bool) (stored : Option SnapshotMeta) (incoming : SnapshotMeta) (pendingCancel pendingHandover isCancellation : Bool) : TerminalWriteDecision`:
    - If `hasAttempt = false` -> `.allowed`.
    - If stored is `some s` with `s.status.isTerminal = true`: allow ONLY if `incoming.status.isTerminal ∧ incoming.status = s.status ∧ incoming.failureKind = s.failureKind ∧ s.updatedAt ≤ incoming.updatedAt`, else `.terminalSnapshotConflict`.
    - If `incoming.status.isTerminal = true ∧ (pendingCancel ∨ pendingHandover)`: allow ONLY if `isCancellation = true ∨ (incoming.status = .failed ∧ incoming.failureKind = some .stalled ∧ pendingHandover = true)`, else `.cancellationPending`.
    - Otherwise `.allowed`.
  - **Mandatory Proved Theorems (Part 2)**:
    1. `no_attempt_bypasses_guard`: `decideTerminalWrite false stored incoming pc ph ic = .allowed`.
    2. `non_terminal_cannot_overwrite_terminal`: `hasAttempt = true -> s.status.isTerminal = true -> incoming.status.isTerminal = false -> decideTerminalWrite true (some s) incoming pc ph ic = .terminalSnapshotConflict`.
    3. `stale_timestamp_cannot_overwrite_terminal`: `s.status.isTerminal = true -> incoming.updatedAt < s.updatedAt -> decideTerminalWrite true (some s) incoming pc ph ic = .terminalSnapshotConflict`.
    4. `pending_cancel_blocks_ordinary_terminal`: when stored is non-terminal, `incoming.status.isTerminal = true`, `pendingCancel = true`, `isCancellation = false`, and not `(failed, some stalled, pendingHandover = true)` -> `.cancellationPending`.
    5. `pending_cancel_allows_non_terminal`: when stored is non-terminal and `incoming.status.isTerminal = false` -> `.allowed`.
    6. `pending_handover_allows_stalled_failure`: when stored is non-terminal and `incoming = failed(some stalled)` and `pendingHandover = true` -> `.allowed`.

- **Part 3 — Reference-Counted Payload Release Soundness & Termination**:
  - Model payload set `payloads : List PayloadId`, direct root refs (executions + nested refs) `directRefs : List PayloadId`, and fragment ref edges `fragEdges : List (PayloadId × PayloadId)`.
  - `isReferenced (directRefs : List PayloadId) (fragEdges : List (PayloadId × PayloadId)) (p : PayloadId) : Bool`: `p ∈ directRefs ∨ ∃ src, (src, p) ∈ fragEdges`.
  - `sweepStep` removing only unreferenced payloads and edges originating from removed payloads; recursive `releasePayloads` structurally terminating on `payloads.length` (or explicit fuel `payloads.length`).
  - **Mandatory Proved Theorems (Part 3)**:
    1. `sweep_never_deletes_referenced`: if `p ∈ payloads` and `isReferenced directRefs fragEdges p = true`, then `p ∈ (sweepStep directRefs payloads fragEdges).1`.
    2. `release_never_deletes_direct_ref`: across any number of sweeps, every `p ∈ directRefs ∩ payloads` remains in the surviving payload set.
    3. `release_terminates_bounded`: `releasePayloads` terminates in at most `payloads.length` rounds and leaves a subset of `payloads`.

- **Part 4 — Family Deletion Guard (`decideFamilyDeletion`)**:
  - `FamilyDeleteDecision`: `allowed | blockedRunning | blockedPinned | blockedExternalRef`.
  - `decideFamilyDeletion` checks whether any member of `family` is `running`, pinned, or referenced by a session outside `family`; `deleteFamily` erases `family` IDs from `Table SessionId SessionRow` via `Rel.Table.erase` ONLY when `allowed`.
  - **Mandatory Proved Theorems (Part 4)**:
    1. `family_delete_blocks_running_pinned_external`: if any member is running, pinned, or externally referenced, `decideFamilyDeletion ≠ .allowed` and `deleteFamily` leaves the table unchanged.
    2. `family_delete_preserves_external_sessions`: for any `other ∉ family`, `Rel.Table.lookup other (deleteFamily family tbl) = Rel.Table.lookup other tbl`.

---

## Verification Commands and Required Evidence

```bash
cd formal \
  && lake env lean -DwarningAsError=true NokoSpec/Core/SessionStore.lean \
  && ! grep -rnE '\b(sorry|admit)\b' NokoSpec/Core/SessionStore.lean
```
Expected evidence: exit status `0`, zero warnings/errors, zero `sorry`/`admit`.

---

## Completion Criteria
- [x] `formal/NokoSpec/Core/SessionStore.lean` authored with all 4 invariant families and all mandatory theorems proved cleanly.
- [x] Passes `lake env lean -DwarningAsError=true` with zero warnings and zero `sorry`/`admit`.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.

### Session: 2026-11-28 (Implementation In Progress)
**Tasks Completed**: Added models for migration and discard, terminal-write decisions, bounded payload sweeping, and family deletion; proved migration examples, authority and main-unlink guards, selected terminal guards, direct-reference preservation, and external-session preservation.
**Tasks In Progress**: Prove partial-discard and clean-success consequences, strengthen family blocking theorem to derive the decision from each concrete running/pinned/external condition, and verify all exact theorem contracts. The module is not complete.
**Blockers**: None identified. Formal review and integration are downstream.

### Session: 2026-11-28 (Implementation Continuation)
**Tasks Completed**: Proved partial-discard retirement and fresh-store blocking, clean discard success, and the sidecar-failure outcome. Strengthened family deletion blocking to derive rejection and table preservation from the running, pinned, and external-reference conditions. Preserved fragment edges whose sources were not removed.
**Verification**: Standalone Lean warning-as-error and forbidden-placeholder scan passed; complete log: `tmp/plan-wave5-workflow-runner-watchdog/wave5-lean-session-store/continuation-verification.log`.
**Tasks In Progress**: Formal review and serial integration are downstream.
**Blockers**: None.
