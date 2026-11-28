# Wave 5 Child Plan: Lean 4 Core Specification for SpecialistStore

**Plan ID**: `wave5-lean-specialist`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Design References**: `design-docs/specs/design-workflow-runner.md` (§10.1, §11), `design-docs/specs/decisions.md` (D17, D19, D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author one complete, sorry-free, warning-free Lean 4.36.0 specification and proof module:
1. `formal/NokoSpec/Core/SpecialistStore.lean` (namespace `NokoSpec.Core.SpecialistStore`)

This module formalizes the pure request router (`settle`) and the relational specialist supervisor store invariants on top of `NokoSpec.Common.{AssocMap, ListLemmas, Rel}`: optimistic concurrency, owner capacity cap, strict launch-phase ordering, head-of-line outbox selection, fenced at-most-once delivery with zero auto-retry of `Uncertain`, backoff clamping to `[1, 60]`, and single-holder service lease takeover.

### Existing Code Patterns to Imitate (Read-Only)
- `formal/NokoSpec/Common/{AssocMap,ListLemmas,Rel,WriteRetry}.lean`
- Design specs: `design-docs/specs/design-workflow-runner.md` (§10.1, §11).

### Explicit Non-Goals & Forbidden Changes
- Do NOT edit `formal/NokoSpec/Core.lean`, `formal/NokoSpec.lean`, `formal/lakefile.toml`, `formal/NokoSpec/Common/*`, `design-docs/`, `src/`, `Cargo.toml`, or any sibling file.
- Import ONLY `NokoSpec.Common.{AssocMap, ListLemmas, Rel}` and Lean stdlib (no cross-`NokoSpec.Core.*` imports).
- Do NOT run `lake build` in Wave 1 (use `lake env lean -DwarningAsError=true` only).
- Zero `sorry`, zero `admit`, zero vacuous theorems, zero warnings under `-DwarningAsError=true`.
- Write in English with zero emojis. Do NOT run git commands.

---

## Deliverables and Exact Theorem Contracts

### Deliverable 1: `formal/NokoSpec/Core/SpecialistStore.lean`
- **Namespace**: `NokoSpec.Core.SpecialistStore`
- **Part 1 — Pure Request Router (`settle`)**:
  - `RouteKind`: `work | status | cancel`.
  - `DecisionKind`: `status | claim | clarify | decline`.
  - `SpecialistDecision` (`specialistId : String`, `kind : DecisionKind`).
  - `RoutingOutcome`: `status | routingClarification | newWork (owner : String) | needsClarification | unclaimed`.
  - `priorityRank (priority : List String) (id : String) : Nat` (index in `priority`, or `priority.length` if unlisted), with total strict order `betterClaimant` (lower `priorityRank`, ties broken lexicographically by `id`).
  - `settle (route : RouteKind) (decisions : List SpecialistDecision) (eligible : List String) (priority : List String) : RoutingOutcome` implementing exact §10.1 rules (`status`/`cancel` routes always return `.status`; ineligible decisions ignored; `status` + `claim` -> `.routingClarification`; `status` without `claim` -> `.status` even with `clarify`; claimants -> `.newWork (bestClaimant)`; else `.needsClarification` if any `clarify`, else `.unclaimed`).
- **Part 2 — Relational Store Invariants**:
  - **Optimistic Concurrency**: `TaskRow` (`version : Nat`, `owner : String`, `active : Bool`), `mutateTask (expectedVersion : Nat) (row : TaskRow) : Except Unit TaskRow` (fails with `.error ()` on `expectedVersion ≠ row.version`, increments `version` by `1` on success).
  - **Owner Capacity Cap**: `assignTask` checks `ownerActiveCount owner rows < capacity` before adding an active task.
  - **Launch Phase Fencing**: `LaunchPhase`: `preflighted | launchAuthorized | monitorBound | nodeStarted` with rank `0..3`; `advanceLaunchPhase` permits strictly increasing transitions only; `canRelaunch (dispatchStatus : DispatchStatus) : Bool` (`true` iff `.prepared`).
  - **Head-of-Line Outbox & Fenced Delivery**:
    - `DeliveryStatus`: `pending | delivering (gen : Nat) | delivered | uncertain`.
    - `selectHeadOfLine (events : List OutboxEvent) : Option OutboxEvent` returning the first undelivered event ONLY if it is `.pending` (blocks later events whenever an earlier event is undelivered or `.delivering`/`.uncertain`).
    - `completeDelivery (gen : Nat) (st : DeliveryStatus) : DeliveryStatus × Bool` returning `(delivered, true)` ONLY when `st = .delivering gen` (fencing stale generations and ensuring transition to `.delivered` happens at most once).
    - `fenceStaleDelivering` transitions `.delivering _` -> `.uncertain`; `canAutoRetry (st : DeliveryStatus) : Bool` returns `false` on `.uncertain` and `.delivered`.
    - `clampBackoff (secs : Nat) : Nat := min 60 (max 1 secs)`.
  - **Service Lease & Monitor Control**:
    - `ServiceLease` (`holder : String`, `generation : Nat`, `staleAfter : Nat`), `takeoverLease (now : Nat) (newHolder : String) (lease : ServiceLease)` succeeds ONLY when `now > lease.staleAfter` and yields `generation := lease.generation + 1`; `renewLease` / `releaseLease` are no-ops when `gen ≠ lease.generation`.
    - `decideMonitorPoll (isCancelRequested tokenMatches : Bool)` returns `.cancel` iff `isCancelRequested ∧ tokenMatches` and `.reject` with zero mutation when `tokenMatches = false`.
- **Mandatory Substantive Theorems**:
  1. `settle_status_cancel_always_status`: `settle .status ds el pri = .status ∧ settle .cancel ds el pri = .status`.
  2. `settle_perm_invariant` (Order-Independence): for any `ds₁.Perm ds₂`, `settle route ds₁ el pri = settle route ds₂ el pri`.
  3. `optimistic_version_increments_and_stale_fails`: `mutateTask row.version row = .ok row' -> row'.version = row.version + 1`, and `v ≠ row.version -> mutateTask v row = .error ()`.
  4. `owner_capacity_preserved`: adding an active task under `ownerActiveCount owner rows < capacity` preserves `ownerActiveCount owner rows' ≤ capacity`.
  5. `launch_phase_strictly_increasing`: `advanceLaunchPhase cur next = some p -> launchRank cur < launchRank p`.
  6. `non_prepared_never_relaunched`: `status ≠ .prepared -> canRelaunch status = false`.
  7. `hol_blocks_later_while_earlier_undelivered`: if the head event of `(task, dest)` is `.delivering _` or `.uncertain`, `selectHeadOfLine` returns `none`.
  8. `fenced_delivery_at_most_once_and_no_uncertain_retry`: `(completeDelivery g .delivered).2 = false`, `(completeDelivery g .uncertain).2 = false`, `g₁ ≠ g₂ -> (completeDelivery g₁ (.delivering g₂)).2 = false`, and `canAutoRetry .uncertain = false`.
  9. `backoff_bounded`: `1 ≤ clampBackoff secs ∧ clampBackoff secs ≤ 60`.
  10. `service_lease_takeover_strict_generation`: `takeoverLease now h lease = some lease' -> now > lease.staleAfter ∧ lease'.generation > lease.generation`.

---

## Verification Commands and Required Evidence

```bash
cd formal \
  && lake env lean -DwarningAsError=true NokoSpec/Core/SpecialistStore.lean \
  && ! grep -rnE '\b(sorry|admit)\b' NokoSpec/Core/SpecialistStore.lean
```
Expected evidence: exit status `0`, zero warnings/errors, zero `sorry`/`admit`.

---

## Completion Criteria
- [x] `formal/NokoSpec/Core/SpecialistStore.lean` authored with all 10 mandatory theorem families proved cleanly.
- [x] Passes `lake env lean -DwarningAsError=true` with zero warnings and zero `sorry`/`admit`.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.

### Session: 2026-11-28 (Implementation)
**Tasks Completed**: Authored the standalone router and specialist store model, all ten theorem families, lease and monitor fencing lemmas, and concrete routing examples. Standalone warning-as-error and forbidden-token checks passed.
**Tasks In Progress**: Independent review and downstream module wiring.
**Blockers**: None.

### Session: 2026-11-28 (W5-SPEC-01 Revision)
**Tasks Completed**: Corrected work-route status settlement, proved status without claim independently of clarification, and added status-only and status-plus-clarify examples. Standalone Lean and axiom verification are recorded in the plan-local revision logs.
**Tasks In Progress**: Independent re-review, integration-owned design prose reconciliation, and downstream module wiring.
**Blockers**: None.
