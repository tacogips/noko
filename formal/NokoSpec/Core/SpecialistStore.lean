import NokoSpec.Common.AssocMap
import NokoSpec.Common.ListLemmas
import NokoSpec.Common.Rel

namespace NokoSpec.Core.SpecialistStore

inductive RouteKind where | work | status | cancel deriving DecidableEq, Repr
inductive DecisionKind where | status | claim | clarify | decline deriving DecidableEq, Repr
structure SpecialistDecision where
  specialistId : String
  kind : DecisionKind
  deriving DecidableEq, Repr
inductive RoutingOutcome where
  | status | routingClarification | newWork (owner : String) | needsClarification | unclaimed
  deriving DecidableEq, Repr

def priorityRank (priority : List String) (id : String) : Nat := priority.idxOf id

def betterClaimant (priority : List String) (a b : String) : Bool :=
  decide (priorityRank priority a < priorityRank priority b ∨
    (priorityRank priority a = priorityRank priority b ∧ a < b))

def hasDecision (ds : List SpecialistDecision) (id : String) (kind : DecisionKind) : Bool :=
  ds.any fun d => d.specialistId == id && d.kind == kind

def settle (route : RouteKind) (ds : List SpecialistDecision) (eligible priority : List String) : RoutingOutcome :=
  match route with
  | .status | .cancel => .status
  | .work =>
    let claimants := (eligible.filter fun id => hasDecision ds id .claim).mergeSort
      (fun a b => !betterClaimant priority b a)
    let hasStatus := eligible.any fun id => hasDecision ds id .status
    if hasStatus && !claimants.isEmpty then .routingClarification
    else if hasStatus then .status
    else match claimants with
      | id :: _ => .newWork id
      | [] => if eligible.any (fun id => hasDecision ds id .clarify) then .needsClarification else .unclaimed

theorem settle_status_cancel_always_status (ds el pri) :
    settle .status ds el pri = .status ∧ settle .cancel ds el pri = .status := by
  simp [settle]

theorem settle_perm_invariant (route ds₁ ds₂ el pri) (h : ds₁.Perm ds₂) :
    settle route ds₁ el pri = settle route ds₂ el pri := by
  have hd : ∀ id kind, hasDecision ds₁ id kind = hasDecision ds₂ id kind := by
    intro id kind
    exact h.any_eq
  cases route <;> simp only [settle, hd]

theorem settle_work_status_without_claim (ds : List SpecialistDecision) (eligible priority : List String)
    (hs : eligible.any (fun id => hasDecision ds id .status) = true)
    (hc : (eligible.filter fun id => hasDecision ds id .claim) = []) :
    settle .work ds eligible priority = .status := by
  simp [settle, hs, hc]

structure TaskRow where
  version : Nat
  owner : String
  active : Bool
  deriving DecidableEq, Repr

def mutateTask (expectedVersion : Nat) (row : TaskRow) : Except Unit TaskRow :=
  if expectedVersion = row.version then .ok { row with version := row.version + 1 } else .error ()

theorem optimistic_version_increments_and_stale_fails (row row' : TaskRow) (v : Nat) :
    (mutateTask row.version row = .ok row' → row'.version = row.version + 1) ∧
    (v ≠ row.version → mutateTask v row = .error ()) := by
  constructor
  · simp [mutateTask]; intro h; cases h; rfl
  · intro h; simp [mutateTask, h]

def ownerActiveCount (owner : String) (rows : List TaskRow) : Nat :=
  rows.countP fun r => r.owner == owner && r.active

def assignTask (owner : String) (capacity : Nat) (rows : List TaskRow) : Option (List TaskRow) :=
  if ownerActiveCount owner rows < capacity then
    some ({ version := 0, owner := owner, active := true } :: rows)
  else none

theorem owner_capacity_preserved (owner : String) (capacity : Nat) (rows rows' : List TaskRow)
    (h : assignTask owner capacity rows = some rows') : ownerActiveCount owner rows' ≤ capacity := by
  simp only [assignTask] at h
  split at h
  next hc =>
    cases h
    simp only [ownerActiveCount, List.countP_cons, beq_self_eq_true, Bool.true_and, ite_true]
    simp only [ownerActiveCount] at hc
    omega
  next => contradiction

inductive LaunchPhase where | preflighted | launchAuthorized | monitorBound | nodeStarted
  deriving DecidableEq, Repr

def launchRank : LaunchPhase → Nat
  | .preflighted => 0 | .launchAuthorized => 1 | .monitorBound => 2 | .nodeStarted => 3

def advanceLaunchPhase (cur next : LaunchPhase) : Option LaunchPhase :=
  if launchRank cur < launchRank next then some next else none

theorem launch_phase_strictly_increasing (cur next p : LaunchPhase)
    (h : advanceLaunchPhase cur next = some p) : launchRank cur < launchRank p := by
  simp only [advanceLaunchPhase] at h
  split at h
  next hc => cases h; exact hc
  next => contradiction

inductive DispatchStatus where | prepared | launched | completed | uncertain deriving DecidableEq, Repr

def canRelaunch (s : DispatchStatus) : Bool := s == .prepared

theorem non_prepared_never_relaunched (s : DispatchStatus) (h : s ≠ .prepared) : canRelaunch s = false := by
  cases s <;> simp_all [canRelaunch]

inductive DeliveryStatus where | pending | delivering (gen : Nat) | delivered | uncertain
  deriving DecidableEq, Repr
structure OutboxEvent where
  status : DeliveryStatus
  deriving DecidableEq, Repr

def selectHeadOfLine : List OutboxEvent → Option OutboxEvent
  | [] => none
  | e :: es => match e.status with
    | .delivered => selectHeadOfLine es
    | .pending => some e
    | .delivering _ | .uncertain => none

def completeDelivery (gen : Nat) (st : DeliveryStatus) : DeliveryStatus × Bool :=
  match st with
  | .delivering g => if gen = g then (.delivered, true) else (st, false)
  | _ => (st, false)

def fenceStaleDelivering : DeliveryStatus → DeliveryStatus
  | .delivering _ => .uncertain | s => s

def canAutoRetry : DeliveryStatus → Bool
  | .pending => true | _ => false

theorem hol_blocks_later_while_earlier_undelivered (e : OutboxEvent) (es : List OutboxEvent) (g : Nat) :
    (e.status = .delivering g ∨ e.status = .uncertain) → selectHeadOfLine (e :: es) = none := by
  intro h
  cases e with
  | mk s =>
    simp only at h
    rcases h with h | h <;> subst s <;> rfl

theorem fenced_delivery_at_most_once_and_no_uncertain_retry (g g₁ g₂ : Nat) :
    (completeDelivery g .delivered).2 = false ∧
    (completeDelivery g .uncertain).2 = false ∧
    (g₁ ≠ g₂ → (completeDelivery g₁ (.delivering g₂)).2 = false) ∧
    canAutoRetry .uncertain = false := by
  refine ⟨rfl, rfl, ?_, rfl⟩
  intro h
  simp [completeDelivery, h]

def clampBackoff (secs : Nat) : Nat := min 60 (max 1 secs)

theorem backoff_bounded (secs : Nat) : 1 ≤ clampBackoff secs ∧ clampBackoff secs ≤ 60 := by
  exact ⟨Nat.le_min.mpr ⟨by decide, Nat.le_max_left _ _⟩, Nat.min_le_left _ _⟩

structure ServiceLease where
  holder : String
  generation : Nat
  staleAfter : Nat
  deriving DecidableEq, Repr

def takeoverLease (now : Nat) (newHolder : String) (lease : ServiceLease) : Option ServiceLease :=
  if now > lease.staleAfter then some { lease with holder := newHolder, generation := lease.generation + 1 } else none

def renewLease (gen staleAfter : Nat) (lease : ServiceLease) : ServiceLease :=
  if gen = lease.generation then { lease with staleAfter := staleAfter } else lease

def releaseLease (gen : Nat) (lease : ServiceLease) : Option ServiceLease :=
  if gen = lease.generation then none else some lease

inductive MonitorDecision where | cancel | proceed | reject deriving DecidableEq, Repr

def decideMonitorPoll (isCancelRequested tokenMatches : Bool) : MonitorDecision :=
  if !tokenMatches then .reject else if isCancelRequested then .cancel else .proceed

theorem service_lease_takeover_strict_generation (now : Nat) (h : String) (lease lease' : ServiceLease)
    (ht : takeoverLease now h lease = some lease') :
    now > lease.staleAfter ∧ lease'.generation > lease.generation := by
  simp only [takeoverLease] at ht
  split at ht
  next hc => cases ht; exact ⟨hc, Nat.lt_succ_self _⟩
  next => contradiction

theorem stale_lease_operations_noop (gen staleAfter : Nat) (lease : ServiceLease)
    (h : gen ≠ lease.generation) :
    renewLease gen staleAfter lease = lease ∧ releaseLease gen lease = some lease := by
  simp [renewLease, releaseLease, h]

theorem monitor_token_fence (cancel : Bool) : decideMonitorPoll cancel false = .reject := by
  cases cancel <;> rfl

example : settle .work
    [{ specialistId := "z", kind := .claim }, { specialistId := "a", kind := .claim }]
    ["z", "a"] [] = .newWork "a" := by native_decide

example : settle .work
    [{ specialistId := "z", kind := .claim }, { specialistId := "a", kind := .claim }]
    ["z", "a"] ["z"] = .newWork "z" := by native_decide

example : settle .work
    [{ specialistId := "z", kind := .status }, { specialistId := "a", kind := .claim }]
    ["a"] [] = .newWork "a" := by native_decide

example : settle .work
    [{ specialistId := "a", kind := .status }] ["a"] [] = .status := by native_decide

example : settle .work
    [{ specialistId := "a", kind := .status }, { specialistId := "b", kind := .clarify }]
    ["a", "b"] [] = .status := by native_decide

end NokoSpec.Core.SpecialistStore
