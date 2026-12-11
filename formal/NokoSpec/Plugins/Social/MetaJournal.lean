import NokoSpec.Plugins.SocialWebApple.SocialTierPolicy

/-! Abstract projection of the Meta mutation journal.  Filesystem errors are
represented by an unchanged projection; callers must still inspect the result. -/
namespace NokoSpec.Plugins.Social.MetaJournal

open NokoSpec.Plugins.SocialWebApple.SocialTierPolicy

abbrev State := MetaJournalState
abbrev Event := JournalEvent
abbrev Verdict := ReconcileVerdict
abbrev transition := applyTransition

structure Journal where
  head : Option String
  entries : List (String × State)
  namespaceId : String
  retired : Bool
  deriving DecidableEq

/-- Prepare refuses duplicate identities in the active namespace. -/
def prepare (j : Journal) (id : String) : Option Journal :=
  if j.retired || j.entries.any (fun e => e.1 == id) then none
  else some { j with entries := j.entries ++ [(id, .prepared)] }

/-- The durable store rejects transitions that do not change the state. -/
def advance (j : Journal) (id : String) (ev : Event) : Option Journal :=
  if j.retired then none else
  match j.entries.find? (fun e => e.1 == id) with
  | none => none
  | some (_, state) =>
    let next := transition state ev
    if next == state then none
    else some { j with entries := j.entries.map (fun e => if e.1 == id then (id, next) else e) }

/-- Retirement is persisted before a fresh namespace is generated. -/
def retireNamespace (j : Journal) : Option Journal :=
  if !j.retired && j.entries.all (fun e => e.2 == .succeeded) then
    some { j with retired := true }
  else none

/-- A second recovery is denied.  The candidate is the newly generated UUID. -/
def recoverRotation (j : Journal) (fresh : String) : Option Journal :=
  if j.retired && j.entries.all (fun e => e.2 == .succeeded) then
    some { j with namespaceId := fresh, retired := false }
  else none

def activeNamespace (j : Journal) : Option String :=
  if j.retired then none else some j.namespaceId

def casHead (j : Journal) (expected : Option String) (next : String) : Option Journal :=
  if j.head = expected ∧ next ≠ "" then some { j with head := some next } else none

/-- A broker recovery intent binds old and new projections to a pending head. -/
structure Pending where
  oldHead : String
  newHead : String
  pendingHead : String
  proposedEntries : List (String × State)
  deriving DecidableEq

/-- A validated pending head authorizes installation only from old or new state.
The actual product additionally checks the digest and serialized intent. -/
def recoverPending (j : Journal) (localHead : String) (p : Pending) : Option Journal :=
  if j.head = some p.pendingHead ∧ (localHead = p.oldHead ∨ localHead = p.newHead) then
    some { j with head := some p.newHead, entries := p.proposedEntries }
  else none

/-- Restarting the durable store between every event does not alter the last
validated state. Invalid transitions are rejected and leave the state intact. -/
def durableReplay (events : List Event) : State :=
  let empty : Journal := ⟨none, [], "active", false⟩
  let initial := (prepare empty "mutation").getD empty
  let afterDuplicate := (prepare initial "mutation").getD initial
  let final := events.foldl (fun j event => (advance j "mutation" event).getD j) afterDuplicate
  match final.entries.find? (fun e => e.1 == "mutation") with
  | some (_, state) => state
  | none => .prepared

/-- Projection at the two atomic rotation writes and after a recovery attempt.
The retired namespace is unavailable until recovery installs a fresh UUID. -/
inductive RotationPhase where
  | before | retired | complete
  deriving DecidableEq

def rotationCheckpoint (phase : RotationPhase) : List String :=
  let initial : Journal := ⟨none, [], "old", false⟩
  let retired := (retireNamespace initial).getD initial
  let complete := (recoverRotation retired "new").getD retired
  let current := match phase with
    | .before => initial
    | .retired => retired
    | .complete => complete
  let before := (activeNamespace current).getD "denied"
  match recoverRotation current "new" with
  | some recovered => [before, (activeNamespace recovered).getD "denied", "recovered"]
  | none => [before, before, "denied"]

theorem succeeded_terminal (event : Event) : transition .succeeded event = .succeeded := by
  exact meta_succeeded_is_terminal event

/-- Once a namespaced mutation succeeds, any further event sequence retains
success. Namespace rotation permits a distinct namespaced record. -/
theorem succeeded_trace_terminal (events : List Event) :
    events.foldl transition .succeeded = .succeeded := by
  induction events with
  | nil => rfl
  | cons event rest ih => simp only [List.foldl_cons, succeeded_terminal, ih]

/-- Count transitions into success, excluding events processed after success. -/
def successEntries : State → List Event → Nat
  | _, [] => 0
  | state, event :: rest =>
    let next := transition state event
    (if state ≠ .succeeded ∧ next = .succeeded then 1 else 0) +
      successEntries next rest

theorem success_entries_after_success (events : List Event) :
    successEntries .succeeded events = 0 := by
  induction events with
  | nil => rfl
  | cons event rest ih => simp [successEntries, succeeded_terminal, ih]

theorem success_entries_at_most_once (state : State) (events : List Event) :
    successEntries state events ≤ 1 := by
  induction events generalizing state with
  | nil => simp [successEntries]
  | cons event rest ih =>
    simp only [successEntries]
    by_cases hs : state = .succeeded
    · subst state; simp [succeeded_terminal, success_entries_after_success]
    · by_cases hn : transition state event = .succeeded
      · simp [hs, hn, success_entries_after_success]
      · simpa [hs, hn] using ih (transition state event)

/-- The success entry count holds for arbitrary event traces; a succeeded
record remains terminal on replay. -/
theorem no_double_apply (state : State) (events : List Event) :
    successEntries state events ≤ 1 ∧ events.foldl transition .succeeded = .succeeded :=
  ⟨success_entries_at_most_once state events, succeeded_trace_terminal events⟩

theorem begin_send_rejects_dispatched_or_succeeded (j : Journal) (id : String)
    (state : State) (hfind : j.entries.find? (fun e => e.1 == id) = some (id, state))
    (hstate : state = .inFlight ∨ state = .succeeded) :
    advance j id .beginSend = none := by
  rcases hstate with h | h <;> subst state <;>
    simp [advance, hfind, transition, applyTransition] <;> (intro _; decide)

/-- A safe HTTP failure explicitly permits a later dispatch; forbidding every
redispatch after an in-flight state would contradict the transition model. -/
theorem safe_failure_can_retry :
    transition (transition .inFlight .http4xxSafe) .beginSend = .inFlight := rfl

theorem unknown_exits_only_via_verified_reconcile (event : Event)
    (h : transition .outcomeUnknown event ≠ .outcomeUnknown) :
    event = .reconcile .verifiedEffect ∨ event = .reconcile .verifiedNoEffect := by
  cases event with
  | reconcile verdict => cases verdict <;> simp_all [transition, applyTransition, reconcile]
  | beginSend | http2xx | http4xxSafe | ambiguousOr3xx => simp_all [transition, applyTransition]

theorem recover_rotation_idempotent (j j' : Journal) (fresh fresh' : String)
    (h : recoverRotation j fresh = some j') :
    recoverRotation j' fresh' = none := by
  unfold recoverRotation at h ⊢
  split at h
  · cases h; simp
  · contradiction

/-- At each persisted rotation boundary there is at most one active
namespace: the old namespace before retirement, none while retired, and the
fresh namespace after recovery. -/
def rotationSnapshot (old fresh : String) : RotationPhase → Option String
  | .before => activeNamespace ⟨none, [], old, false⟩
  | .retired => activeNamespace ((retireNamespace ⟨none, [], old, false⟩).getD
      ⟨none, [], old, false⟩)
  | .complete => activeNamespace ((recoverRotation
      ((retireNamespace ⟨none, [], old, false⟩).getD ⟨none, [], old, false⟩)
      fresh).getD ⟨none, [], old, true⟩)

theorem rotation_crash_safe (old fresh : String) (phase : RotationPhase) :
    rotationSnapshot old fresh phase = some old ∨
    rotationSnapshot old fresh phase = none ∨
    rotationSnapshot old fresh phase = some fresh := by
  cases phase <;> simp [rotationSnapshot, activeNamespace, retireNamespace, recoverRotation]

theorem rotation_never_both (old fresh : String) (phase : RotationPhase)
    (different : old ≠ fresh) :
    ¬ (rotationSnapshot old fresh phase = some old ∧
       rotationSnapshot old fresh phase = some fresh) := by
  intro ⟨hold, hfresh⟩
  have : some old = some fresh := hold.symm.trans hfresh
  exact different (Option.some.inj this)

theorem prepare_refuses_duplicate (j : Journal) (id : String)
    (h : j.entries.any (fun e => e.1 == id) = true) : prepare j id = none := by
  simp [prepare, h]

theorem cas_head_rejects_stale (j : Journal) (expected : Option String) (next : String)
    (h : j.head ≠ expected) : casHead j expected next = none := by
  simp [casHead, h]

theorem recover_pending_preserves_order (j result : Journal) (localHead : String) (p : Pending)
    (h : recoverPending j localHead p = some result) :
    result.entries = p.proposedEntries := by
  unfold recoverPending at h
  split at h
  · cases h; simp
  · contradiction

end NokoSpec.Plugins.Social.MetaJournal
