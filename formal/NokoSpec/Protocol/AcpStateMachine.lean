import NokoSpec.Common.AssocMap
import NokoSpec.Common.ListLemmas
import NokoSpec.Common.Rel

namespace NokoSpec.Protocol.AcpStateMachine
open NokoSpec.Common

inductive NegotiationPhase where
  | uninitialized | initialized (v : Nat) | locked (v : Nat)
  deriving Repr, DecidableEq

def selectVersion (hosted : List Nat) (requested : Nat) : Option Nat :=
  (hosted.filter (· ≤ requested)).max?

theorem select_version_is_highest_compatible (hosted : List Nat) (req v : Nat) :
    (selectVersion hosted req = some v → v ∈ hosted ∧ v ≤ req ∧
      ∀ u ∈ hosted, u ≤ req → u ≤ v) ∧
    (selectVersion hosted req = none ↔ ∀ u ∈ hosted, ¬ u ≤ req) := by
  constructor
  · intro h
    have hmax := List.max?_eq_some_iff.mp h
    have hv : v ∈ hosted ∧ v ≤ req := by simpa using hmax.1
    refine ⟨hv.1, hv.2, ?_⟩
    intro u hu hr
    exact hmax.2 u (by simp [hu, hr])
  · simp [selectVersion, List.max?_eq_none_iff, List.filter_eq_nil_iff]

inductive ServerInput where
  | initialize (requested : Nat) | request | notification
  deriving Repr, DecidableEq
inductive ServerResult where
  | ignored | accepted (v : Nat) | dispatched (v : Nat) | error (code : Int)
  deriving Repr, DecidableEq

def handleServerRequest (hosted : List Nat) (phase : NegotiationPhase)
    (input : ServerInput) : NegotiationPhase × ServerResult :=
  match phase, input with
  | .uninitialized, .notification => (phase, .ignored)
  | .uninitialized, .request => (phase, .error (-32600))
  | .locked _, .initialize _ => (phase, .error (-32600))
  | _, .initialize n =>
    if n > 65535 then (phase, .error (-32602)) else
    match selectVersion hosted n with
    | none => (phase, .error (-32022))
    | some v => (.initialized v, .accepted v)
  | .initialized v, .request => (.locked v, .dispatched v)
  | .locked v, .request => (phase, .dispatched v)
  | _, .notification => (phase, .ignored)

theorem pre_init_rejects_non_init_requests (hosted : List Nat) :
    handleServerRequest hosted .uninitialized .request = (.uninitialized, .error (-32600)) := rfl

theorem pre_init_ignores_notifications (hosted : List Nat) :
    handleServerRequest hosted .uninitialized .notification = (.uninitialized, .ignored) := rfl

theorem post_lock_rejects_repeat_init (hosted : List Nat) (v n : Nat) :
    handleServerRequest hosted (.locked v) (.initialize n) = (.locked v, .error (-32600)) := rfl

structure ConnState where
  nextId : Nat
  pending : List Nat
  inFlight : AssocMap.Map Nat Bool
  closed : Bool
  deriving Repr

def allocId (s : ConnState) : Nat × ConnState :=
  (s.nextId, { s with nextId := s.nextId + 1, pending := s.pending ++ [s.nextId] })

def cancelInFlight (s : ConnState) (id : Nat) : ConnState :=
  match AssocMap.lookup id s.inFlight with
  | none => s
  | some _ => { s with inFlight := AssocMap.insert id true s.inFlight }

def emitOnce (s : ConnState) (id : Nat) (response : Int) : ConnState × List Int :=
  match AssocMap.lookup id s.inFlight with
  | none => (s, [])
  | some _ => ({ s with inFlight := AssocMap.erase id s.inFlight }, [response])

theorem unique_outgoing_ids (s : ConnState) :
    (allocId s).1 < (allocId (allocId s).2).1 := by simp [allocId]

theorem at_most_once_response (s : ConnState) (id : Nat) (response next : Int)
    (existsFlight : (AssocMap.lookup id s.inFlight).isSome) :
    (emitOnce (emitOnce s id response).1 id next).2 = [] ∧
    (emitOnce (cancelInFlight (emitOnce s id response).1 id) id next).2 = [] := by
  cases h : AssocMap.lookup id s.inFlight with
  | none => simp [h] at existsFlight
  | some value => simp [emitOnce, cancelInFlight, h, AssocMap.lookup_erase_same]

inductive V2SessionState where
  | idle | running | closed | deleted
  deriving Repr, DecidableEq
inductive V2PromptRaceOutcome where
  | inserted (msgId : Nat) | cancelled
  deriving Repr, DecidableEq
structure Session where
  phase : V2SessionState
  heldPrompts : List (String × Nat)
  interruptRequested : Bool
  inserted : List Nat
  idempotency : AssocMap.Map String Nat
  nextId : Nat
  deriving Repr

inductive SubmitResult where
  | held (id : Nat) | settled (outcome : V2PromptRaceOutcome) | rejected
  deriving Repr, DecidableEq

def submitPrompt (s : Session) (key : String) : Session × SubmitResult :=
  match AssocMap.lookup key s.idempotency with
  | some id => (s, .settled (.inserted id))
  | none => if let some id := AssocMap.lookup key s.heldPrompts then (s, .held id) else match s.phase with
    | .running => ({ s with heldPrompts := s.heldPrompts ++ [(key, s.nextId)], nextId := s.nextId + 1 }, .held s.nextId)
    | .idle => if s.heldPrompts.isEmpty then
        ({ s with phase := .running, inserted := s.inserted ++ [s.nextId], idempotency := AssocMap.insert key s.nextId s.idempotency, nextId := s.nextId + 1 },
          .settled (.inserted s.nextId))
      else ({ s with heldPrompts := s.heldPrompts ++ [(key, s.nextId)], nextId := s.nextId + 1 }, .held s.nextId)
    | .closed | .deleted => (s, .rejected)

def cancelBeforeInsert (s : Session) (id : Nat) : Session × List Int :=
  if id ∈ s.heldPrompts.map Prod.snd then
    ({ s with heldPrompts := s.heldPrompts.filter (fun entry => entry.2 != id) }, [-32800]) else (s, [])

def cancelAfterInsert (s : Session) (settled : V2PromptRaceOutcome) : Session × V2PromptRaceOutcome :=
  (s, settled)

def handleSessionCancel (s : Session) : Session × List Int :=
  ({ s with heldPrompts := [], interruptRequested := s.interruptRequested || s.phase == .running },
    s.heldPrompts.map (fun _ => -32800))

def dequeueAtIdle (s : Session) : Session × Option Nat :=
  match s.phase, s.heldPrompts with
  | .idle, (key, id) :: rest => ({ s with phase := .running, heldPrompts := rest, inserted := s.inserted ++ [id], idempotency := AssocMap.insert key id s.idempotency }, some id)
  | _, _ => (s, none)

theorem cancel_before_insertion_yields_cancelled_no_insert (s : Session) (id : Nat)
    (held : id ∈ s.heldPrompts.map Prod.snd) (notInserted : id ∉ s.inserted) :
    id ∉ (cancelBeforeInsert s id).1.inserted ∧
    (cancelBeforeInsert s id).1.inserted = s.inserted ∧
    (cancelBeforeInsert s id).2 = [-32800] ∧
    (cancelBeforeInsert (cancelBeforeInsert s id).1 id).2 = [] := by
  simp [cancelBeforeInsert, held, notInserted]

theorem cancel_after_insertion_yields_original_message_id_once
    (before after : Session) (key : String) (conn : ConnState) (rpcId messageId : Nat)
    (submitted : submitPrompt before key = (after, .settled (.inserted messageId)))
    (inFlight : (AssocMap.lookup rpcId conn.inFlight).isSome) :
    cancelAfterInsert (submitPrompt before key).1 (.inserted messageId) =
      (after, .inserted messageId) ∧
    (emitOnce conn rpcId (Int.ofNat messageId)).2 = [Int.ofNat messageId] ∧
    (emitOnce (cancelInFlight (emitOnce conn rpcId (Int.ofNat messageId)).1 rpcId)
      rpcId (Int.ofNat messageId)).2 = [] := by
  cases h : AssocMap.lookup rpcId conn.inFlight with
  | none => simp [h] at inFlight
  | some value => simp [submitted, cancelAfterInsert, emitOnce, cancelInFlight, h, AssocMap.lookup_erase_same]

/-- Cancellation after a held prompt is committed can signal its handler but cannot
replace its result, including when the signal arrives before the first write. -/
theorem dequeued_cancel_before_emission_preserves_message_id
    (s : Session) (key : String) (messageId rpcId : Nat) (rest : List (String × Nat))
    (conn : ConnState) (inFlight : (AssocMap.lookup rpcId conn.inFlight).isSome) :
    (dequeueAtIdle { s with phase := .idle, heldPrompts := (key, messageId) :: rest }).2 =
      some messageId ∧
    (emitOnce (cancelInFlight conn rpcId) rpcId (Int.ofNat messageId)).2 =
      [Int.ofNat messageId] ∧
    (emitOnce (emitOnce (cancelInFlight conn rpcId) rpcId (Int.ofNat messageId)).1
      rpcId (Int.ofNat messageId)).2 = [] := by
  cases h : AssocMap.lookup rpcId conn.inFlight with
  | none => simp [h] at inFlight
  | some value => simp [dequeueAtIdle, cancelInFlight, emitOnce, h,
      AssocMap.lookup_insert_same, AssocMap.lookup_erase_same]

theorem v2_idle_boundary_and_fifo_held (s : Session) (key : String) (id : Nat) (rest : List (String × Nat)) :
    dequeueAtIdle { s with phase := .running } = ({ s with phase := .running }, none) ∧
    (dequeueAtIdle { s with phase := .idle, heldPrompts := (key, id) :: rest }).2 = some id ∧
    (handleSessionCancel s).1.heldPrompts = [] ∧
    (handleSessionCancel { s with phase := .running }).1.interruptRequested = true ∧
    (handleSessionCancel s).2 = s.heldPrompts.map (fun _ => -32800) := by
  simp [dequeueAtIdle, handleSessionCancel]

theorem v2_idempotency_no_duplicate_insert (s : Session) (key : String) (id : Nat)
    (h : AssocMap.lookup key s.idempotency = some id) :
    submitPrompt s key = (s, .settled (.inserted id)) := by simp [submitPrompt, h]

theorem held_idempotency_reuses_submission (s : Session) (key : String) (id : Nat)
    (notCommitted : AssocMap.lookup key s.idempotency = none)
    (held : AssocMap.lookup key s.heldPrompts = some id) :
    submitPrompt s key = (s, .held id) := by simp [submitPrompt, notCommitted, held]

structure V2TurnTracker where
  accepted : Bool
  sawActive : Bool
  finalIdle : Option String
  deriving Repr, DecidableEq
inductive TrackerEvent where
  | accepted | active | idle (reason : String) | other
  deriving Repr, DecidableEq

def stepTracker (t : V2TurnTracker) : TrackerEvent → V2TurnTracker
  | .accepted => { t with accepted := true }
  | .active => { t with sawActive := true, finalIdle := none }
  | .idle reason => if t.accepted || t.sawActive then { t with finalIdle := some reason } else t
  | .other => t

def isFinished (t : V2TurnTracker) : Bool := t.accepted && t.finalIdle.isSome

theorem v2_tracker_ignores_stale_idle (t : V2TurnTracker) (reason : String)
    (ha : t.accepted = false) (hs : t.sawActive = false) :
    stepTracker t (.idle reason) = t := by simp [stepTracker, ha, hs]

theorem v2_tracker_finishes_iff_both_halves (t : V2TurnTracker) :
    isFinished t = true ↔ t.accepted = true ∧ t.finalIdle.isSome = true := by simp [isFinished]

inductive ToolCallStatus where
  | pending | inProgress | paused | completed | failed | cancelled
  deriving Repr, DecidableEq

def ToolCallRank : ToolCallStatus → Nat
  | .pending => 0
  | .inProgress | .paused => 1
  | .completed | .failed | .cancelled => 2

def advanceToolCall (old next : ToolCallStatus) : ToolCallStatus :=
  if ToolCallRank old = 2 ∨ ToolCallRank next < ToolCallRank old then old else next

def settleOpenToolCalls (success : Bool) (calls : List ToolCallStatus) : List ToolCallStatus :=
  calls.map fun call => if ToolCallRank call = 2 then call else if success then .completed else .failed

theorem tool_call_status_monotonic (old next : ToolCallStatus) :
    ToolCallRank old ≤ ToolCallRank (advanceToolCall old next) ∧
    (ToolCallRank old = 2 → advanceToolCall old next = old) := by
  simp only [advanceToolCall]
  split <;> simp_all <;> omega

theorem turn_end_settles_all_open (success : Bool) (calls : List ToolCallStatus)
    (call : ToolCallStatus) (h : call ∈ settleOpenToolCalls success calls) :
    ToolCallRank call = 2 := by
  simp only [settleOpenToolCalls, List.mem_map] at h
  obtain ⟨old, _, rfl⟩ := h
  cases old <;> cases success <;> simp_all [ToolCallRank]

structure PermissionCheck where
  offered : List String
  selected : Option String
  isCancelled : Bool
  deriving Repr

def validatePermissionChoice (p : PermissionCheck) : Option String :=
  if p.isCancelled then none else
  match p.selected with
  | none => none
  | some choice => if choice ∈ p.offered then some choice else none

theorem permission_never_selects_unoffered (p : PermissionCheck) (choice : String)
    (h : validatePermissionChoice p = some choice) : choice ∈ p.offered := by
  simp only [validatePermissionChoice] at h
  split at h <;> simp_all
  split at h <;> simp_all
  exact h.2 ▸ h.1

theorem permission_cancelled_always_cancels (p : PermissionCheck) (h : p.isCancelled = true) :
    validatePermissionChoice p = none := by simp [validatePermissionChoice, h]

end NokoSpec.Protocol.AcpStateMachine
