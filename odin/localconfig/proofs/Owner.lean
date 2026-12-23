/-!
The ordered comparisons of `owner_fence` in `owner.odin` and the frame of each
change. This models decisions only. It does not prove filesystem durability.
-/

namespace NokoOwner

def maxRevision : Nat := 2147483647

inductive Outcome where
  | accepted
  | exhausted
  | conflict
deriving DecidableEq

def fence (stored : Nat) (expected : Int) (identity : Bool) : Outcome :=
  if maxRevision ≤ stored then .exhausted
  else if expected = (stored : Int) then
    if identity then .accepted else .conflict
  else .conflict

theorem exhaustion_precedes_fence (s : Nat) (e : Int) (p : Bool) (h : maxRevision ≤ s) :
    fence s e p = .exhausted := by
  simp [fence, h]

theorem accepted_exact (s : Nat) (e : Int) (p : Bool) (h : fence s e p = .accepted) :
    s < maxRevision ∧ e = (s : Int) ∧ p = true := by
  unfold fence at h
  by_cases h1 : maxRevision ≤ s
  · simp [h1] at h
  · by_cases h2 : e = (s : Int)
    · cases p
      · simp [h1, h2] at h
      · exact ⟨Nat.lt_of_not_le h1, h2, rfl⟩
    · simp [h1, h2] at h

theorem successor_in_range (s : Nat) (e : Int) (p : Bool) (h : fence s e p = .accepted) :
    s + 1 ≤ maxRevision :=
  Nat.succ_le_of_lt (accepted_exact s e p h).1

theorem one_success_per_revision (s : Nat) (e : Int) (p q : Bool)
    (h : fence s e p = .accepted) : fence (s + 1) e q ≠ .accepted := by
  intro again
  have first := (accepted_exact s e p h).2.1
  have second := (accepted_exact (s + 1) e q again).2.1
  omega

structure State where
  revision : Nat
  active : Nat
  color : Nat → Nat
  port : Nat

inductive Change where
  | paint (c : Nat)
  | choose (n : Nat)
  | listen (p : Nat)

def patch (s : State) : Change → State
  | .paint c => { s with color := fun n => if n = s.active then c else s.color n }
  | .choose n => { s with active := n }
  | .listen p => { s with port := p }

def step (s : State) (expected : Int) (identity : Bool) (c : Change) : State :=
  if fence s.revision expected identity = .accepted then
    { patch s c with revision := s.revision + 1 }
  else s

theorem refused_keeps_state (s : State) (e : Int) (p : Bool) (c : Change)
    (h : fence s.revision e p ≠ .accepted) : step s e p c = s := by
  simp [step, h]

theorem accepted_advances_once (s : State) (e : Int) (p : Bool) (c : Change)
    (h : fence s.revision e p = .accepted) : (step s e p c).revision = s.revision + 1 := by
  simp [step, h]

theorem paint_frame (s : State) (e : Int) (p : Bool) (c : Nat) :
    (step s e p (.paint c)).port = s.port ∧ (step s e p (.paint c)).active = s.active := by
  unfold step
  split <;> exact ⟨rfl, rfl⟩

theorem choose_frame (s : State) (e : Int) (p : Bool) (n : Nat) :
    (step s e p (.choose n)).color = s.color ∧ (step s e p (.choose n)).port = s.port := by
  unfold step
  split <;> exact ⟨rfl, rfl⟩

theorem listen_frame (s : State) (e : Int) (p : Bool) (v : Nat) :
    (step s e p (.listen v)).color = s.color ∧ (step s e p (.listen v)).active = s.active := by
  unfold step
  split <;> exact ⟨rfl, rfl⟩

end NokoOwner
