/-
Run identity fence. An ID is fenced when either root name exists. The model
assumes a sound absent observation, serialization by the exclusive mkdir and
durable synced names. Native tests cover those assumptions.
-/
namespace RunIdentity

inductive Seen where
  | unknown
  | occupied
  | absent
  deriving DecidableEq

structure Store where
  host : Nat → Bool
  run : Nat → Bool
  payload : Nat → Nat

def Fenced (s : Store) (i : Nat) : Prop := s.host i = true ∨ s.run i = true

def permitted (authority : Bool) (h r : Seen) : Bool :=
  authority && decide (h = Seen.absent) && decide (r = Seen.absent)

/-- An absent observation is sound. Unknown and occupied claim nothing. -/
def Sound (seen : Seen) (present : Bool) : Prop := seen = Seen.absent → present = false

def mark (f : Nat → Bool) (i : Nat) : Nat → Bool := fun k => if k = i then true else f k

def setPayload (f : Nat → Nat) (i v : Nat) : Nat → Nat := fun k => if k = i then v else f k

theorem mark_self (f : Nat → Bool) (i : Nat) : mark f i i = true := by
  simp [mark]

theorem mark_keeps (f : Nat → Bool) (i k : Nat) (h : f k = true) : mark f i k = true := by
  unfold mark
  split
  · rfl
  · exact h

theorem permitted_iff (a : Bool) (h r : Seen) :
    permitted a h r = true ↔ a = true ∧ h = Seen.absent ∧ r = Seen.absent := by
  simp [permitted, and_assoc]

/-- Supported steps. Payload removal and damage are payload changes. -/
inductive Step : Store → Store → Prop where
  | create (s : Store) (i : Nat) (a : Bool) (h r : Seen)
      (hsound : Sound h (s.host i)) (rsound : Sound r (s.run i))
      (ok : permitted a h r = true) :
      Step s { s with host := mark s.host i, run := mark s.run i }
  | interrupted (s : Store) (i : Nat) (a : Bool) (h r : Seen)
      (hsound : Sound h (s.host i)) (rsound : Sound r (s.run i))
      (ok : permitted a h r = true) :
      Step s { s with host := mark s.host i }
  | storeOnly (s : Store) (i : Nat) : Step s { s with run := mark s.run i }
  | payload (s : Store) (i v : Nat) : Step s { s with payload := setPayload s.payload i v }
  | restart (s : Store) : Step s s
  | refusal (s : Store) : Step s s

inductive Reach : Store → Store → Prop where
  | start (s : Store) : Reach s s
  | more {s t u : Store} : Reach s t → Step t u → Reach s u

theorem step_keeps {s t : Store} (step : Step s t) (i : Nat) (f : Fenced s i) : Fenced t i := by
  cases step with
  | create j a h r hsound rsound ok =>
    cases f with
    | inl x => exact Or.inl (mark_keeps _ _ _ x)
    | inr x => exact Or.inr (mark_keeps _ _ _ x)
  | interrupted j a h r hsound rsound ok =>
    cases f with
    | inl x => exact Or.inl (mark_keeps _ _ _ x)
    | inr x => exact Or.inr x
  | storeOnly j =>
    cases f with
    | inl x => exact Or.inl x
    | inr x => exact Or.inr (mark_keeps _ _ _ x)
  | payload j v => exact f
  | restart => exact f
  | refusal => exact f

theorem reach_keeps {s t : Store} (path : Reach s t) (i : Nat) (f : Fenced s i) : Fenced t i := by
  induction path with
  | start => exact f
  | more _ step ih => exact step_keeps step i ih

/-- A sound permitted creation only ever adds an ID that was not fenced. -/
theorem create_is_fresh (s : Store) (i : Nat) (a : Bool) (h r : Seen)
    (hsound : Sound h (s.host i)) (rsound : Sound r (s.run i))
    (ok : permitted a h r = true) : ¬ Fenced s i := by
  have p := (permitted_iff a h r).mp ok
  intro f
  cases f with
  | inl x => rw [hsound p.2.1] at x; exact Bool.noConfusion x
  | inr x => rw [rsound p.2.2] at x; exact Bool.noConfusion x

/-- The first successful mkdir fences the ID, even when publication stops there. -/
theorem first_mkdir_fences (s : Store) (i : Nat) :
    Fenced { s with host := mark s.host i } i := Or.inl (mark_self _ _)

/-- No later sound observation can permit a second creation. -/
theorem no_second_creation {s t : Store} (path : Reach s t) (i : Nat) (f : Fenced s i)
    (a : Bool) (h r : Seen) (hsound : Sound h (t.host i)) (rsound : Sound r (t.run i)) :
    permitted a h r = false := by
  cases hp : permitted a h r with
  | false => rfl
  | true => exact absurd (reach_keeps path i f) (create_is_fresh t i a h r hsound rsound hp)

/-- Changing any payload leaves the fence of every ID unchanged. -/
theorem payload_keeps_eligibility (s : Store) (i j v : Nat) :
    Fenced { s with payload := setPayload s.payload j v } i ↔ Fenced s i := Iff.rfl

/-- Unknown observations refuse. They are not logical absence. -/
theorem unknown_refuses (a : Bool) (other : Seen) :
    permitted a Seen.unknown other = false ∧ permitted a other Seen.unknown = false := by
  simp [permitted]

theorem unverified_refuses (h r : Seen) : permitted false h r = false := by
  simp [permitted]

end RunIdentity
