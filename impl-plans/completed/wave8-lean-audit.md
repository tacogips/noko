# Wave 8 Child Plan: Lean 4 Audit Specification (`TraceabilityCompleteness.lean`)

**Plan ID**: `wave8-lean-audit`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Depends On**: None
**Design References**: `design-docs/specs/design-verification-cutover.md` (§5.1, §6.1, §6.2), `design-docs/specs/decisions.md` (D17, D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author one complete, sorry-free, warning-free Lean 4.36.0 formal specification and proof module:
1. `formal/NokoSpec/Audit/TraceabilityCompleteness.lean` (namespace `NokoSpec.Audit.TraceabilityCompleteness`)

This module formalizes the zero-omission, zero-duplicate cutover completeness gate specified in `design-docs/specs/design-verification-cutover.md` §6.1–§6.2, proving that `cutoverReady` enforces unique valid dispositions for every independently derived `req ∈ requiredIds`, unique valid defect dispositions for every independently derived `defId ∈ requiredDefectIds`, zero open blockers, zero pending drift, all formal/archtest/supply-chain gates green, and exact `surfaceMissing` completeness.

### Existing Code Patterns to Imitate (Read-Only)
- `formal/NokoSpec/Common/ListLemmas.lean` (list membership, `List.all`, `List.filter`, `List.any` lemmas).
- `formal/NokoSpec/Core/NodeStallWatchdog.lean` (clean algebraic models, zero `sorry`, zero `admit`, strict `{propext, Classical.choice, Quot.sound}` axioms).
- Spec contract: `design-docs/specs/design-verification-cutover.md` (§6.1 and §6.2 — all 12 mandatory theorems).

### Explicit Non-Goals & Forbidden Changes
- Do NOT edit `formal/NokoSpec/Audit.lean`, `formal/NokoSpec.lean`, `formal/lakefile.toml`, `formal/NokoSpec/Common/*`, `design-docs/`, `src/`, `Cargo.toml`, or any sibling file.
- Do NOT run `lake build` in Wave 1 (use read-only `cd formal && lake env lean -DwarningAsError=true NokoSpec/Audit/TraceabilityCompleteness.lean` only; serial `lake build` runs in Wave 2 `wave8-lean-wiring`).
- Zero `sorry`, zero `admit` (do NOT use `admit` as a tactic OR as a function/constructor name), zero `@[implemented_by]`, zero `@[extern]`, zero `unsafe`, zero custom `axiom`, zero `bv_decide` (strictly `{propext, Classical.choice, Quot.sound}` axioms only).
- Write in English with zero emojis. Do NOT run git commands.

---

## Deliverables and Exact Theorem Contracts

### Deliverable 1: `formal/NokoSpec/Audit/TraceabilityCompleteness.lean`
- **Namespace**: `NokoSpec.Audit.TraceabilityCompleteness`
- **Imports**: Lean core / `Std` (and optionally prebuilt `NokoSpec.Common.ListLemmas` if helpful; no Wave 8 sibling imports).
- **Modeled Data & Pure Functions (`design-verification-cutover.md` §6.1)**:
  - `SourceOrigin := riela | vemna | both`
  - `AuditCategory := subsystem | cliCommand | workflowFeature | officialPlugin | desktopView | upstreamDefect`
  - `Disposition := ported | replaced | remediated | excluded`
  - `ExclusionReason := kaiba | monja | cShim | tauriWailsWebView | deadAppKit | deprecatedAlias | appleStandaloneOnlyD16 | deadGraphqlStub`
  - `TraceRow { id : String, origin : SourceOrigin, category : AuditCategory, disposition : Disposition, exclusionReason : Option ExclusionReason, rustTargets : List String, planRef : Option String, testEvidence : List String, leanSpec : Option String }`
  - `DefectStatus := remediated | waivedByOwner`
  - `DefectRow { id : String, upstreamRef : String, status : DefectStatus, remediationRef : String, verifierRef : String }`
  - `GapSeverity := blocker | major | minor`, `GapStatus := open | fixed | accepted`, `GapRow { id : String, severity : GapSeverity, status : GapStatus }`
  - `DriftStatus := pending | adopted | ignored`, `DriftRow { tree : String, status : DriftStatus }`
  - `AuditSnapshot { requiredIds : List String, requiredDefectIds : List String, rows : List TraceRow, defects : List DefectRow, gaps : List GapRow, drifts : List DriftRow, formalClean : Bool, archtestClean : Bool, supplyChainClean : Bool }`
  - Pure decision functions:
    - `validTraceRow (r : TraceRow) : Bool`: non-empty `r.id`, and if `r.disposition = .excluded` then `r.exclusionReason.isSome` else `!r.rustTargets.isEmpty && r.planRef.isSome && !r.testEvidence.isEmpty` (requiring non-empty string inside `planRef` or `r.planRef.isSome` consistently with Theorem 1).
    - `validDefectRow (d : DefectRow) : Bool`: non-empty `d.id`, `d.upstreamRef`, `d.remediationRef`, and `d.verifierRef`.
    - `countRowsFor (rows : List TraceRow) (reqId : String) : Nat := (rows.filter (fun r => r.id == reqId)).length`
    - `noDuplicateRowIds (rows : List TraceRow) : Bool := rows.all (fun r => countRowsFor rows r.id == 1)`
    - `exactlyOneValidRow (rows : List TraceRow) (reqId : String) : Bool := countRowsFor rows reqId == 1 && (rows.filter (fun r => r.id == reqId && validTraceRow r)).length == 1`
    - `allRequiredCovered (requiredIds : List String) (rows : List TraceRow) : Bool := requiredIds.all (exactlyOneValidRow rows)`
    - `countDefectsFor (defects : List DefectRow) (defId : String) : Nat := (defects.filter (fun d => d.id == defId)).length`
    - `noDuplicateDefectIds (defects : List DefectRow) : Bool := defects.all (fun d => countDefectsFor defects d.id == 1)`
    - `exactlyOneValidDefectRow (defects : List DefectRow) (defId : String) : Bool := countDefectsFor defects defId == 1 && (defects.filter (fun d => d.id == defId && validDefectRow d)).length == 1`
    - `allRequiredDefectsCovered (requiredDefectIds : List String) (defects : List DefectRow) : Bool := requiredDefectIds.all (exactlyOneValidDefectRow defects)`
    - `hasOpenBlocker (gaps : List GapRow) : Bool := gaps.any (fun g => g.severity == .blocker && g.status == .open)`
    - `hasPendingDrift (drifts : List DriftRow) : Bool := drifts.any (fun d => d.status == .pending)`
    - `cutoverReady (snap : AuditSnapshot) : Bool`: conjunction of `noDuplicateRowIds snap.rows`, `allRequiredCovered snap.requiredIds snap.rows`, `noDuplicateDefectIds snap.defects`, `allRequiredDefectsCovered snap.requiredDefectIds snap.defects`, `snap.defects.all validDefectRow`, `!hasOpenBlocker snap.gaps`, `!hasPendingDrift snap.drifts`, `snap.formalClean`, `snap.archtestClean`, `snap.supplyChainClean`.
    - `surfaceMissing (upstream got : List String) (rename : String -> String) (excluded : List String) : List String := upstream.filter (fun u => !(excluded.contains u || got.contains (rename u)))`.
- **All 12 Mandatory Substantive Theorems (`design-verification-cutover.md` §6.2)**:
  1. `valid_ported_row_has_targets_plan_and_tests`: `validTraceRow r = true → r.disposition ≠ .excluded → r.rustTargets ≠ [] ∧ r.planRef.isSome = true ∧ r.testEvidence ≠ []`.
  2. `valid_excluded_row_requires_reason`: `validTraceRow r = true → r.disposition = .excluded → r.exclusionReason.isSome = true`.
  3. `cutover_ready_implies_unique_valid_disposition`: `cutoverReady snap = true → ∀ req ∈ snap.requiredIds, countRowsFor snap.rows req = 1 ∧ ∃ r ∈ snap.rows, r.id = req ∧ validTraceRow r = true`.
  4. `missing_required_id_prevents_cutover`: `(∃ req ∈ snap.requiredIds, countRowsFor snap.rows req = 0) → cutoverReady snap = false`.
  5. `duplicate_row_id_prevents_cutover`: `(∃ r ∈ snap.rows, countRowsFor snap.rows r.id ≠ 1) → cutoverReady snap = false`.
  6. `missing_required_defect_prevents_cutover`: `(∃ defId ∈ snap.requiredDefectIds, countDefectsFor snap.defects defId = 0) → cutoverReady snap = false`.
  7. `duplicate_defect_id_prevents_cutover`: `(∃ d ∈ snap.defects, countDefectsFor snap.defects d.id ≠ 1) → cutoverReady snap = false`.
  8. `unresolved_defect_prevents_cutover`: `(∃ d ∈ snap.defects, validDefectRow d = false) → cutoverReady snap = false`.
  9. `open_blocker_prevents_cutover`: `(∃ g ∈ snap.gaps, g.severity = .blocker ∧ g.status = .open) → cutoverReady snap = false`.
  10. `pending_drift_prevents_cutover`: `(∃ d ∈ snap.drifts, d.status = .pending) → cutoverReady snap = false`.
  11. `failed_gate_prevents_cutover`: `(snap.formalClean = false ∨ snap.archtestClean = false ∨ snap.supplyChainClean = false) → cutoverReady snap = false`.
  12. `surface_diff_empty_iff_complete`: `surfaceMissing up got ren excl = [] ↔ ∀ u ∈ up, u ∈ excl ∨ ren u ∈ got`.

### Pitfalls to Avoid
- For Theorem 3 (`cutover_ready_implies_unique_valid_disposition`), derive `∃ r ∈ snap.rows, r.id = req ∧ validTraceRow r = true` from `(rows.filter p).length = 1` via `List.length_pos_iff_exists_mem` and `List.mem_filter` (clean, constructive, zero extra axioms).
- For Theorem 12 (`surface_diff_empty_iff_complete`), use `List.filter_eq_nil_iff` and `List.contains_iff_mem` cleanly.
- Do NOT name any constructor or helper `admit`.

---

## Parallel Execution and Edit Safety Protocol
- Read `design-docs/specs/design-verification-cutover.md` §6 before writing.
- Touch ONLY this plan's declared `writePaths`:
  - `formal/NokoSpec/Audit/TraceabilityCompleteness.lean`
  - `impl-plans/active/wave8-lean-audit.md`
- `sharedPaths`: `[]`, `artifactRoots`: `[]`.

---

## Verification Commands and Required Evidence

```bash
set -euo pipefail
cd formal
lake env lean -DwarningAsError=true NokoSpec/Audit/TraceabilityCompleteness.lean
if grep -rnE '\b(sorry|admit)\b' NokoSpec/Audit/TraceabilityCompleteness.lean; then exit 1; else rc=$?; test "$rc" -eq 1; fi
if rg -n '@\[.*(implemented_by|extern).*\]|^\s*(private\s+)?axiom\b|^\s*unsafe\b|\bbv_decide\b' NokoSpec/Audit/TraceabilityCompleteness.lean; then exit 1; else rc=$?; test "$rc" -eq 1; fi
```
Expected evidence: exit status `0`, zero warnings/errors under `-DwarningAsError=true`, zero `sorry`/`admit`/`@[implemented_by]`/`@[extern]`/`axiom`/`unsafe`/`bv_decide`, and all 12 mandatory theorems proved.

---

## Completion Criteria
- [x] `formal/NokoSpec/Audit/TraceabilityCompleteness.lean` authored with all domain types, decision predicates, and all 12 mandatory theorems proved cleanly.
- [x] Standalone `lake env lean -DwarningAsError=true` and all forbidden-token scans pass with exit status `0`.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.

### Session: 2026-11-28 (Implementation)
**Tasks Completed**: Implemented the domain model, decision predicates, and twelve theorem contracts. Standalone warning-as-error compilation and both prohibited-token scans passed. The twelve theorem axiom reports contain only the permitted three axioms.
**Tasks In Progress**: Formal review and serial Wave 2 wiring are downstream.
**Blockers**: None.
