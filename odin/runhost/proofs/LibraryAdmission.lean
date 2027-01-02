-- Admission of the typed library calls in odin/runhost/library_decide.odin.
--
-- The theorem says that a route is admitted exactly when an independently
-- stated relation holds over the operation, request shape, authority shape and
-- the optional expected and observed revisions. It assumes verified host facts.
-- Persistence and cleanup are native obligations. The link to production is
-- the decision replay in odin/runhost/library_replay.

namespace LibraryAdmission

inductive Op | inspect | run | status | resume | rerun
  deriving DecidableEq

inductive Route | refuse | inspect | create | status | resume | derive
  deriving DecidableEq

inductive Auth | absent | valid | invalid
  deriving DecidableEq

structure Shape where
  wellFormed : Bool
  auth : Auth
  expected : Option Nat
  observed : Option Nat

def isRead : Op → Bool
  | .inspect => true
  | .status => true
  | _ => false

def isFenced : Op → Bool
  | .resume => true
  | .rerun => true
  | _ => false

def target : Op → Route
  | .inspect => .inspect
  | .run => .create
  | .status => .status
  | .resume => .resume
  | .rerun => .derive

def fenceOpen : Option Nat → Option Nat → Bool
  | some e, some o => decide (e = o)
  | _, _ => true

def route (op : Op) (s : Shape) : Route :=
  if s.wellFormed = true ∧ s.auth ≠ .invalid ∧ (isRead op = true → s.auth = .absent) ∧
      (s.expected.isSome = true → isFenced op = true) ∧ fenceOpen s.expected s.observed = true
  then target op else .refuse

/-- The reviewed guards, stated without the helper functions above. -/
def Guards (op : Op) (s : Shape) : Prop :=
  s.wellFormed = true ∧ s.auth ≠ .invalid ∧
  (op = .inspect ∨ op = .status → s.auth = .absent) ∧
  (∀ e, s.expected = some e → op = .resume ∨ op = .rerun) ∧
  (∀ e o, s.expected = some e → s.observed = some o → e = o)

def Requested : Op → Route → Prop
  | .inspect, r => r = .inspect
  | .run, r => r = .create
  | .status, r => r = .status
  | .resume, r => r = .resume
  | .rerun, r => r = .derive

theorem read_iff (op : Op) : isRead op = true ↔ op = .inspect ∨ op = .status := by
  cases op <;> simp [isRead]

theorem fenced_iff (op : Op) (x : Option Nat) :
    (x.isSome = true → isFenced op = true) ↔ (∀ e, x = some e → op = .resume ∨ op = .rerun) := by
  cases x <;> cases op <;> simp [isFenced]

theorem fence_iff (x y : Option Nat) :
    fenceOpen x y = true ↔ ∀ e o, x = some e → y = some o → e = o := by
  cases x <;> cases y <;> simp [fenceOpen]

theorem requested_iff (op : Op) (r : Route) : Requested op r ↔ r = target op := by
  cases op <;> exact Iff.rfl

theorem target_admits (op : Op) : target op ≠ .refuse := by
  cases op <;> decide

theorem guards_iff (op : Op) (s : Shape) :
    (s.wellFormed = true ∧ s.auth ≠ .invalid ∧ (isRead op = true → s.auth = .absent) ∧
      (s.expected.isSome = true → isFenced op = true) ∧ fenceOpen s.expected s.observed = true)
    ↔ Guards op s :=
  and_congr Iff.rfl (and_congr Iff.rfl (and_congr (imp_congr (read_iff op) Iff.rfl)
    (and_congr (fenced_iff op s.expected) (fence_iff s.expected s.observed))))

theorem route_iff (op : Op) (s : Shape) (r : Route) :
    (route op s = r ∧ r ≠ .refuse) ↔ (Guards op s ∧ Requested op r) := by
  rw [requested_iff, ← guards_iff]
  unfold route
  split
  next h =>
    constructor
    · intro ⟨e, _⟩
      exact ⟨h, e.symm⟩
    · intro ⟨_, e⟩
      exact ⟨e.symm, by rw [e]; exact target_admits op⟩
  next h =>
    constructor
    · intro ⟨e, n⟩
      exact absurd e.symm n
    · intro ⟨g, _⟩
      exact absurd g h

def mayMutate : Route → Bool
  | .create => true
  | .resume => true
  | .derive => true
  | _ => false

theorem reads_never_mutate (op : Op) (s : Shape) (h : isRead op = true) :
    mayMutate (route op s) = false := by
  have ht : mayMutate (target op) = false := by
    cases op
    · rfl
    · exact absurd h (by decide)
    · rfl
    · exact absurd h (by decide)
    · exact absurd h (by decide)
  unfold route
  split
  · exact ht
  · rfl

theorem stale_refused (op : Op) (s : Shape) (e o : Nat) (hx : s.expected = some e)
    (hy : s.observed = some o) (ne : e ≠ o) : route op s = .refuse := by
  unfold route
  split
  next h => exact absurd ((fence_iff _ _).mp h.2.2.2.2 e o hx hy) ne
  next => rfl

theorem invalid_refused (op : Op) (s : Shape)
    (bad : s.wellFormed = false ∨ s.auth = .invalid) : route op s = .refuse := by
  unfold route
  split
  next h =>
    cases bad with
    | inl w => exact absurd (w.symm.trans h.1) (by decide)
    | inr a => exact absurd a h.2.1
  next => rfl

example : route .resume ⟨true, .valid, some 0, some 0⟩ = .resume := by decide
example : route .resume ⟨true, .valid, some 0, some 18446744073709551615⟩ = .refuse := by decide
example : route .rerun ⟨true, .valid, some 18446744073709551615, some 18446744073709551615⟩ = .derive := by decide
example : route .status ⟨true, .valid, none, none⟩ = .refuse := by decide

#print axioms route_iff
#print axioms reads_never_mutate
#print axioms stale_refused

end LibraryAdmission
