-- Start safety of the local instruction inbox
-- (docs/migration/noko-local-instruction-inbox.md, odin/instruction/instruction.odin).
--
-- `step` mirrors instruction.step. `Admissible` is written independently of the
-- sequential guard. Persistence, signatures, clocks and process crashes are
-- native checks and are not premises here. Fences are unbounded here. Odin
-- also refuses a claim at the u64 fence limit with Overflow.
--
-- Obligations
--   1. A start succeeds exactly when the claim is current, owner and fence
--      match and every live fact holds with last <= now < deadline.
--   2. A refusal leaves the row unchanged.
--   3. After one successful start no later event sequence starts the row again.
--   4. A row becomes completed only by an event that carries delivery evidence.
--   5. Ordered dependency comparison is exact.
-- There is no sorry, admit or axiom.

namespace Instruction

inductive State where
  | absent | pending | claimed | started | completed | denied | failed | cancelled
  deriving DecidableEq

inductive Why where
  | ok | repeated | conflict | absent | terminal | indeterminate | notClaimed | staleOwner
  | consent | policy | cancelled | binding | order | clock | expired | evidence | invalid
  deriving DecidableEq

structure Row where
  state : State
  owner : Nat
  fence : Nat
  last : Nat
  deriving DecidableEq

structure Facts where
  consent : Bool
  policy : Bool
  cancelled : Bool
  binding : Bool
  order : Bool
  now : Nat
  deadline : Nat

inductive Event where
  | intake (same : Bool) (now : Nat)
  | claim (owner : Nat)
  | start (owner fence : Nat) (facts : Facts)
  | release (owner fence : Nat)
  | complete (owner fence : Nat) (delivered : Bool)
  | deny (owner fence : Nat)
  | fail (owner fence : Nat)
  | cancel (owner fence : Nat)
  | reconcile (delivered : Bool)

def refusal (last : Nat) (f : Facts) : Why :=
  if f.consent = false then .consent
  else if f.policy = false then .policy
  else if f.cancelled = true then .cancelled
  else if f.binding = false then .binding
  else if f.order = false then .order
  else if f.now < last then .clock
  else if f.deadline ≤ f.now then .expired
  else .ok

def Admissible (last : Nat) (f : Facts) : Prop :=
  f.consent = true ∧ f.policy = true ∧ f.cancelled = false ∧ f.binding = true ∧
  f.order = true ∧ last ≤ f.now ∧ f.now < f.deadline

abbrev Owned (r : Row) (owner fence : Nat) : Prop :=
  owner ≠ 0 ∧ r.owner = owner ∧ r.fence = fence

def intake (r : Row) (same : Bool) (now : Nat) : Row × Why :=
  if r.state = .absent then ({ state := .pending, owner := 0, fence := 0, last := now }, .ok)
  else if same = true then (r, .repeated)
  else (r, .conflict)

def claim (r : Row) (owner : Nat) : Row × Why :=
  if owner = 0 then (r, .invalid)
  else if r.state = .pending ∨ r.state = .claimed then
    ({ r with state := .claimed, owner := owner, fence := r.fence + 1 }, .ok)
  else if r.state = .started then (r, .indeterminate)
  else if r.state = .absent then (r, .absent)
  else (r, .terminal)

def start (r : Row) (owner fence : Nat) (facts : Facts) : Row × Why :=
  if r.state = .claimed then
    if Owned r owner fence then
      if refusal r.last facts = .ok then ({ r with state := .started, last := facts.now }, .ok)
      else (r, refusal r.last facts)
    else (r, .staleOwner)
  else (r, .notClaimed)

def release (r : Row) (owner fence : Nat) : Row × Why :=
  if r.state = .claimed then
    if Owned r owner fence then ({ r with state := .pending, owner := 0 }, .ok)
    else (r, .staleOwner)
  else (r, .notClaimed)

def complete (r : Row) (owner fence : Nat) (delivered : Bool) : Row × Why :=
  if r.state = .started then
    if Owned r owner fence then
      if delivered = true then ({ r with state := .completed }, .ok)
      else (r, .evidence)
    else (r, .staleOwner)
  else (r, .notClaimed)

def settle (r : Row) (owner fence : Nat) (target : State) : Row × Why :=
  if r.state = .claimed ∨ r.state = .started then
    if Owned r owner fence then ({ r with state := target }, .ok)
    else (r, .staleOwner)
  else if r.state = .completed ∨ r.state = .denied ∨ r.state = .failed ∨ r.state = .cancelled then
    (r, .terminal)
  else (r, .notClaimed)

def reconcile (r : Row) (delivered : Bool) : Row × Why :=
  if r.state = .started then
    if delivered = true then ({ r with state := .completed }, .ok)
    else (r, .indeterminate)
  else if r.state = .absent then (r, .absent)
  else if r.state = .pending ∨ r.state = .claimed then (r, .notClaimed)
  else (r, .terminal)

def step (r : Row) : Event → Row × Why
  | .intake same now => intake r same now
  | .claim owner => claim r owner
  | .start owner fence facts => start r owner fence facts
  | .release owner fence => release r owner fence
  | .complete owner fence delivered => complete r owner fence delivered
  | .deny owner fence => settle r owner fence .denied
  | .fail owner fence => settle r owner fence .failed
  | .cancel owner fence => settle r owner fence .cancelled
  | .reconcile delivered => reconcile r delivered

theorem refusal_ok_iff (last : Nat) (f : Facts) :
    refusal last f = .ok ↔ Admissible last f := by
  obtain ⟨consent, policy, cancelled, binding, order, now, deadline⟩ := f
  unfold refusal Admissible
  cases consent
  · exact ⟨fun h => (nomatch h), fun h => (nomatch h.1)⟩
  cases policy
  · exact ⟨fun h => (nomatch h), fun h => (nomatch h.2.1)⟩
  cases cancelled
  case true => exact ⟨fun h => (nomatch h), fun h => (nomatch h.2.2.1)⟩
  cases binding
  · exact ⟨fun h => (nomatch h), fun h => (nomatch h.2.2.2.1)⟩
  cases order
  · exact ⟨fun h => (nomatch h), fun h => (nomatch h.2.2.2.2.1)⟩
  show (if now < last then Why.clock else if deadline ≤ now then Why.expired else Why.ok) = .ok ↔
    true = true ∧ true = true ∧ false = false ∧ true = true ∧ true = true ∧
      last ≤ now ∧ now < deadline
  split
  · exact ⟨fun h => (nomatch h), fun h => absurd h.2.2.2.2.2.1 (by omega)⟩
  · split
    · exact ⟨fun h => (nomatch h), fun h => absurd h.2.2.2.2.2.2 (by omega)⟩
    · exact ⟨fun _ => ⟨rfl, rfl, rfl, rfl, rfl, by omega, by omega⟩, fun _ => rfl⟩

theorem start_iff (r : Row) (owner fence : Nat) (facts : Facts) :
    (step r (.start owner fence facts)).2 = .ok ↔
      r.state = .claimed ∧ owner ≠ 0 ∧ r.owner = owner ∧ r.fence = fence ∧
        Admissible r.last facts := by
  rw [← refusal_ok_iff]
  show (start r owner fence facts).2 = .ok ↔ _
  unfold start
  split
  · split
    · split
      · rename_i claimed owned live
        exact ⟨fun _ => ⟨claimed, owned.1, owned.2.1, owned.2.2, live⟩, fun _ => rfl⟩
      · rename_i live
        exact ⟨fun h => absurd h live, fun h => absurd h.2.2.2.2 live⟩
    · rename_i foreign
      exact ⟨fun h => (nomatch h), fun h => absurd ⟨h.2.1, h.2.2.1, h.2.2.2.1⟩ foreign⟩
  · rename_i unclaimed
    exact ⟨fun h => (nomatch h), fun h => absurd h.1 unclaimed⟩

theorem ok_or_unchanged (r : Row) (e : Event) : (step r e).2 = .ok ∨ (step r e).1 = r := by
  cases e <;> dsimp only [step, intake, claim, start, release, complete, settle, reconcile] <;>
    (repeat' split) <;> simp_all

theorem refusal_unchanged (r : Row) (e : Event) (h : (step r e).2 ≠ .ok) : (step r e).1 = r :=
  (ok_or_unchanged r e).resolve_left h

def spent : State → Bool
  | .absent => false
  | .pending => false
  | .claimed => false
  | _ => true

theorem spent_stays (r : Row) (e : Event) (h : spent r.state = true) :
    spent (step r e).1.state = true := by
  obtain ⟨state, owner, fence, last⟩ := r
  cases state <;> cases e <;>
    dsimp only [step, intake, claim, start, release, complete, settle, reconcile] at h ⊢ <;>
    (repeat' split) <;> simp_all [spent]

theorem no_start_when_spent (r : Row) (owner fence : Nat) (facts : Facts)
    (h : spent r.state = true) : (step r (.start owner fence facts)).2 ≠ .ok := by
  intro accepted
  have claimed := ((start_iff r owner fence facts).mp accepted).1
  rw [claimed] at h
  exact nomatch h

theorem start_spends (r : Row) (owner fence : Nat) (facts : Facts)
    (h : (step r (.start owner fence facts)).2 = .ok) :
    spent (step r (.start owner fence facts)).1.state = true := by
  obtain ⟨claimed, nonzero, holder, current, admitted⟩ := (start_iff r owner fence facts).mp h
  have owned : Owned r owner fence := ⟨nonzero, holder, current⟩
  have live := (refusal_ok_iff r.last facts).mpr admitted
  show spent (start r owner fence facts).1.state = true
  rw [start, ite_eq_left claimed, ite_eq_left owned, ite_eq_left live]
  rfl

def runAll (r : Row) (events : List Event) : Row :=
  events.foldl (fun row e => (step row e).1) r

theorem spent_run (events : List Event) :
    ∀ r : Row, spent r.state = true → spent (runAll r events).state = true := by
  induction events with
  | nil => intro r h; exact h
  | cons e rest ih => intro r h; exact ih _ (spent_stays r e h)

theorem started_once (r : Row) (owner fence : Nat) (facts : Facts) (events : List Event)
    (other otherFence : Nat) (otherFacts : Facts)
    (h : (step r (.start owner fence facts)).2 = .ok) :
    (step (runAll (step r (.start owner fence facts)).1 events)
      (.start other otherFence otherFacts)).2 ≠ .ok :=
  no_start_when_spent _ _ _ _ (spent_run events _ (start_spends r owner fence facts h))

def Event.delivered : Event → Bool
  | .complete _ _ d => d
  | .reconcile d => d
  | _ => false

theorem completion_needs_delivery (r : Row) (e : Event)
    (h : (step r e).1.state = .completed) (before : r.state ≠ .completed) :
    e.delivered = true := by
  cases e <;> dsimp only [step, intake, claim, start, release, complete, settle, reconcile] at h ⊢ <;>
    (repeat' split at h) <;> simp_all [Event.delivered]

def orderMatches (signed supplied : List Nat) : Bool := signed == supplied

theorem order_exact (a b : List Nat) : orderMatches a b = true ↔ a = b := by
  simp [orderMatches]

-- Vectors shared with odin/instruction/instruction_test.odin.

def good (now deadline : Nat) : Facts :=
  { consent := true, policy := true, cancelled := false, binding := true, order := true,
    now := now, deadline := deadline }

def held : Row := { state := .claimed, owner := 7, fence := 1, last := 100 }

example : (step held (.start 7 1 (good 100 101))).2 = .ok := by decide
example : (step held (.start 7 1 (good 100 100))).2 = .expired := by decide
example : (step held (.start 7 1 (good 99 101))).2 = .clock := by decide
example : (step held (.start 7 1 (good 101 101))).2 = .expired := by decide
example : (step held (.start 7 1 (good 100 0))).2 = .expired := by decide
example : (step held (.start 7 1 (good 18446744073709551614 18446744073709551615))).2 = .ok := by
  decide
example : (step held (.start 7 1 (good 18446744073709551615 18446744073709551615))).2
    = .expired := by decide
example : (step held (.start 8 1 (good 100 101))).2 = .staleOwner := by decide
example : (step held (.start 7 2 (good 100 101))).2 = .staleOwner := by decide
example : orderMatches [1, 2] [1, 2] = true := by decide
example : orderMatches [1, 2] [2, 1] = false := by decide

#print axioms start_iff
#print axioms started_once

end Instruction
