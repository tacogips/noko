# Wave 6 Lean 4 Specification: DirTxn Atomicity (`DirTxnAtomicity.lean`)

**Plan ID**: `w6-lean-dirtxn-atomicity`
**Workflow Mode**: issue-resolution (Wave 6 Lean 4 specification execution; Phase 5 Rust plans remain gated under D17/D21)
**Status**: Completed
**Wave**: 1 (Parallelizable; zero dependencies)
**Design Reference**: `design-docs/specs/design-work-pkg-registry.md#32-unified-crash-safe-directory-transaction-engine-dirtxn`, `#63-mutable-workflow-registry-mutable`, `#64-deterministic-multi-scope-resolution-catalog-coordinator-consolidation-service-definition-routine-and-graphql-seams`, `#72-formalnokospecruntimedirtxnatomicitylean`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Scope

Author the complete, warning-free, zero-`sorry`, zero-`admit` Lean 4.36.0 formal specification and machine-checked proofs for `NokoSpec.Runtime.DirTxnAtomicity`, governing `noko-registry::dirtxn`, `noko-registry::mutable`, and `noko-registry::coordinator` consolidation recovery (`impl-plans/active/p5-dirtxn-retention.md` and `p5-pkg-registry.md`).

### Scope and Write Ownership

- **Depends On**: None
- **Write Paths**: `formal/NokoSpec/Runtime/DirTxnAtomicity.lean`, `impl-plans/active/w6-lean-dirtxn-atomicity.md`
- **Shared Paths**: None
- **Artifact Roots**: None (uses pure Lean 4.36.0 core + `Std` with ZERO `NokoSpec.*` imports, verified directly via read-only `lean -DwarningAsError=true` with zero writes to `formal/.lake/`).
- **Non-Goals / Forbidden Changes**:
  - Do NOT edit `formal/NokoSpec/Runtime.lean`, `formal/NokoSpec.lean`, `formal/.lake/*`, `src/`, `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `design-docs/*`, `impl-plans/active/p5-*.md`, or read-only reference repos.
  - Do NOT invoke `lake build` in Wave 1; Wave 2 `w6-lean-runtime-hub` runs full `lake build`.
  - Do NOT use `sorry`, `admit` (as tactic or identifier), custom `axiom`, `@[implemented_by]`, or Mathlib imports.

### Existing Patterns to Imitate

- `formal/NokoSpec/Foundation/Fsafe.lean`: pure core Lean 4.36.0 inductive types, total decidable functions, exhaustive case-split proofs (`cases ... <;> simp`), and executable `#guard` assertions.

---

## 2. Target File, Symbols, and Proof Obligations

### Deliverable: `formal/NokoSpec/Runtime/DirTxnAtomicity.lean` (`namespace NokoSpec.Runtime.DirTxnAtomicity`)

| Category | Required Symbols / Signatures |
|---|---|
| Primary DirTxn model | `inductive TxnPhase \| preparing \| prepared \| committing \| liveMoved \| published \| committed \| failed \| recovered` (with `TxnPhase.isTerminal : TxnPhase -> Bool`); `inductive TxnKind \| apply \| restore`; `inductive DirContent \| absent \| before \| after \| corrupt`; `inductive MarkerState \| absent \| complete \| sidecarOnly (digestMatchesOwner : Bool) \| recordOnly \| nonRegular`; `structure DiskState` (`live rollback staging : DirContent`, `stableMarker activeMarker : MarkerState`); `inductive RecoveryAction \| noOp \| rollbackPreCommit \| restoreRollback \| rollForward \| cleanupCommitted \| cleanupFailed \| cleanupRecovered \| ambiguousNoAction` |
| Journal & step relations | `validateTransition : TxnPhase -> TxnPhase -> Bool` (strictly `false` from terminal phases); `GenerationRecord` + `validGenerationChain : List GenerationRecord -> Bool` (1-based contiguous sequence, `verification` added only from `preparing`, monotonic `diagnostics`, adjacent `validateTransition`); `forwardStep : (TxnPhase × DiskState) -> (TxnPhase × DiskState) -> Prop` (or finite/inductive `ReachableCrashState : TxnPhase -> DiskState -> Prop`) covering EVERY commit step (`preparing -> prepared -> committing -> liveMoved -> published -> committed -> remove rollback -> unlink stable record [sidecarOnly true] -> unlink stable sidecar -> unlink active record [sidecarOnly true] -> unlink active sidecar`) AND EVERY pre-commit failure step (`preparing/prepared -> write failed -> remove staging -> unlink stable record -> unlink stable sidecar -> unlink active record -> unlink active sidecar`), explicitly including `failed` with remaining `staging = .after` AND the lone final authenticated `activeMarker = .sidecarOnly true` state (when `rollback = .absent`, `staging = .absent`, `stableMarker = .absent`) |
| Recovery functions | `decideRecovery : TxnPhase -> DiskState -> RecoveryAction`; `decideDetachedRecovery : TxnPhase -> Option String -> String -> String -> RecoveryAction`; `applyRecovery : TxnPhase -> DiskState -> (TxnPhase × DiskState)` |
| Secondary registry models | 5-phase mutable registry `MutablePhase` + `decideMutableRecovery`; 4-phase consolidation `ConsolidationPhase` + `decideConsolidationRecovery` |
| Required proved theorems (all 6 groups) | 1. **Terminal phase absorption (`terminal_no_outgoing_transition`, `applyRecovery_preserves_terminal_phase`)**: `p.isTerminal = true -> validateTransition p p' = false`, AND `p.isTerminal = true -> (applyRecovery p d).1 = p` (terminal cleanup removes residual rollback/staging/markers without writing any phase transition). 2. **Crash-recovery atomicity (`reachable_crash_recovers_atomically`)**: For EVERY reachable crash state `(p, d)` (`ReachableCrashState p d`), `decideRecovery p d ≠ .ambiguousNoAction`, and letting `(p', d') := applyRecovery p d`: `p'.isTerminal = true`, `(p.isTerminal = true -> p' = p)`, `(d'.live = .before <-> (p' = .failed ∨ p' = .recovered))`, `(d'.live = .after <-> p' = .committed)`, and `d'.rollback = .absent ∧ d'.staging = .absent ∧ d'.stableMarker = .absent ∧ d'.activeMarker = .absent`. 3. **Commit-point cut characterization (`preCommit_rolls_back`, `postPublish_rolls_forward`)**: Reachable crashes strictly before `live -> rollback` rename recover to `live = .before` (`failed` or `recovered`); reachable crashes at or after `staging -> live` rename (`published`, `committed`) finish with `live = .after` and `phase = .committed`. 4. **Fail-closed ambiguity preservation (`ambiguous_leaves_disk_unchanged`)**: Whenever `decideRecovery p d = .ambiguousNoAction` (including corrupt digest, both live and rollback absent, `recordOnly`, `nonRegular`, unauthenticated `sidecarOnly false`, `recovered` with unexpected staging), `applyRecovery p d = (p, d)` (zero disk mutation). 5. **Recovery idempotence (`recover_idempotent`)**: For every reachable crash state `(p, d)`, letting `(p', d') := applyRecovery p d`, `decideRecovery p' d' = .noOp` and `applyRecovery p' d' = (p', d')`. 6. **Mutable & consolidation digest-mismatch safety (`decideMutableRecovery_mismatch_ambiguous`, `decideConsolidationRecovery_mismatch_ambiguous`)**: Digest mismatch in either secondary recovery table always yields ambiguous/error (never silently rolls back or rolls forward). |

---

## 3. Key Pitfalls and Edge Cases

- **Do NOT conflate terminal journal phase with completed filesystem cleanup**: `committed` with remaining verified `rollback`/markers yields `.cleanupCommitted` (keeping `phase = .committed`); `failed` with remaining `staging`/markers yields `.cleanupFailed` (keeping `phase = .failed`); `recovered` with `rollback = .absent ∧ staging = .absent` and remaining markers yields `.cleanupRecovered` (keeping `phase = .recovered`); `recovered` with unexpected `staging ≠ .absent` MUST yield `.ambiguousNoAction`!
- **Distinguish authenticated vs unauthenticated `sidecarOnly`**: `MarkerState.sidecarOnly true` is permitted ONLY during authenticated terminal cleanup (`committed | failed | recovered`); `MarkerState.sidecarOnly false`, `MarkerState.recordOnly`, and `MarkerState.nonRegular` MUST ALWAYS return `.ambiguousNoAction`!
- **Lone final `active.json.sha256` state**: Explicitly include `(p, { live := ..., rollback := .absent, staging := .absent, stableMarker := .absent, activeMarker := .sidecarOnly true })` in `ReachableCrashState` for `p ∈ {.committed, .failed, .recovered}` and verify via `#guard` that it cleans up to all-absent while `activeMarker := .sidecarOnly false` returns `.ambiguousNoAction`.
- **Keep `ReachableCrashState` clean and inductive**: An explicit finite/inductive enumeration of the reachable execution states along the commit and pre-commit-failure traces (mirroring `forwardStep`) makes `reachable_crash_recovers_atomically` and `recover_idempotent` crisp, complete, and fast to check under Lean 4.36.0.

---

## 4. Verification Commands and Completion Criteria

Run in foreground from workspace root:

1. `lean -DwarningAsError=true formal/NokoSpec/Runtime/DirTxnAtomicity.lean` -> exits `0` with zero warnings and zero errors.
2. `(grep -rnE '\b(sorry|admit)\b|^\s*axiom\b|implemented_by' formal/NokoSpec/Runtime/DirTxnAtomicity.lean; s=$?; test "$s" -eq 1)` -> exits `0` (zero matches).

### Completion Criteria

- [x] `formal/NokoSpec/Runtime/DirTxnAtomicity.lean` implements all primary and secondary models, `ReachableCrashState` (including `failed` + staging and lone final `sidecarOnly true`), all 6 theorem groups, and `#guard` checks
- [x] Both verification commands exit `0` with zero warnings, zero `sorry`/`admit`, zero custom axioms
- [x] Progress Log below updated by the implementing worker

---

## 5. Progress Log

### Session: 2026-11-28 (PLAN-WAVE-6 Step 4 Plan Authoring)
**Tasks Completed**: Plan authored for Wave 1 parallel fanout execution.
**Notes**: Pure Lean 4.36.0 core + `Std` (zero `formal/.lake` writes during Wave 1).

### Session: 2026-11-28 (PLAN-WAVE-6 Step 6 Implementation)
**Tasks Completed**: Implemented the standalone DirTxn crash-state and recovery models, journal validation, mutable and consolidation recovery, six theorem groups, and executable edge-case checks.
**Verification**: Standalone warning-as-error Lean check and the prohibited-construct scan passed.
**Notes**: Formal review and Wave 2 integration remain downstream; no Lake build was run.

## Related Plans

- **Next**: `w6-lean-runtime-hub.md` (Wave 2)
- **Governs**: `p5-dirtxn-retention.md`, `p5-pkg-registry.md`
