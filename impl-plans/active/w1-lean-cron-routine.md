# Wave 1 Lean 4 Specification: Foundation Cron and Routine

**Plan ID**: `w1-lean-cron-routine`
**Status**: In Progress
**Wave**: 1 (Parallelizable; zero dependencies)
**Design Reference**: `design-docs/specs/design-lean-verification.md#45-foundationcronlean`, `#46-foundationroutinelean`; `design-docs/specs/architecture.md#31-layer-0-foundation-crates`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Scope

Author complete, warning-free, zero-`sorry` Lean 4.36.0 formal specifications and machine-checked proofs for `NokoSpec.Foundation.Cron` (six-field timezone-aware cron matching, shorthand `every` validation, and strict-cutoff `previousOccurrence` with calendar-relative nine-year lower bound) and `NokoSpec.Foundation.Routine` (event overlap policy resolution, bounded overlap state machine, and monotonic routine run completion), governing `noko-cron` and `noko-routine`.

### Scope and Write Ownership

- **Write Paths**: `formal/NokoSpec/Foundation/Cron.lean`, `formal/NokoSpec/Foundation/Routine.lean`, `impl-plans/active/w1-lean-cron-routine.md`
- **Shared Paths**: None (do NOT edit `formal/NokoSpec/Foundation.lean` or `formal/NokoSpec.lean`; Wave 2 `w1-lean-foundation-hub` wires those imports).
- **Non-Goals / Forbidden Changes**:
  - Do NOT edit `src/`, `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `formal/NokoSpec/Common/*`, or read-only reference repos.
  - Do NOT run `lake build` concurrently from Wave 1 (use read-only `lake env lean -DwarningAsError=true`).
  - Do NOT use `sorry`, `admit`, custom `axiom`, `@[implemented_by]`, or Mathlib imports.

### Existing Patterns to Imitate

- `formal/NokoSpec/Common/ListLemmas.lean:fold_invariant` and `formal/NokoSpec/Common/TomlSubset.lean:#guard` — clean executable Lean 4.36.0 definitions, total recursion, and `#guard` checks under `-DwarningAsError=true`.

---

## 2. Target Files, Symbols, and Proof Obligations

### Deliverable 1: `formal/NokoSpec/Foundation/Cron.lean` (`namespace NokoSpec.Foundation.Cron`)

| Category | Required Symbols / Signatures |
|----------|-------------------------------|
| Cron & timezone model | `def maximumCatchUpSeconds : Nat := 3600`; `def searchHorizonYears : Nat := 9`; `normalizeDow (d : Nat) : Nat` (`7 -> 0`, else `d % 7`); `inductive EveryUnit \| seconds \| minutes \| hours`; `everyModulus : EveryUnit -> Nat` (`60`, `60`, `24`); `validateEvery (unit : EveryUnit) (n : Nat) : Bool`; `structure LocalDateTime` (`second minute hour dayOfMonth month dayOfWeek : Nat`); `structure Schedule` (`seconds minutes hours daysOfMonth months daysOfWeek : List Nat`, `domRestricted dowRestricted : Bool`); `matches (sched : Schedule) (dt : LocalDateTime) : Bool` (DOM-OR-DOW when both restricted); `abbrev ZoneProjection := Int -> LocalDateTime`; `structure Cutoff` (`epochSec : Int`, `subsecNanos : Nat`); `maxCandidateSec (before : Cutoff) : Int := if before.subsecNanos > 0 then before.epochSec else before.epochSec - 1`; `minCandidateSec (horizonLower : Cutoff) : Int := if horizonLower.subsecNanos == 0 then horizonLower.epochSec else horizonLower.epochSec + 1`; `previousOccurrence (sched : Schedule) (toLocal : ZoneProjection) (before horizonLower : Cutoff) : Option Int` (descending search over `[minCandidateSec horizonLower, maxCandidateSec before]` using `Nat` span `(maxCandidateSec before - minCandidateSec horizonLower + 1).toNat`); pure Gregorian `utcProjection : ZoneProjection` and `fixedOffsetProjection (offsetSec : Int) : ZoneProjection := fun t => utcProjection (t + offsetSec)` |
| Proved theorems | 1. **DOW normalization**: `normalizeDow_seven : normalizeDow 7 = 0` and `normalizeDow_lt_seven (d : Nat) : normalizeDow d < 7`. 2. **Shorthand divisor soundness**: `validateEvery_iff` — `validateEvery unit n = true ↔ n > 0 ∧ everyModulus unit % n = 0`. 3. **DOM-OR-DOW semantics**: `matches_both_restricted_iff` (when both `domRestricted` and `dowRestricted` are `true`, day matching holds iff DOM matches OR DOW matches) and `matches_single_restricted`. 4. **Strict soundness & maximality (`some t`)**: `previousOccurrence_some_bounds` (`minCandidateSec horizonLower ≤ t ∧ t ≤ maxCandidateSec before`, plus corollary `before.subsecNanos = 0 -> t < before.epochSec`), `previousOccurrence_some_matches` (`matches sched (toLocal t) = true`), and `previousOccurrence_some_maximal` (`∀ t', t < t' -> t' ≤ maxCandidateSec before -> matches sched (toLocal t') = false`). 5. **Exact `none` completeness**: `previousOccurrence_none_iff` — `previousOccurrence sched toLocal before horizonLower = none ↔ ∀ t, minCandidateSec horizonLower ≤ t -> t ≤ maxCandidateSec before -> matches sched (toLocal t) = false`. 6. **Integral vs fractional cutoff & timezone discrimination**: `previousOccurrence_always_integral` (for always-matching schedule with non-empty horizon and `before.subsecNanos = 0`, returns `some (before.epochSec - 1)`); `previousOccurrence_always_fractional` (with `before.subsecNanos > 0`, returns `some before.epochSec`); and `previousOccurrence_utc_vs_tokyo` proving for `0 0 9 * * *` at cutoff `1793102400` (`2026-10-27T12:00:00Z`) that `utcProjection` returns `some 1793091600` (`2026-10-27T09:00:00Z`) while `fixedOffsetProjection 32400` (`Asia/Tokyo`) returns `some 1793059200` (`2026-10-27T00:00:00Z`). |

### Deliverable 2: `formal/NokoSpec/Foundation/Routine.lean` (`namespace NokoSpec.Foundation.Routine`)

| Category | Required Symbols / Signatures |
|----------|-------------------------------|
| Overlap & routine model | `inductive OverlapPolicy \| skip \| cancelRunning \| queue \| concurrent`; `inductive OverlapSource \| binding \| workflow \| default`; `structure OverlapSettings` (`policy : Option OverlapPolicy`, `maxQueuedRuns : Option Int`, `maxConcurrentRuns : Option Int`); `inductive OverlapError \| invalidMaxQueued \| invalidMaxConcurrent`; `structure ResolvedOverlap` (`policy : OverlapPolicy`, `source : OverlapSource`, `maxQueuedRuns : Option Nat`, `maxConcurrentRuns : Option Nat`); `resolveOverlap (binding workflow : Option OverlapSettings) : Except OverlapError ResolvedOverlap` (binding overrides workflow; default `skip`; `queue` defaults `maxQueuedRuns = some 1`; `concurrent` preserves `maxConcurrentRuns = none` for uncapped concurrency or `some cap` with `cap ≥ 1`; explicit caps `< 1` rejected; valid `> 0` mismatched caps normalized to `none`); `structure OverlapState` (`active : Nat`, `queued : Nat`); `inductive OverlapDecision \| startNow \| skipRun \| cancelAndStart \| enqueue \| rejectQueueFull`; `maxActiveOf (r : ResolvedOverlap) : Option Nat` (`some 1` for `.skip`/`.cancelRunning`/`.queue`, `r.maxConcurrentRuns` for `.concurrent` so `none` represents uncapped concurrency); `maxQueuedOf (r : ResolvedOverlap) : Nat` (`r.maxQueuedRuns.getD 1` for `.queue`, `0` otherwise); `ValidResolved (r : ResolvedOverlap) : Prop` (`∀ cap, maxActiveOf r = some cap -> cap > 0`); `ValidOverlapState (r : ResolvedOverlap) (s : OverlapState) : Prop` (`(match maxActiveOf r with \| some cap => s.active ≤ cap \| none => True) ∧ s.queued ≤ maxQueuedOf r`); `admit (r : ResolvedOverlap) (s : OverlapState) : OverlapState × OverlapDecision` (under `.concurrent` with `maxConcurrentRuns = none`, always returns `({ s with active := s.active + 1 }, .startNow)`; with `some cap`, starts if `s.active < cap` else `.skipRun`); `completeOne (r : ResolvedOverlap) (s : OverlapState) : OverlapState`; `structure RoutineCompletion` (`lastRunAt : Option Int`, `runCount : Nat`); `recordRunCompletion (c : RoutineCompletion) (atSec : Int) : RoutineCompletion` |
| Proved theorems | 1. **Precedence**: `resolveOverlap_binding_wins` (non-`none` binding policy sets `source = .binding`) and `resolveOverlap_default_skip` (both `none` yields `.ok` with `policy = .skip`, `source = .default`). 2. **Cap validation & resolved soundness**: `resolveOverlap_rejects_nonpositive_queue_cap` (explicit `maxQueuedRuns = some n` with `n ≤ 0` returns `.error .invalidMaxQueued`), `resolveOverlap_rejects_nonpositive_concurrent_cap`, `resolveOverlap_ignores_mismatched_cap` (under `.skip` with valid `n > 0`, `maxQueuedRuns = some n` succeeds with normalized `maxQueuedRuns = none`), and `resolveOverlap_valid` (every `.ok r` satisfies `ValidResolved r`). 3. **Concurrency & queue bounds (both capped and uncapped)**: `admit_preserves_valid` (assuming `ValidResolved r` and `ValidOverlapState r s`, `ValidOverlapState r (admit r s).1`), `completeOne_preserves_valid`, `admit_concurrent_uncapped_starts` (`r.policy = .concurrent -> r.maxConcurrentRuns = none -> admit r s = ({ s with active := s.active + 1 }, .startNow)`), and `admit_concurrent_capped_skips_at_cap` (`r.policy = .concurrent -> r.maxConcurrentRuns = some cap -> s.active ≥ cap -> admit r s = (s, .skipRun)`). 4. **Lossless queue draining**: `completeOne_drains_queue` — when `s.active > 0` and `s.queued > 0`, `completeOne r s` decrements `queued` by `1` and keeps `active` unchanged (transitioning one queued run into active without dropping runs or exceeding bounds). 5. **Completion monotonicity**: `recordRunCompletion_monotone` (`oldLast ≤ newLast` whenever `c.lastRunAt = some oldLast`) and `recordRunCompletion_increments_count` (`(recordRunCompletion c t).runCount = c.runCount + 1`). |

---

## 3. Key Pitfalls and Edge Cases

- **`Cron.previousOccurrence` recursion and speed (W1-DESIGN-07)**: Write a tiny structural-recursion helper `searchDown (pred : Int -> Bool) (cur : Int) : Nat -> Option Int` taking `remaining : Nat` (`remaining = (hi - lo + 1).toNat` when `lo ≤ hi`, else `0`). That makes the induction for soundness, maximality, and exact `none` completeness 10 lines long, and for the `utc_vs_tokyo` proof (where the search hits a match within 3-12 hours = 10,800-43,200 seconds, or using a 1-day test horizon of 86,400 seconds / direct theorem via `previousOccurrence_some_maximal`!), **NEVER** try `decide` over a 9-year second loop! Instead, prove `previousOccurrence_utc_vs_tokyo` cleanly using a direct witness + maximality / small-step lemma or `utcProjection` algebraic arithmetic so `lake env lean` finishes in `< 2` seconds!
- **Gregorian `utcProjection` accuracy**: Use Howard Hinnant's exact civil-from-days algorithm (`z := floorDiv epochSec 86400 + 719468`) with `dayOfWeek := (floorDiv epochSec 86400 + 4).emod 7` (where `0 = Sunday`, `2 = Tuesday` for `2026-10-27`) and verify `utcProjection 1793102400`, `1793091600`, and `1793059200` with `#guard`!
- **`Routine.resolveOverlap` mismatched cap check & uncapped concurrency (Round 2 Amendment)**: Validate any explicitly provided `maxQueuedRuns` (`≤ 0 -> .error .invalidMaxQueued`) and `maxConcurrentRuns` (`≤ 0 -> .error .invalidMaxConcurrent`) first, then normalize valid (`> 0`) mismatched caps to `none` in `ResolvedOverlap` (e.g., `maxQueuedRuns = some 5` under `.skip` succeeds with `maxQueuedRuns = none`). Under `.concurrent`, preserve `maxConcurrentRuns = none` so `maxActiveOf r = none` represents uncapped concurrency matching `/Users/taco/gits/tacogips/riela/Sources/RielaCLI/EventCronOverlapDispatcher.swift:244-252`, while `maxActiveOf r = some cap` enforces `s.active ≤ cap` for `.skip`/`.cancelRunning`/`.queue` (`cap = 1`) and capped `.concurrent` (`cap ≥ 1`). Include `#guard` checks for both uncapped `.concurrent` (`maxConcurrentRuns = none` admitting multiple runs) and capped `.concurrent` (`maxConcurrentRuns = some 2` skipping the 3rd run).

---

## 4. Verification Commands and Completion Criteria

Run in foreground from workspace root (read-only against `formal/.lake`):

1. `cd formal && lake env lean -DwarningAsError=true NokoSpec/Foundation/Cron.lean && lake env lean -DwarningAsError=true NokoSpec/Foundation/Routine.lean` -> exits `0` with zero warnings and zero errors.
2. `! grep -rnE '\b(sorry|admit)\b|^\s*axiom\b|implemented_by' formal/NokoSpec/Foundation/Cron.lean formal/NokoSpec/Foundation/Routine.lean` -> exits `0` (zero matches).

### Completion Criteria

- [x] `formal/NokoSpec/Foundation/Cron.lean` implements `Schedule`, `ZoneProjection`, `Cutoff`, `previousOccurrence`, and all 6 required theorem groups (including UTC vs Tokyo discrimination and integral/fractional cutoffs) + `#guard` checks
- [x] `formal/NokoSpec/Foundation/Routine.lean` implements `resolveOverlap`, `OverlapState` admission/drain, `recordRunCompletion`, and all 5 required theorem groups + `#guard` checks
- [ ] Both files pass `lake env lean -DwarningAsError=true` with zero warnings, zero `sorry`/`admit`, zero custom axioms
- [x] Progress Log below updated by the implementing worker

---

## 5. Progress Log

### Session: 2026-11-28 (Cron and Routine implementation)
**Tasks Completed**: Implemented both Lean modules, their specified proofs, and executable guards. Both compile with the plan’s warning-as-error command.
**Blocker**: The exact forbidden-construct grep matches the required `admit` function identifier and exits 1. Amend the verification command to distinguish the Lean tactic from this required identifier, then rerun the canonical gate.

### Session: 2026-11-28 (Issue-resolution implementation admission)
**Tasks Completed**: Confirmed issue-resolution dispatch and reviewed the assigned design and reference overlap behavior.
**Blocker**: The required finite `maxActiveOf : ResolvedOverlap -> Nat` invariant conflicts with uncapped concurrent admission when `maxConcurrentRuns = none` in the reference implementation. An accepted design and plan amendment is needed to reconcile feature parity with the invariant before implementing the model. Cron and Routine implementation and verification remain pending.

### Session: 2026-11-28 (Wave 1 Plan Creation)
**Tasks Completed**: Plan authored for Wave 1 fanout execution incorporating Step 3 W1-DESIGN-07 refinements.

## Amendment 2026-11-28 (blocked-wave-scope-or-contract, round 1)

- **Blocker Resolved**: Wave 1 Step 6 worker blocked because `impl-plans/active/noko-plan-wave-1-dispatch.json` declared `workflowMode: "design-and-implement"` while Step 6's admission gate requires `workflowMode: "issue-resolution"`.
- **Authority & Workflow-Mode Decision**: Authoritative workflow mode is amended to `issue-resolution` for Step 6 execution of `w1-lean-cron-routine` to resolve `noko-plan-wave-1`'s Lean 4 Foundation specification deliverable. The implementing worker is authorized to create `formal/NokoSpec/Foundation/Cron.lean`, create `formal/NokoSpec/Foundation/Routine.lean`, run the plan's read-only Lean verification commands, and update this file's Progress Log.
- **Unchanged Scope & Guardrails**: No extra `writePaths` are required (`sharedPaths` remains empty). The D17/D21 constraint forbidding edits to `src/`, `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `formal/NokoSpec/Common/*`, `formal/NokoSpec/Foundation.lean`, `formal/NokoSpec.lean`, and gated `p0-*.md` Rust plans remains strictly in force.

## Amendment 2026-11-28 (blocked-wave-scope-or-contract, round 2)

- **Blocker Resolved**: Wave 2/3 Step 6 worker identified that the prior `maxActiveOf : ResolvedOverlap -> Nat` signature forced a finite active cap even when `r.policy = .concurrent` and `r.maxConcurrentRuns = none`, contradicting upstream uncapped concurrent admission in `/Users/taco/gits/tacogips/riela/Sources/RielaCLI/EventCronOverlapDispatcher.swift:244-252` (`D15` feature parity).
- **Authoritative Additive Contract (`maxActiveOf : ResolvedOverlap -> Option Nat`)**: `maxActiveOf` returns `Option Nat`: `some 1` for `.skip`, `.cancelRunning`, and `.queue`, and `r.maxConcurrentRuns` for `.concurrent` (`none` = uncapped concurrency; `some cap` with `cap ≥ 1` = bounded concurrency). `ValidOverlapState r s` is `(match maxActiveOf r with | some cap => s.active ≤ cap | none => True) ∧ s.queued ≤ maxQueuedOf r`, guarded by `ValidResolved r` (`∀ cap, maxActiveOf r = some cap -> cap > 0`, proved by `resolveOverlap_valid`). Under `.concurrent` with `maxConcurrentRuns = none`, `admit` always starts (`admit_concurrent_uncapped_starts`); with `some cap`, `admit` enforces `s.active < cap` (`admit_concurrent_capped_skips_at_cap`). This additive specification is authoritative for Step 6 execution and clarifies the shorthand concurrency-bound prose in `design-docs/specs/design-lean-verification.md:175` without redesign.
- **Unchanged Scope & Guardrails**: No extra `writePaths` are needed; `writePaths` stays `formal/NokoSpec/Foundation/Cron.lean`, `formal/NokoSpec/Foundation/Routine.lean`, and `impl-plans/active/w1-lean-cron-routine.md` (`sharedPaths: []`).

## Related Plans

- **Next**: `w1-lean-foundation-hub.md` (Wave 2)
- **Governs**: `p0-foundation-cron-cliargs.md`
