-- Obligations of `noko workflow serve --control`
-- (docs/migration/noko-graphql-control.md, "Checked contract").
--
-- Scope: the value transitions of odin/controlsession. (1) Every guarded
-- transition preserves
--   replies <= settlements <= admissions <= dispatches <= reserved <= 1.
-- (2) A successful owner admission implies the live generation, the bound scope,
-- the bound revision and an exact owner head. (3) Every u32 revision fits the ten
-- digit slot of the reserved response. The links to production are the native
-- tests and the Quint replay of odin/controlsession. No `sorry`, no admits and
-- no added axioms.

namespace ControlSession

structure St where
  reserved : Nat
  dispatches : Nat
  admissions : Nat
  settlements : Nat
  replies : Nat
  retired : Bool

def ordered (s : St) : Prop :=
  s.replies ≤ s.settlements ∧ s.settlements ≤ s.admissions ∧
  s.admissions ≤ s.dispatches ∧ s.dispatches ≤ s.reserved ∧ s.reserved ≤ 1

def reserve (s : St) : Option St :=
  if s.retired = false ∧ s.reserved = 0 then some { s with reserved := 1 } else none

def dispatch (s : St) : Option St :=
  if s.retired = false ∧ s.reserved = 1 ∧ s.dispatches = 0 then some { s with dispatches := 1 } else none

def admit (s : St) (scope rev owner : Bool) : Option St :=
  if s.retired = false ∧ s.dispatches = 1 ∧ s.admissions = 0 ∧ scope = true ∧ rev = true ∧ owner = true
  then some { s with admissions := 1 } else none

def settle (s : St) : Option St :=
  if s.admissions = 1 ∧ s.settlements = 0 then some { s with settlements := 1 } else none

def reply (s : St) : Option St :=
  if s.retired = false ∧ s.settlements = 1 ∧ s.replies = 0 then some { s with replies := 1 } else none

def retire (s : St) : Option St :=
  if s.retired = false then some { s with retired := true } else none

theorem reserve_ordered (s s' : St) (h : ordered s) (e : reserve s = some s') : ordered s' := by
  unfold reserve at e
  split at e
  · cases e; unfold ordered at *; simp; omega
  · cases e

theorem dispatch_ordered (s s' : St) (h : ordered s) (e : dispatch s = some s') : ordered s' := by
  unfold dispatch at e
  split at e
  · cases e; unfold ordered at *; simp at *; omega
  · cases e

theorem admit_ordered (s s' : St) (scope rev owner : Bool) (h : ordered s)
    (e : admit s scope rev owner = some s') : ordered s' := by
  unfold admit at e
  split at e
  · cases e; unfold ordered at *; simp at *; omega
  · cases e

theorem settle_ordered (s s' : St) (h : ordered s) (e : settle s = some s') : ordered s' := by
  unfold settle at e
  split at e
  · cases e; unfold ordered at *; simp at *; omega
  · cases e

theorem reply_ordered (s s' : St) (h : ordered s) (e : reply s = some s') : ordered s' := by
  unfold reply at e
  split at e
  · cases e; unfold ordered at *; simp at *; omega
  · cases e

theorem retire_ordered (s s' : St) (h : ordered s) (e : retire s = some s') : ordered s' := by
  unfold retire at e
  split at e
  · cases e; unfold ordered at *; simpa using h
  · cases e

/-- An accepted admission carries the live generation, scope, revision and owner. -/
theorem admit_implies_exact (s s' : St) (scope rev owner : Bool)
    (e : admit s scope rev owner = some s') :
    s.retired = false ∧ scope = true ∧ rev = true ∧ owner = true := by
  unfold admit at e
  split at e
  · rename_i h; exact ⟨h.1, h.2.2.2.1, h.2.2.2.2.1, h.2.2.2.2.2⟩
  · cases e

/-- Any single mismatch refuses the admission. -/
theorem admit_refuses_mismatch (s : St) (scope rev owner : Bool)
    (h : scope = false ∨ rev = false ∨ owner = false) : admit s scope rev owner = none := by
  unfold admit
  rcases h with h | h | h <;> simp [h]

/-- A retired generation can neither reserve, dispatch, admit nor reply. -/
theorem retired_refuses (s : St) (h : s.retired = true) :
    reserve s = none ∧ dispatch s = none ∧ reply s = none ∧
    (∀ a b c, admit s a b c = none) := by
  refine ⟨?_, ?_, ?_, ?_⟩
  · unfold reserve; simp [h]
  · unfold dispatch; simp [h]
  · unfold reply; simp [h]
  · intro a b c; unfold admit; simp [h]

/-- The settled slot: every u32 value has at most ten decimal digits. -/
theorem u32_fits_ten_digits (v : Nat) (h : v ≤ 4294967295) : v < 10 ^ 10 := by
  have : (4294967295 : Nat) < 10 ^ 10 := by decide
  omega

end ControlSession
