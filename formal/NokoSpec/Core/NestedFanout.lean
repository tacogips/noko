import NokoSpec.Common.ListLemmas

namespace NokoSpec.Core.NestedFanout

inductive JournalPhase where
  | prepared | childTerminal | delivered | recoveryRequired
  deriving DecidableEq, Repr

def phaseRank : JournalPhase → Nat
  | .prepared => 0 | .childTerminal => 1 | .delivered => 2 | .recoveryRequired => 3

structure ReservationRecord where
  digest : Nat
  phase : JournalPhase
  parentDelivered : Bool
  deriving DecidableEq, Repr

def reserve (existing : Option ReservationRecord) (incomingDigest : Nat) : Except Unit ReservationRecord :=
  match existing with
  | none => .ok ⟨incomingDigest, .prepared, false⟩
  | some rec => if incomingDigest = rec.digest then .ok rec else .error ()

def advancePhase (cur next : JournalPhase) : Option JournalPhase :=
  if phaseRank cur ≤ phaseRank next ∧ ¬ (cur = .delivered ∧ next = .recoveryRequired)
  then some next else none

def canRunChildEffect (phase : JournalPhase) : Bool :=
  phase != .recoveryRequired && phase != .delivered

def deliverParent (rec : ReservationRecord) : ReservationRecord × Nat :=
  if rec.parentDelivered then (rec, 0) else ({ rec with parentDelivered := true }, 1)

inductive BranchStatus where
  | created | running | suspended | completed | failedMaxSteps | failedOther | cancelled | skipped
  deriving DecidableEq, Repr
inductive BranchDisposition where
  | resumable | terminalCompleted | terminalFailed | activeRunning
  deriving DecidableEq, Repr

def classifyFanoutBranchState : BranchStatus → BranchDisposition
  | .suspended | .failedMaxSteps => .resumable
  | .completed => .terminalCompleted
  | .failedOther | .cancelled | .skipped => .terminalFailed
  | .created | .running => .activeRunning

def canSettleLocalBoundary (atJoinStep : Bool) (innerHandoffsDelivered : List Bool) : Bool :=
  atJoinStep && innerHandoffsDelivered.all id

theorem phase_advance_monotone (cur next p : JournalPhase)
    (h : advancePhase cur next = some p) : phaseRank cur ≤ phaseRank p := by
  unfold advancePhase at h
  split at h <;> simp_all

theorem reserve_idempotent_same_digest (rec : ReservationRecord) :
    reserve (some rec) rec.digest = .ok rec := by simp [reserve]

theorem reserve_conflict_on_divergence (rec : ReservationRecord) (d : Nat)
    (h : d ≠ rec.digest) : reserve (some rec) d = .error () := by simp [reserve, h]

/-- External dispatch can proceed only if reservation accepts the resolved callee digest. -/
def externalBranchCallee (pin : ReservationRecord) (resolvedDigest : Nat) : Option Nat :=
  match reserve (some pin) resolvedDigest with
  | .ok rec => some rec.digest
  | .error _ => none

theorem external_branch_uses_pinned_callee (pin : ReservationRecord) (resolvedDigest used : Nat)
    (h : externalBranchCallee pin resolvedDigest = some used) :
    used = pin.digest ∧ resolvedDigest = pin.digest := by
  by_cases eq : resolvedDigest = pin.digest
  · simp [externalBranchCallee, reserve, eq] at h
    exact ⟨h.symm, eq⟩
  · simp [externalBranchCallee, reserve, eq] at h

#print axioms external_branch_uses_pinned_callee

theorem parent_delivery_at_most_once (rec : ReservationRecord) (h : rec.parentDelivered = true) :
    (deliverParent rec).2 = 0 := by simp [deliverParent, h]

theorem repeated_delivery_emits_no_second_message (rec : ReservationRecord) :
    (deliverParent (deliverParent rec).1).2 = 0 := by
  cases h : rec.parentDelivered <;> simp [deliverParent, h]

theorem delivered_cannot_be_fenced : advancePhase .delivered .recoveryRequired = none := by rfl

theorem post_fence_excludes_child_effect : canRunChildEffect .recoveryRequired = false := by rfl

theorem resumable_fanout_never_terminalized :
    classifyFanoutBranchState .suspended = .resumable ∧
    classifyFanoutBranchState .failedMaxSteps = .resumable := by exact ⟨rfl, rfl⟩

theorem local_boundary_requires_all_inner_handoffs (atJoin : Bool) (hs : List Bool)
    (h : canSettleLocalBoundary atJoin hs = true) : ∀ b ∈ hs, b = true := by
  simp [canSettleLocalBoundary, List.all_eq_true] at h
  intro b hb
  cases b <;> simp_all


inductive FanoutPolicy where
  | failFast | collectAll | collectPartial
  deriving DecidableEq, Repr

structure BranchOutcome where
  index : Nat
  status : BranchStatus
  deriving DecidableEq, Repr

def isCompleted (outcome : BranchOutcome) : Bool :=
  classifyFanoutBranchState outcome.status == .terminalCompleted

def isFailure (outcome : BranchOutcome) : Bool :=
  classifyFanoutBranchState outcome.status == .terminalFailed

def isPending (outcome : BranchOutcome) : Bool :=
  let disposition := classifyFanoutBranchState outcome.status
  disposition == .resumable || disposition == .activeRunning

inductive JoinDecision where
  | pending
  | succeeded (completed failedBranches : List BranchOutcome)
  | failed (completed failedBranches : List BranchOutcome)
  deriving DecidableEq, Repr

/-- The scheduler supplies the outcomes in their input order. Pending work short-circuits. -/
def settle (policy : FanoutPolicy) (outcomes : List BranchOutcome) : JoinDecision :=
  if outcomes.any isPending then .pending else
    let completed := outcomes.filter isCompleted
    let failures := outcomes.filter isFailure
    let failed := match policy with
      | .failFast | .collectAll => !failures.isEmpty
      | .collectPartial => completed.isEmpty
    if failed then .failed completed failures else .succeeded completed failures

/-- Starting is a scheduler transition, guarded by observed terminal failures.
In the runner this transition corresponds to acquiring a concurrency permit before
polling the branch future; constructing a future does not start branch work. -/
def mayStart (policy : FanoutPolicy) (observed : List BranchOutcome) : Bool :=
  policy != .failFast || !(observed.any isFailure)

def schedulerStep (policy : FanoutPolicy) (observed : List BranchOutcome)
    (starts : Nat) : Nat :=
  if mayStart policy observed then starts + 1 else starts

theorem fail_fast_no_new_branch_after_failure (observed : List BranchOutcome) (starts : Nat)
    (h : observed.any isFailure = true) :
    schedulerStep .failFast observed starts = starts := by
  simp [schedulerStep, mayStart, h]

theorem collect_partial_join_contains_only_completed (outcomes completed failures : List BranchOutcome)
    (outcome : BranchOutcome)
    (h : settle .collectPartial outcomes = .succeeded completed failures)
    (member : outcome ∈ completed) :
    classifyFanoutBranchState outcome.status = .terminalCompleted := by
  unfold settle at h
  split at h <;> simp_all
  split at h <;> simp_all
  rw [← h.1] at member
  simpa [isCompleted] using (List.mem_filter.mp member).2

theorem resumable_branch_never_counted_as_failure (outcome : BranchOutcome)
    (h : classifyFanoutBranchState outcome.status = .resumable) :
    isFailure outcome = false := by
  simp [isFailure, h]

/-- Canonical traversal removes completion notification order before settlement. -/
def inputOrderedOutcomes (input completionOrder : List BranchOutcome) : List BranchOutcome :=
  input.filter (fun outcome => completionOrder.contains outcome)

theorem result_order_input_independent_of_completion (policy : FanoutPolicy)
    (input first second : List BranchOutcome) (h : first.Perm second) :
    settle policy (inputOrderedOutcomes input first) =
      settle policy (inputOrderedOutcomes input second) := by
  congr 1
  unfold inputOrderedOutcomes
  apply List.filter_congr
  intro outcome _
  exact h.contains_eq

/-- Item branches are indexed in source-array order. -/
def itemBranches {α : Type} (items : List α) : List (Nat × α) :=
  (List.range items.length).zip items

/-- A wave contains exactly the branches whose dependencies have completed. -/
def dependencyWave (branches completed : List Nat) (dependencies : Nat → List Nat) : List Nat :=
  branches.filter (fun branch => (dependencies branch).all completed.contains)

theorem items_branch_count_matches_array {α : Type} (items : List α) :
    (itemBranches items).length = items.length := by
  simp [itemBranches]

theorem dependency_wave_respects_order (branches completed : List Nat)
    (dependencies : Nat → List Nat) (branch dependency : Nat)
    (selected : branch ∈ dependencyWave branches completed dependencies)
    (required : dependency ∈ dependencies branch) : dependency ∈ completed := by
  have ready := (List.mem_filter.mp selected).2
  have contained := (List.all_eq_true.mp ready) dependency required
  simpa using contained

inductive ReceiptStatus where
  | completed | failed | cancelled | skipped
  deriving DecidableEq, Repr

structure PinnedBranch where
  id : Nat
  deps : List Nat
  deriving DecidableEq, Repr

def receiptFailure (receipt : Option ReceiptStatus) : Bool :=
  match receipt with
  | some .failed | some .cancelled | some .skipped => true
  | _ => false

def ready (graph : List PinnedBranch) (receipts : Nat → Option ReceiptStatus) : List Nat :=
  (graph.filter (fun b => (receipts b.id == none) &&
    b.deps.all (fun d => receipts d == some .completed))).map PinnedBranch.id

def blocked (policy : FanoutPolicy) (graph : List PinnedBranch)
    (receipts : Nat → Option ReceiptStatus) : List Nat :=
  (graph.filter (fun b => (receipts b.id == none) &&
    ((policy == .failFast && graph.any (fun x => receiptFailure (receipts x.id))) ||
      b.deps.any (fun d => receiptFailure (receipts d))))).map PinnedBranch.id

structure WavePin where
  fenced : Bool
  pinned : Bool
  deriving DecidableEq, Repr

def waveEligible (ws : List WavePin) : Bool := ws.all (fun w => !w.fenced && w.pinned)

def effectiveBudget (max epoch : Nat) : Nat := max * (epoch + 1)

theorem items_branch_ids_distinct (n : Nat) : (List.range n).Nodup := by
  exact List.nodup_range
#print axioms items_branch_ids_distinct

theorem ready_requires_completed_deps (graph : List PinnedBranch)
    (receipts : Nat → Option ReceiptStatus) (id : Nat) (h : id ∈ ready graph receipts) :
    ∃ b ∈ graph, b.id = id ∧ ∀ d ∈ b.deps, receipts d = some .completed := by
  simp [ready] at h
  rcases h with ⟨b, ⟨hb, _, hd⟩, hi⟩
  exact ⟨b, hb, hi, hd⟩
#print axioms ready_requires_completed_deps

theorem ready_is_receipt_determined (graph : List PinnedBranch)
    (first second : Nat → Option ReceiptStatus) (h : first = second) :
    ready graph first = ready graph second := by rw [h]
#print axioms ready_is_receipt_determined

theorem dependents_of_failed_never_ready (graph : List PinnedBranch) (b : PinnedBranch)
    (receipts : Nat → Option ReceiptStatus) (d : Nat) (hd : d ∈ b.deps)
    (unique : ∀ x ∈ graph, x.id = b.id → x = b)
    (hf : receiptFailure (receipts d) = true) : b.id ∉ ready graph receipts := by
  intro h
  obtain ⟨x, hx, hi, hc⟩ := ready_requires_completed_deps graph receipts b.id h
  have eq := unique x hx hi
  subst x
  have completed := hc d hd
  simp [completed, receiptFailure] at hf
#print axioms dependents_of_failed_never_ready

theorem skipped_only_when_blocked (policy : FanoutPolicy) (graph : List PinnedBranch)
    (receipts : Nat → Option ReceiptStatus) (id : Nat) (h : id ∈ blocked policy graph receipts) :
    ∃ b ∈ graph, b.id = id ∧
      ((policy = .failFast ∧ ∃ x ∈ graph, receiptFailure (receipts x.id) = true) ∨
        ∃ d ∈ b.deps, receiptFailure (receipts d) = true) := by
  simp [blocked, List.any_eq_true] at h
  rcases h with ⟨b, ⟨hb, _, hf⟩, rfl⟩
  exact ⟨b, hb, rfl, hf⟩
#print axioms skipped_only_when_blocked

theorem fail_fast_blocks_all_after_failure (graph : List PinnedBranch)
    (receipts : Nat → Option ReceiptStatus) (b x : PinnedBranch)
    (hb : b ∈ graph) (hx : x ∈ graph) (unreceipted : receipts b.id = none)
    (failure : receiptFailure (receipts x.id) = true) : b.id ∈ blocked .failFast graph receipts := by
  simp only [blocked, List.mem_map, List.mem_filter, Bool.and_eq_true, beq_iff_eq,
    Bool.or_eq_true, List.any_eq_true, true_and]
  exact ⟨b, ⟨hb, unreceipted, Or.inl ⟨x, hx, failure⟩⟩, rfl⟩
#print axioms fail_fast_blocks_all_after_failure

theorem wave_barrier_all_or_nothing (ws : List WavePin) :
    (waveEligible ws = true → ∀ w ∈ ws, w.fenced = false ∧ w.pinned = true) ∧
    ((∃ w ∈ ws, w.fenced = true) → waveEligible ws = false) := by
  constructor
  · intro h w hw
    have hw' := (List.all_eq_true.mp h) w hw
    simpa using hw'
  · rintro ⟨w, hw, fenced⟩
    cases h : waveEligible ws with
    | false => rfl
    | true =>
      have hw' := (List.all_eq_true.mp h) w hw
      simp [fenced] at hw'
#print axioms wave_barrier_all_or_nothing

theorem effective_budget_strictly_increases (max e : Nat) (h : max > 0) :
    effectiveBudget max e < effectiveBudget max (e + 1) := by
  simp [effectiveBudget, Nat.mul_add]
  omega
#print axioms effective_budget_strictly_increases

theorem collect_policies_pending_blocks_join (policy : FanoutPolicy) (outcomes : List BranchOutcome)
    (_hpolicy : policy = .collectAll ∨ policy = .collectPartial)
    (outcome : BranchOutcome) (member : outcome ∈ outcomes) (pending : isPending outcome = true) :
    settle policy outcomes = .pending := by
  have h : outcomes.any isPending = true := List.any_eq_true.mpr ⟨outcome, member, pending⟩
  simp [settle, h]
#print axioms collect_policies_pending_blocks_join

#print axioms items_branch_count_matches_array
#print axioms dependency_wave_respects_order

#print axioms fail_fast_no_new_branch_after_failure
#print axioms collect_partial_join_contains_only_completed
#print axioms resumable_branch_never_counted_as_failure
#print axioms result_order_input_independent_of_completion

structure CalleePin where
  digest : Nat
  authority : Nat
  deriving DecidableEq

def admitExternal (resolved : Option CalleePin) (supported readOnlyOk timeoutOk : Bool) :
    Option CalleePin :=
  if supported && readOnlyOk && timeoutOk then resolved else none

def externalEffects (branches : Nat) (a : Option CalleePin) : Nat :=
  match a with
  | some _ => branches
  | none => 0

theorem external_unknown_callee_no_effects (n : Nat) (resolved : Option CalleePin)
    (s o t : Bool) (h : resolved = none) :
    externalEffects n (admitExternal resolved s o t) = 0 := by
  subst resolved
  simp [admitExternal, externalEffects]
#print axioms external_unknown_callee_no_effects

theorem external_unsupported_callee_no_effects (n : Nat) (resolved : Option CalleePin)
    (s o t : Bool) (h : s = false ∨ o = false ∨ t = false) :
    externalEffects n (admitExternal resolved s o t) = 0 := by
  rcases h with h | h | h <;> simp [admitExternal, externalEffects, h]
#print axioms external_unsupported_callee_no_effects

theorem external_admission_precedes_effects (n : Nat) (r : Option CalleePin)
    (s o t : Bool) (h : externalEffects n (admitExternal r s o t) > 0) :
    ∃ p, r = some p ∧ s = true ∧ o = true ∧ t = true := by
  cases r <;> cases s <;> cases o <;> cases t <;>
    simp_all [admitExternal, externalEffects]
#print axioms external_admission_precedes_effects

def resumeExternal (pin : CalleePin) (resolved : Option CalleePin)
    (ws : List WavePin) : List WavePin :=
  if resolved = some pin then ws else ws.map (fun w => { w with fenced := true })

theorem external_drift_blocks_whole_wave (pin : CalleePin) (resolved : Option CalleePin)
    (ws : List WavePin) (drift : resolved ≠ some pin) (nonempty : ws ≠ []) :
    waveEligible (resumeExternal pin resolved ws) = false := by
  cases ws with
  | nil => contradiction
  | cons w rest => simp [resumeExternal, drift, waveEligible]
#print axioms external_drift_blocks_whole_wave

theorem external_matching_pin_preserves_wave (pin : CalleePin) (ws : List WavePin) :
    resumeExternal pin (some pin) ws = ws := by
  simp [resumeExternal]
#print axioms external_matching_pin_preserves_wave

theorem external_child_ids_distinct (key : Nat → Nat → Nat → Nat)
    (hk : ∀ p e a b, key p e a = key p e b → a = b)
    (p e a b : Nat) (distinct : a ≠ b) : key p e a ≠ key p e b := by
  intro h
  exact distinct (hk p e a b h)
#print axioms external_child_ids_distinct

def settleExternal := settle

theorem external_reuses_local_settle (policy : FanoutPolicy) (outcomes : List BranchOutcome) :
    settleExternal policy outcomes = settle policy outcomes := by rfl
#print axioms external_reuses_local_settle

end NokoSpec.Core.NestedFanout
