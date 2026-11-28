# Wave 6 Lean 4 Specification: Retention Policy and GC Safety (`RetentionPolicy.lean`)

**Plan ID**: `w6-lean-retention-policy`
**Workflow Mode**: issue-resolution (Wave 6 Lean 4 specification execution; Phase 5 Rust plans remain gated under D17/D21)
**Status**: Completed
**Wave**: 1 (Parallelizable; zero dependencies)
**Design Reference**: `design-docs/specs/design-work-pkg-registry.md#4-subsystem-3-retention-and-garbage-collection-cratescorenoko-retention`, `#73-formalnokospecruntimeretentionpolicylean`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Scope

Author the complete, warning-free, zero-`sorry`, zero-`admit` Lean 4.36.0 formal specification and machine-checked proofs for `NokoSpec.Runtime.RetentionPolicy`, governing Phase 4 independent `crates/core/noko-retention` (`impl-plans/active/p5-dirtxn-retention.md` T4).

### Scope and Write Ownership

- **Depends On**: None
- **Write Paths**: `formal/NokoSpec/Runtime/RetentionPolicy.lean`, `impl-plans/active/w6-lean-retention-policy.md`
- **Shared Paths**: None
- **Artifact Roots**: None (uses pure Lean 4.36.0 core + `Std` with ZERO `NokoSpec.*` imports, verified directly via read-only `lean -DwarningAsError=true` with zero writes to `formal/.lake/`).
- **Non-Goals / Forbidden Changes**:
  - Do NOT edit `formal/NokoSpec/Runtime.lean`, `formal/NokoSpec.lean`, `formal/.lake/*`, `src/`, `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `design-docs/*`, `impl-plans/active/p5-*.md`, or read-only reference repos.
  - Do NOT invoke `lake build` in Wave 1; Wave 2 `w6-lean-runtime-hub` runs full `lake build`.
  - Do NOT use `sorry`, `admit` (as tactic OR function/constructor name — never name any symbol `admit`!), custom `axiom`, `@[implemented_by]`, or Mathlib imports.

### Existing Patterns to Imitate

- `formal/NokoSpec/Foundation/Fsafe.lean` and `formal/NokoSpec/Foundation/Cron.lean`: pure core Lean 4.36.0 inductive types, list-fold / recursive list planners with length & sum invariants, and executable `#guard` assertions under `-DwarningAsError=true`.

---

## 2. Target File, Symbols, and Proof Obligations

### Deliverable: `formal/NokoSpec/Runtime/RetentionPolicy.lean` (`namespace NokoSpec.Runtime.RetentionPolicy`)

| Category | Required Symbols / Signatures |
|---|---|
| Session-family retention model | `inductive SessionStatus \| created \| running \| suspended \| completed \| failed \| cancelled`; `inductive ProtectionFlag \| keptWorkflow \| unresolvedLineage \| rootOutsideScope \| nonterminal \| unknownOrFutureTime \| activeLease \| activeWorkTask \| pendingHandover \| pinned`; `structure SessionFamily` (`rootId : String`, `memberStatuses : List SessionStatus`, `updatedAt : Option Nat`, `bytes : Nat`, `hasActiveLease : Bool`, `hasActiveTask : Bool`, `hasPendingHandover : Bool`, `isPinned : Bool`, `inKeptWorkflow : Bool`, `lineageValid : Bool`, `rootInScope : Bool`); `structure RetentionPolicy` (`maxAge : Option Nat`, `maxBytes : Option Nat`, `familyLimit : Nat`); `structure RetentionPlan` (`selected : List SessionFamily`, `beforeBytes : Nat`, `projectedRemainingBytes : Nat`); `classifyFamilyProtection : SessionFamily -> Nat -> Option ProtectionFlag`; `sumBytes : List SessionFamily -> Nat`; `planTerminalRetention : RetentionPolicy -> Nat -> List SessionFamily -> RetentionPlan` |
| Admission, exclusive lock, & multi-reference tombstone write fence | `inductive AdmissionOutcome \| allowed \| changedDuringAdmission`; `checkFamilyAdmission : SessionFamily -> SessionFamily -> Nat -> AdmissionOutcome` (rejects membership/identity drift or newly acquired protection flag); `structure Tombstone` (`sessionId artifactRoot memoryRoot : String`, `cleanupPending : Bool`); `structure MessageTombstone` (`sessionId : String`); `structure TombstoneResumePlan` (`resumed : List Tombstone`, `skippedMismatch : List Tombstone`); `planTombstoneResume : String -> String -> Nat -> List Tombstone -> TombstoneResumePlan`; `canAcquireSessionLock : String -> Bool -> Bool -> List Tombstone -> Bool` (`allowRetired`, `lockAvailable`); `inductive SessionWriteRow` covering all 8 SQLite tables (`runtimeSnapshot (workflowExecutionId : String)`, `cliSession (sessionId : String)`, `workflowMessage (workflowExecutionId : String)`, `messagePayloadIndex (workflowExecutionId : String)`, `runtimeExecution (workflowExecutionId rootSessionId : String)`, `runtimePayload (rootSessionId : String)`, `runtimePayloadRef (rootSessionId : String)`, `nestedInvocation (parentSessionId childSessionId : String)`); `rowSessionRefs : SessionWriteRow -> List String` (`nestedInvocation p c => [p, c]`, `runtimeExecution e r => [e, r]`, etc.); `canWriteSessionRow : SessionWriteRow -> List Tombstone -> Bool` (true iff EVERY `sid ∈ rowSessionRefs row` is absent from `tombstones`); `canWriteMessageRow : String -> List MessageTombstone -> Bool` |
| Log retention & 5-field stat revalidation | `inductive LogEntryKind \| regular \| symlink \| directory \| other`; `structure LogEntry` (`name : String`, `kind : LogEntryKind`, `hidden : Bool`, `device inode size modifiedAt : Nat`); `def logGraceInterval : Nat := 86400`; `planLogRetention`; `shouldUnlinkLog : LogEntry -> Option LogEntry -> Bool` (requires `current.kind = .regular`, `device`, `inode`, `size`, and `modifiedAt` exact match) |
| GC descendant aging | `inductive DescendantTree \| file (mtime : Nat) \| dir (children : List DescendantTree) \| unreadable`; `descendantsOlderThanCutoff : Nat -> DescendantTree -> Bool` (returns `false` on `.unreadable` per `D21-W6-08`) |
| Required proved theorems (all 6 groups) | 1. **`protected_family_never_selected`**: If `classifyFamilyProtection f now ≠ none`, then `f ∉ (planTerminalRetention policy now families).selected`. 2. **`selected_length_le_familyLimit` & `remainingBytes_conservation`**: `(planTerminalRetention policy now families).selected.length ≤ policy.familyLimit` AND `plan.beforeBytes = plan.projectedRemainingBytes + sumBytes plan.selected`. 3. **`selected_implies_age_or_cap_and_unprotected`**: Every `f ∈ plan.selected` satisfies `classifyFamilyProtection f now = none` AND was selected due to age cutoff (`updatedAt + maxAge ≤ now`) or byte cap (`remaining > maxBytes`). 4. **`admission_rejects_drift_or_new_protection`, `tombstone_resume_skips_mismatched_roots`, & `retired_session_fenced_from_normal_lock_and_writes`**: `checkFamilyAdmission` returns `.changedDuringAdmission` on drift or newly protected member; `planTombstoneResume` never includes mismatched roots or `cleanupPending = false`; for any `t ∈ tombstones` (whether `t.cleanupPending = true` or `false`), `canAcquireSessionLock t.sessionId false lockAvail tombstones = false` AND for EVERY `row : SessionWriteRow` with `t.sessionId ∈ rowSessionRefs row` (specifically proving corollaries for `nestedInvocation` with retired `parentSessionId` OR retired `childSessionId`, and `runtimeExecution` with retired `workflowExecutionId` OR retired `rootSessionId`), `canWriteSessionRow row tombstones = false`, while any live-only row with zero tombstoned refs returns `true`, and resumed cleanup requires `lockAvailable = true`. 5. **`log_protected_never_selected` & `log_unlink_rejects_mutated_stat`**: No symlink, directory, non-regular, hidden, or within-24h-grace log is selected; `shouldUnlinkLog selected (some current) = false` whenever any of `kind != .regular`, `device`, `inode`, `size`, or `modifiedAt` differs. 6. **`unreadable_descendant_blocks_deletion`** (`D21-W6-08`): Any `DescendantTree` containing `.unreadable` evaluates `descendantsOlderThanCutoff cutoff tree = false`. |

---

## 3. Key Pitfalls and Edge Cases

- **STRICT ZERO `admit` IDENTIFIER RULE**: Never name any constructor, function, or theorem `admit` (use `AdmissionOutcome.allowed`, `checkFamilyAdmission`, etc.).
- **Nested invocation dual-identity fence**: Explicitly prove BOTH `retired_nested_parent_blocked` and `retired_nested_child_blocked` plus `live_row_allowed` alongside the general `retired_session_fenced_from_normal_lock_and_writes` theorem, matching Section 4.2 and `riela/Sources/RielaCLI/SessionRetentionTombstones.swift`.
- **Byte conservation under `Nat` subtraction**: Prove `sumBytes selected ≤ beforeBytes` alongside `beforeBytes = projectedRemainingBytes + sumBytes selected` (or maintain `remaining` by only subtracting `f.bytes` for `f` actually in the input list so `f.bytes ≤ remaining` holds at every step without saturating underflow!).
- **Concrete `#guard` sanity checks**: Exercise active-lease protection, `changedDuringAdmission`, `pendingRootsMismatch`, `nestedInvocation` retired-parent / retired-child / live-only, same-inode log append (`size` or `modifiedAt` changed -> `shouldUnlinkLog == false`), and nested `.unreadable` GC descendant -> `false`.

---

## 4. Verification Commands and Completion Criteria

Run in foreground from workspace root:

1. `lean -DwarningAsError=true formal/NokoSpec/Runtime/RetentionPolicy.lean` -> exits `0` with zero warnings and zero errors.
2. `(grep -rnE '\b(sorry|admit)\b|^\s*axiom\b|implemented_by' formal/NokoSpec/Runtime/RetentionPolicy.lean; s=$?; test "$s" -eq 1)` -> exits `0` (zero matches).

### Completion Criteria

- [x] `formal/NokoSpec/Runtime/RetentionPolicy.lean` defines all required retention, lock/tombstone/8-table write-fence, 5-field log, and GC models, all 6 theorem groups, and `#guard` checks
- [x] Both verification commands exit `0` with zero warnings, zero `sorry`/`admit`, zero custom axioms
- [x] Progress Log below updated by the implementing worker

---

## 5. Progress Log

### Session: 2026-11-28 (PLAN-WAVE-6 Step 6 Implementation)
**Tasks Completed**: Implemented the standalone retention, tombstone, log, and GC models, proofs, and executable guards. Both scoped verification commands exited 0; logs are in `tmp/noko-plan-wave-6/w6-lean-retention-policy/`.
**Notes**: Formal review remains pending. Runtime hub wiring and the full Lake build belong to the Wave 2 plan.

### Session: 2026-11-28 (PLAN-WAVE-6 Step 4 Plan Authoring)
**Tasks Completed**: Plan authored for Wave 1 parallel fanout execution.
**Notes**: Pure Lean 4.36.0 core + `Std` (zero `formal/.lake` writes during Wave 1).

## Related Plans

- **Next**: `w6-lean-runtime-hub.md` (Wave 2)
- **Governs**: `p5-dirtxn-retention.md` (T4)
