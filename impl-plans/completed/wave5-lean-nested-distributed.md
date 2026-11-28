# Wave 5 Child Plan: Lean 4 Core Specifications for NestedFanout & DistributedLeaseFence

**Plan ID**: `wave5-lean-nested-distributed`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Design References**: `design-docs/specs/design-workflow-runner.md` (§8, §9, §11), `design-docs/specs/decisions.md` (D17, D19, D20, D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author two complete, sorry-free, warning-free Lean 4.36.0 specification and proof modules:
1. `formal/NokoSpec/Core/NestedFanout.lean` (namespace `NokoSpec.Core.NestedFanout`)
2. `formal/NokoSpec/Core/DistributedLeaseFence.lean` (namespace `NokoSpec.Core.DistributedLeaseFence`)

`DistributedLeaseFence.lean` MUST include expected-job completeness in `provesCancellationStopped` (`W5-DES-01`: missing expected job or `Lost` job yields `false`; imported/skipped executions create no expected jobs; complete stopped tree yields `true`) and separated live-lease / post-expiry `AcknowledgeStopped` / persisted `Complete` replay rules.

Both modules MUST be standalone over `NokoSpec.Common.*` (NO cross-`NokoSpec.Core.*` imports) so Wave 1 typechecks cleanly via `lake env lean -DwarningAsError=true`.

### Existing Code Patterns to Imitate (Read-Only)
- `formal/NokoSpec/Common/{AssocMap,ListLemmas,Rel,WriteRetry}.lean`
- Design specs: `design-docs/specs/design-workflow-runner.md` (§8, §9, §11).

### Explicit Non-Goals & Forbidden Changes
- Do NOT edit `formal/NokoSpec/Core.lean`, `formal/NokoSpec.lean`, `formal/lakefile.toml`, `formal/NokoSpec/Common/*`, `design-docs/`, `src/`, `Cargo.toml`, or any sibling file.
- Do NOT run `lake build` in Wave 1 (use `lake env lean -DwarningAsError=true` only).
- Zero `sorry`, zero `admit`, zero vacuous theorems, zero warnings under `-DwarningAsError=true`.
- Write in English with zero emojis. Do NOT run git commands.

---

## Deliverables and Exact Theorem Contracts

### Deliverable 1: `formal/NokoSpec/Core/NestedFanout.lean`
- **Namespace**: `NokoSpec.Core.NestedFanout`
- **Modeled Data & Functions**:
  - `JournalPhase`: `prepared | childTerminal | delivered | recoveryRequired` with numeric precedence `phaseRank` (`0 < 1 < 2 < 3`).
  - `ReservationRecord` (`digest : Nat`, `phase : JournalPhase`, `parentDelivered : Bool`).
  - `reserve (existing : Option ReservationRecord) (incomingDigest : Nat) : Except Unit ReservationRecord` (idempotent on equal digest, `.error ()` on divergence).
  - `advancePhase (cur next : JournalPhase) : Option JournalPhase` (succeeds only when `phaseRank cur ≤ phaseRank next`, rejecting `delivered -> recoveryRequired` once parent delivered, OR strictly enforcing `recoveryRequired` blocks post-fence child execution and cannot overwrite `delivered`).
  - `canRunChildEffect (phase : JournalPhase) : Bool` (`false` whenever `phase = .recoveryRequired ∨ phase = .delivered`).
  - `BranchStatus`: `created | running | suspended | completed | failedMaxSteps | failedOther | cancelled`.
  - `BranchDisposition`: `resumable | terminalCompleted | terminalFailed | activeRunning`.
  - `classifyFanoutBranchState : BranchStatus -> BranchDisposition` (checks `suspended` and `failedMaxSteps` BEFORE generic terminal checks -> `.resumable`).
  - `canSettleLocalBoundary (atJoinStep : Bool) (innerHandoffsDelivered : List Bool) : Bool` (`atJoinStep && innerHandoffsDelivered.all id`).
- **Mandatory Substantive Theorems**:
  1. `phase_advance_monotone`: `advancePhase cur next = some p -> phaseRank cur ≤ phaseRank p`.
  2. `reserve_idempotent_same_digest`: `reserve (some rec) rec.digest = .ok rec`.
  3. `reserve_conflict_on_divergence`: `d ≠ rec.digest -> reserve (some rec) d = .error ()`.
  4. `parent_delivery_at_most_once`: a second `deliverParent` call on a record with `parentDelivered = true` emits zero new parent messages.
  5. `post_fence_excludes_child_effect`: `canRunChildEffect .recoveryRequired = false`.
  6. `resumable_fanout_never_terminalized`: `classifyFanoutBranchState .suspended = .resumable ∧ classifyFanoutBranchState .failedMaxSteps = .resumable`.
  7. `local_boundary_requires_all_inner_handoffs`: `canSettleLocalBoundary atJoin hs = true -> ∀ b ∈ hs, b = true`.

### Deliverable 2: `formal/NokoSpec/Core/DistributedLeaseFence.lean`
- **Namespace**: `NokoSpec.Core.DistributedLeaseFence`
- **Modeled Data & Functions**:
  - `JobStatus`: `queued | leased | succeeded | failed | cancelled | lost`, `isTerminal : JobStatus -> Bool`.
  - `Lease` (`workerId : Nat`, `incarnation : Nat`, `token : Nat`, `expiresAt : Nat`).
  - `CompleteDecision`: `commitNew | idempotentReplay | conflictingResult | staleWorker | staleLease | invalidExports`.
  - `AckStopDecision`: `ackRecorded | idempotentAck | staleWorker | staleLease`.
  - `cancelJob` (`queued` -> `cancelled` with `lease = none`, terminal statuses unchanged).
  - `decideComplete` separating: worker incarnation check (`staleWorker`), lease credential check (`staleLease`), persisted-result idempotency vs. `conflictingResult` (even post-expiry), live non-expired lease requirement for first-time commit, and pre-materialization export-contract check (`invalidExports` if failed/untyped returns non-empty artifacts or successful typed job artifacts mismatch requested exports).
  - `decideAckStopped` checking current worker incarnation (`staleWorker`), rejecting archived jobs (`staleLease`), requiring `status = .cancelled` and matching original lease `(workerId, incarnation, token)` **without** rejecting expired `expiresAt`, idempotent when `stoppedAt.isSome`.
  - `selectForArchiveEligible (job : Job) : Bool` (`false` whenever `job.status = .cancelled ∧ job.lease.isSome ∧ job.stoppedAt.isNone`).
  - Worker capacity guard `canClaim (activeCount capacity : Nat) : Bool := activeCount < capacity`.
  - **Cancellation Stop-Proof (`provesCancellationStopped`, W5-DES-01)**:
    - `ExecutionEntry` (`sessionId execId : Nat`, `imported : Bool`, `skipped : Bool`, `isRemoteStep : Bool`).
    - `expectedJobIds (execs : List ExecutionEntry) : List (Nat × Nat)` filtering strictly `¬ e.imported ∧ ¬ e.skipped ∧ e.isRemoteStep`.
    - `jobProvesStopped (j : Job) : Bool`: `j.status = .succeeded ∨ j.status = .failed ∨ (j.status = .cancelled ∧ (j.lease.isNone ∨ j.stoppedAt.isSome))`.
    - `provesCancellationStopped (expected : List (Nat × Nat)) (ownedJobs : List Job) : Bool`: `(expected.all (fun id => ownedJobs.any (fun j => j.id == id))) && (ownedJobs.all jobProvesStopped)`.
- **Mandatory Substantive Theorems**:
  1. `queued_cancel_requires_no_lease`: cancelling a `.queued` job produces `status = .cancelled` and `lease = none`, satisfying `jobProvesStopped = true`.
  2. `terminal_statuses_absorbing`: no state transition (`cancelJob`, `expireLease`, `ackStopped`, `complete`) transitions a job out of a terminal status (`succeeded | failed | cancelled | lost`).
  3. `stale_incarnation_or_token_rejected`: mismatched worker incarnation returns `.staleWorker` and mismatched lease token returns `.staleLease` in both `decideComplete` and `decideAckStopped` with zero state mutation.
  4. `ack_stopped_allows_post_expiry_matching_lease`: `decideAckStopped` succeeds on an unarchived `.cancelled` job with matching `(workerId, incarnation, token)` regardless of `now > lease.expiresAt`.
  5. `persisted_complete_replay_and_conflict`: when `job.result = some r`, `decideComplete` returns `.idempotentReplay` on `r' = r` and `.conflictingResult` on `r' ≠ r` (even after lease expiry).
  6. `export_contract_checked_before_commit`: a failed/untyped job with non-empty artifacts or a typed job with mismatched exports returns `.invalidExports` (never `.commitNew`).
  7. `worker_active_leases_bounded_by_capacity`: claiming under `canClaim` preserves `activeCount ≤ capacity`.
  8. `unacked_cancelled_excluded_from_archive`: `job.status = .cancelled -> job.lease.isSome -> job.stoppedAt = none -> selectForArchiveEligible job = false`.
  9. `stop_proof_fails_on_missing_expected_job` (W5-DES-01): if `id ∈ expected` and `∀ j ∈ ownedJobs, j.id ≠ id`, then `provesCancellationStopped expected ownedJobs = false`.
  10. `stop_proof_fails_on_lost_job` (W5-DES-01): if `j ∈ ownedJobs` and `j.status = .lost`, then `provesCancellationStopped expected ownedJobs = false`.
  11. `imported_and_skipped_create_no_expected_jobs` (W5-DES-01): if every entry in `execs` has `imported = true ∨ skipped = true`, then `expectedJobIds execs = []`.
  12. `stop_proof_succeeds_on_complete_stopped_tree` (W5-DES-01): if every `id ∈ expected` is in `ownedJobs` and every `j ∈ ownedJobs` has `jobProvesStopped j = true`, then `provesCancellationStopped expected ownedJobs = true`.

---

## Verification Commands and Required Evidence

```bash
cd formal \
  && lake env lean -DwarningAsError=true NokoSpec/Core/NestedFanout.lean \
  && lake env lean -DwarningAsError=true NokoSpec/Core/DistributedLeaseFence.lean \
  && ! grep -rnE '\b(sorry|admit)\b' NokoSpec/Core/NestedFanout.lean NokoSpec/Core/DistributedLeaseFence.lean
```
Expected evidence: exit status `0`, zero warnings/errors, zero `sorry`/`admit`.

---

## Completion Criteria
- [x] `formal/NokoSpec/Core/NestedFanout.lean` authored with all mandatory theorems proved cleanly.
- [x] `formal/NokoSpec/Core/DistributedLeaseFence.lean` authored with all 12 mandatory theorem families (including W5-DES-01 expected-job completeness) proved cleanly.
- [x] Both files pass `lake env lean -DwarningAsError=true` with zero warnings and zero `sorry`/`admit`.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.

### Session: 2026-11-28 (Implementation)
**Tasks Completed**: Authored both standalone models and proved the required nested and distributed theorem families, including expected-job completeness. The prescribed standalone warning-as-error and proof-placeholder checks passed.
**Tasks In Progress**: Formal review and serial downstream wiring remain with later workflow steps.
**Blockers**: None.
