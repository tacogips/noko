import NokoSpec.Common.ListLemmas

namespace NokoSpec.Core.DistributedLeaseFence

inductive JobStatus where
  | queued | leased | succeeded | failed | cancelled | lost
  deriving DecidableEq, BEq, ReflBEq, LawfulBEq, Repr

def isTerminal : JobStatus → Bool
  | .succeeded | .failed | .cancelled | .lost => true
  | _ => false

structure Lease where
  workerId : Nat
  incarnation : Nat
  token : Nat
  expiresAt : Nat
  deriving DecidableEq, BEq, ReflBEq, LawfulBEq, Repr

structure Job where
  id : Nat × Nat
  status : JobStatus
  lease : Option Lease
  stoppedAt : Option Nat
  result : Option Nat
  archived : Bool
  deriving DecidableEq, Repr

inductive CompleteDecision where
  | commitNew | idempotentReplay | conflictingResult | staleWorker | staleLease | invalidExports
  deriving DecidableEq, Repr
inductive AckStopDecision where
  | ackRecorded | idempotentAck | staleWorker | staleLease
  deriving DecidableEq, Repr

def matchesLease (job : Job) (worker incarnation token : Nat) : Bool :=
  match job.lease with
  | none => false
  | some l => l.workerId == worker && l.incarnation == incarnation && l.token == token

def validExports (success typed : Bool) (artifacts requested : List Nat) : Bool :=
  if success && typed then artifacts == requested else artifacts.isEmpty

def decideComplete (job : Job) (worker currentIncarnation incarnation token now result : Nat)
    (success typed : Bool) (artifacts requested : List Nat) : CompleteDecision :=
  if incarnation != currentIncarnation then .staleWorker
  else if !matchesLease job worker incarnation token then .staleLease
  else match job.result with
    | some old => if result = old then .idempotentReplay else .conflictingResult
    | none =>
      if job.status != .leased || (job.lease.map (fun l => decide (now >= l.expiresAt))).getD true then .staleLease
      else if !validExports success typed artifacts requested then .invalidExports else .commitNew

def decideAckStopped (job : Job) (worker currentIncarnation incarnation token : Nat) : AckStopDecision :=
  if incarnation != currentIncarnation then .staleWorker
  else if job.archived || job.status != .cancelled || !matchesLease job worker incarnation token then .staleLease
  else if job.stoppedAt.isSome then .idempotentAck else .ackRecorded

def cancelJob (job : Job) : Job :=
  if job.status = .queued then { job with status := .cancelled, lease := none }
  else if job.status = .leased then { job with status := .cancelled } else job

def expireLease (job : Job) (now : Nat) : Job :=
  if job.status = .leased && (job.lease.map (fun l => decide (now >= l.expiresAt))).getD false
  then { job with status := .lost } else job

def ackStopped (job : Job) (decision : AckStopDecision) (now : Nat) : Job :=
  if decision = .ackRecorded then { job with stoppedAt := some now } else job

def complete (job : Job) (decision : CompleteDecision) (result : Nat) (success : Bool) : Job :=
  if decision = .commitNew && job.status == .leased then
    { job with status := if success then .succeeded else .failed, result := some result }
  else job

def selectForArchiveEligible (job : Job) : Bool :=
  !(job.status == .cancelled && job.lease.isSome && job.stoppedAt.isNone)

def canClaim (activeCount capacity : Nat) : Bool := activeCount < capacity

structure ExecutionEntry where
  sessionId : Nat
  execId : Nat
  imported : Bool
  skipped : Bool
  isRemoteStep : Bool
  deriving Repr

def expectedJobIds (execs : List ExecutionEntry) : List (Nat × Nat) :=
  (execs.filter fun e => !e.imported && !e.skipped && e.isRemoteStep).map fun e => (e.sessionId, e.execId)

def jobProvesStopped (j : Job) : Bool :=
  j.status == .succeeded || j.status == .failed ||
    (j.status == .cancelled && (j.lease.isNone || j.stoppedAt.isSome))

def provesCancellationStopped (expected : List (Nat × Nat)) (ownedJobs : List Job) : Bool :=
  expected.all (fun id => ownedJobs.any (fun j => j.id == id)) && ownedJobs.all jobProvesStopped

theorem queued_cancel_requires_no_lease (j : Job) (h : j.status = .queued) :
    (cancelJob j).status = .cancelled ∧ (cancelJob j).lease = none ∧
    jobProvesStopped (cancelJob j) = true := by simp [cancelJob, h, jobProvesStopped]

theorem terminal_statuses_absorbing (j : Job) (h : isTerminal j.status = true)
    (now result : Nat) (a : AckStopDecision) (c : CompleteDecision) (success : Bool) :
    (cancelJob j).status = j.status ∧ (expireLease j now).status = j.status ∧
    (ackStopped j a now).status = j.status ∧ (complete j c result success).status = j.status := by
  cases hs : j.status <;> cases a <;> cases c <;> simp_all [isTerminal, cancelJob, expireLease, ackStopped, complete]

theorem stale_incarnation_or_token_rejected (j : Job) (worker current inc token now result : Nat)
    (success typed : Bool) (artifacts requested : List Nat) (hi : inc ≠ current) :
    decideComplete j worker current inc token now result success typed artifacts requested = .staleWorker ∧
    decideAckStopped j worker current inc token = .staleWorker := by
  simp [decideComplete, decideAckStopped, hi]

theorem stale_token_rejected (j : Job) (worker inc token now result : Nat)
    (success typed : Bool) (artifacts requested : List Nat)
    (h : matchesLease j worker inc token = false) :
    decideComplete j worker inc inc token now result success typed artifacts requested = .staleLease ∧
    decideAckStopped j worker inc inc token = .staleLease := by
  simp [decideComplete, decideAckStopped, h]

theorem ack_stopped_allows_post_expiry_matching_lease (j : Job) (worker inc token : Nat)
    (ha : j.archived = false) (hs : j.status = .cancelled)
    (hm : matchesLease j worker inc token = true) (ht : j.stoppedAt = none) :
    decideAckStopped j worker inc inc token = .ackRecorded := by
  simp [decideAckStopped, ha, hs, hm, ht]

theorem persisted_complete_replay_and_conflict (j : Job) (worker inc token now old result : Nat)
    (success typed : Bool) (artifacts requested : List Nat)
    (hm : matchesLease j worker inc token = true) (hr : j.result = some old) :
    decideComplete j worker inc inc token now result success typed artifacts requested =
      (if result = old then .idempotentReplay else .conflictingResult) := by
  simp [decideComplete, hm, hr]

theorem export_contract_checked_before_commit (j : Job) (worker inc token now result : Nat)
    (success typed : Bool) (artifacts requested : List Nat)
    (hm : matchesLease j worker inc token = true) (hr : j.result = none)
    (hs : j.status = .leased) (hl : (j.lease.map (fun l => decide (now >= l.expiresAt))).getD true = false)
    (he : validExports success typed artifacts requested = false) :
    decideComplete j worker inc inc token now result success typed artifacts requested = .invalidExports := by
  simp [decideComplete, hm, hr, hs, hl, he]

theorem invalid_untyped_or_failed_exports (success typed : Bool) (artifacts requested : List Nat)
    (h : success = false ∨ typed = false) (hn : artifacts ≠ []) :
    validExports success typed artifacts requested = false := by
  cases success <;> cases typed <;> simp_all [validExports]

theorem invalid_typed_exports (artifacts requested : List Nat) (h : artifacts ≠ requested) :
    validExports true true artifacts requested = false := by
  simp [validExports, h]

theorem rejected_decisions_do_not_mutate (j : Job) (now result : Nat) (success : Bool) :
    ackStopped j .staleWorker now = j ∧ ackStopped j .staleLease now = j ∧
    complete j .staleWorker result success = j ∧ complete j .staleLease result success = j := by
  simp [ackStopped, complete]

theorem worker_active_leases_bounded_by_capacity (active capacity : Nat)
    (h : canClaim active capacity = true) : active + 1 ≤ capacity := by
  simp [canClaim] at h
  omega

theorem unacked_cancelled_excluded_from_archive (j : Job) (hs : j.status = .cancelled)
    (hl : j.lease.isSome = true) (ht : j.stoppedAt = none) : selectForArchiveEligible j = false := by
  simp [selectForArchiveEligible, hs, hl, ht]

theorem stop_proof_fails_on_missing_expected_job (expected : List (Nat × Nat)) (jobs : List Job)
    (id : Nat × Nat) (hi : id ∈ expected) (hm : ∀ j ∈ jobs, j.id ≠ id) :
    provesCancellationStopped expected jobs = false := by
  simp only [provesCancellationStopped, Bool.and_eq_false_iff, List.all_eq_false]
  left
  refine ⟨id, hi, ?_⟩
  simp only [List.any_eq_false, beq_iff_eq, Bool.not_eq_true]
  exact hm

theorem stop_proof_fails_on_lost_job (expected : List (Nat × Nat)) (jobs : List Job)
    (j : Job) (hj : j ∈ jobs) (hs : j.status = .lost) :
    provesCancellationStopped expected jobs = false := by
  simp only [provesCancellationStopped, Bool.and_eq_false_iff, List.all_eq_false]
  right
  exact ⟨j, hj, by simp [jobProvesStopped, hs]⟩

theorem imported_and_skipped_create_no_expected_jobs (execs : List ExecutionEntry)
    (h : ∀ e ∈ execs, e.imported = true ∨ e.skipped = true) : expectedJobIds execs = [] := by
  simp only [expectedJobIds, List.map_eq_nil_iff, List.filter_eq_nil_iff]
  intro e he
  rcases h e he with hi | hs
  · simp [hi]
  · simp [hs]

theorem stop_proof_succeeds_on_complete_stopped_tree (expected : List (Nat × Nat)) (jobs : List Job)
    (he : ∀ id ∈ expected, ∃ j ∈ jobs, j.id = id)
    (hs : ∀ j ∈ jobs, jobProvesStopped j = true) :
    provesCancellationStopped expected jobs = true := by
  simp only [provesCancellationStopped, Bool.and_eq_true, List.all_eq_true, List.any_eq_true, beq_iff_eq]
  exact ⟨he, hs⟩

end NokoSpec.Core.DistributedLeaseFence
