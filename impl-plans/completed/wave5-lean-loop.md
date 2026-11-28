# Wave 5 Child Plan: Lean 4 Core Specifications for LoopPolicy & LoopConvergence

**Plan ID**: `wave5-lean-loop`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Design References**: `design-docs/specs/design-workflow-runner.md` (§6, §8.4, §11), `design-docs/specs/decisions.md` (D17, D19, D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author two complete, sorry-free, warning-free Lean 4.36.0 specification and proof modules:
1. `formal/NokoSpec/Core/LoopPolicy.lean` (namespace `NokoSpec.Core.LoopPolicy`)
2. `formal/NokoSpec/Core/LoopConvergence.lean` (namespace `NokoSpec.Core.LoopConvergence`)

Both modules MUST be standalone over `NokoSpec.Common.*` (importing ONLY `NokoSpec.Common.{AssocMap, ListLemmas, Rel}` and Lean stdlib, NO cross-`NokoSpec.Core.*` imports) so Wave 1 typechecks cleanly with `lake env lean -DwarningAsError=true`.

### Existing Code Patterns to Imitate (Read-Only)
- `formal/NokoSpec/Common/{AssocMap,ListLemmas,Rel,WriteRetry}.lean`
- Reference semantics (read-only): `/Users/taco/gits/tacogips/vemna/formal/VemnaSpec/Loop/{Basic,Policy,PolicyProofs,Convergence,ConvergenceProofs,Routing,RoutingProofs,Corridor}.lean` (adapt cleanly to idiomatic `NokoSpec` Lean 4.36.0 without Go/Swift quirks per D19).

### Explicit Non-Goals & Forbidden Changes
- Do NOT edit `formal/NokoSpec/Core.lean`, `formal/NokoSpec.lean`, `formal/lakefile.toml`, `formal/NokoSpec/Common/*`, `design-docs/`, `src/`, `Cargo.toml`, or any sibling file.
- Do NOT run `lake build` in Wave 1 (use `lake env lean -DwarningAsError=true` only).
- Zero `sorry`, zero `admit`, zero vacuous theorems, zero warnings under `-DwarningAsError=true`.
- Write in English with zero emojis. Do NOT run git commands.

---

## Deliverables and Exact Theorem Contracts

### Deliverable 1: `formal/NokoSpec/Core/LoopPolicy.lean`
- **Namespace**: `NokoSpec.Core.LoopPolicy`
- **Modeled Data & Functions**:
  - `EffectiveConvergencePolicy`: `authored (maxVisits maxRepeated : Nat) | defaultPolicy (maxVisits maxRepeated : Nat) | disabled | inactive`.
  - `effectiveConvergencePolicy (hasReviewGate : Bool) (authoredEnabled : Option Bool) (authoredMaxVisits authoredMaxRepeated : Nat) : EffectiveConvergencePolicy` (returns `.defaultPolicy 4 2` when `hasReviewGate = true` and `authoredEnabled = none`, `.authored ...` when `some true`, `.disabled` when `some false`, `.inactive` when `hasReviewGate = false`).
  - Boundary-aware nested-process token matcher: `isDelim (c : Char) : Bool` (whitespace or `;`, `&`, `|`, `(`, `)`), `matchesProcessToken (cmd : List Char) (target : List Char) : Bool` requiring exact boundary delimiters before and after `target` (never matching substrings embedded in identifiers like `my_noko_tool`).
  - Budget state & violation classification: `BudgetConfig` (`maxTotalTokens`, `maxWallClockMs`, `maxSessionAttempts : Option Nat`), `BudgetUsage` (`totalTokens`, `wallClockMs : Option Nat`, `attemptNumber : Nat`), `BudgetViolation` (`none | tokensExceeded | wallClockExceeded | attemptsExceeded`), `checkBudget : BudgetConfig -> BudgetUsage -> BudgetViolation`, plus single-trigger emission tracker `BudgetEmitState` (`emitted : Bool`, `recordBudgetCheck`).
- **Mandatory Substantive Theorems**:
  1. `effectiveConvergencePolicy_total_and_default`: when `hasReviewGate = true` and `authoredEnabled = none`, `effectiveConvergencePolicy` returns `.defaultPolicy 4 2`; when `hasReviewGate = false`, returns `.inactive`; when `authoredEnabled = some false`, returns `.disabled`.
  2. `boundary_matcher_rejects_embedded`: matching a non-empty `target` surrounded by non-delimiter letters fails (`matchesProcessToken` requires boundary delimiters or list ends, rejecting embedded substring false positives).
  3. `boundary_matcher_accepts_standalone`: standalone `target` (or delimited by spaces/shell separators) matches cleanly.
  4. `absent_usage_never_trips_token_budget`: when `usage.totalTokens = none` and `usage.wallClockMs = none` and `attempts` is within cap, `checkBudget cfg usage = .none`.
  5. `budget_single_trigger_monotonic`: `emitted` is monotone (`false -> true` at most once) and once `emitted = true`, subsequent `recordBudgetCheck` calls emit zero additional `budget_exceeded` events.

### Deliverable 2: `formal/NokoSpec/Core/LoopConvergence.lean`
- **Namespace**: `NokoSpec.Core.LoopConvergence`
- **Modeled Data & Functions**:
  - `GateDecision`: `accepted | rejected | needsWork | skipped`.
  - `ConvergenceViolation`: `none | gateVisitsExceeded | repeatedFindingsStall`.
  - `TrackerState` (`blockingVisitCount`, `repeatedRounds : Nat`, `lastRejectedFingerprints : Option (List String)`).
  - `recordGateVisit (maxVisits maxRepeated : Nat) (st : TrackerState) (decision : GateDecision) (fingerprints : List String) : TrackerState × ConvergenceViolation`:
    - `.accepted`: leaves `blockingVisitCount` unchanged, resets `repeatedRounds := 0` and `lastRejectedFingerprints := none`, returns `.none`.
    - `.skipped`: leaves state unchanged, returns `.none`.
    - `.rejected` / `.needsWork`: increments `blockingVisitCount` by `1`; if `lastRejectedFingerprints = some prev` and `prev` has the same set of fingerprints as `fingerprints`, increments `repeatedRounds` by `1`, else sets `repeatedRounds := 1` (or `0` on first non-repeat); checks `blockingVisitCount ≥ maxVisits` -> `.gateVisitsExceeded` and `repeatedRounds ≥ maxRepeated` -> `.repeatedFindingsStall`.
  - Completion-review routing reconciliation: `RoutingFlags` (`always`, `needsWork`, `needsReplan`, `accepted : Bool`), `reconcileRouting (decision : GateDecision) (needsReplan : Bool) (flags : RoutingFlags) : RoutingFlags` clearing `always := false` whenever `decision = .needsWork ∨ needsReplan = true`.
  - Terminal-step reserve: `terminalReserve (corridorLen : Nat) : Nat := max 3 corridorLen`, `shouldRedirectToReserve (remainingBudget corridorLen : Nat) : Bool := remainingBudget ≤ terminalReserve corridorLen`.
- **Mandatory Substantive Theorems**:
  1. `accepted_never_consumes_blocking_visits`: `(recordGateVisit mv mr st .accepted fps).1.blockingVisitCount = st.blockingVisitCount ∧ (recordGateVisit mv mr st .accepted fps).1.repeatedRounds = 0 ∧ (recordGateVisit mv mr st .accepted fps).2 = .none`.
  2. `repeated_rejected_fingerprints_detect_stall`: when `st.lastRejectedFingerprints = some fps` (same set) and incrementing reaches `maxRepeated` (while below `maxVisits`), `recordGateVisit` returns `.repeatedFindingsStall`.
  3. `blocking_visits_exceeded_detected`: when `st.blockingVisitCount + 1 ≥ maxVisits` and `decision = .rejected ∨ decision = .needsWork`, violation is non-`none`.
  4. `reconcile_suppresses_always_on_needs_work_or_replan`: `(decision = .needsWork ∨ needsReplan = true) -> (reconcileRouting decision needsReplan flags).always = false`.
  5. `terminal_reserve_at_least_three_and_corridor`: `3 ≤ terminalReserve corridorLen ∧ corridorLen ≤ terminalReserve corridorLen`, and `remainingBudget ≤ corridorLen -> shouldRedirectToReserve remainingBudget corridorLen = true`.

---

## Verification Commands and Required Evidence

```bash
cd formal \
  && lake env lean -DwarningAsError=true NokoSpec/Core/LoopPolicy.lean \
  && lake env lean -DwarningAsError=true NokoSpec/Core/LoopConvergence.lean \
  && ! grep -rnE '\b(sorry|admit)\b' NokoSpec/Core/LoopPolicy.lean NokoSpec/Core/LoopConvergence.lean
```
Expected evidence: exit status `0`, zero warnings/errors, zero `sorry`/`admit`.

---

## Completion Criteria
- [x] `formal/NokoSpec/Core/LoopPolicy.lean` authored with all mandatory theorems proved cleanly.
- [x] `formal/NokoSpec/Core/LoopConvergence.lean` authored with all mandatory theorems proved cleanly.
- [x] Both files pass `lake env lean -DwarningAsError=true` with zero warnings and zero `sorry`/`admit`.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.

### Session: 2026-11-28 (Implementation)
**Tasks Completed**: Authored standalone loop policy and convergence modules, with boundary matching, budget emission, set-based convergence, routing, reserve, and proofs. Standalone warning-as-error verification and proof-placeholder scan passed.
**Tasks In Progress**: Formal review and downstream serial wiring.
**Blockers**: None.

### Session: 2026-11-28 (Proof continuation)
**Tasks Completed**: Proved general rejection for delimiter-free commands longer than the target and general acceptance for standalone and delimiter-surrounded nonempty targets. Both modules passed standalone warning-as-error verification and the proof-placeholder scan.
**Tasks In Progress**: Formal review and downstream serial wiring.
**Blockers**: None.
