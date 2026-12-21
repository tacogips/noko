-- Formal contract for `odin/modelswitch` (see impl-plans/noko-model-switch/design.md).
--
-- A history is the ordered list of accepted requests, oldest first. A request
-- selects a set of steps for one of the two sealed models and carries the
-- journal revision it was anchored at. The model for a Dispatch taken at
-- journal revision `d` is chosen from the requests anchored strictly below `d`.
--
-- Proved here (core Lean only):
--   * prefix stability: a request anchored at or after `d` never changes the
--     choice for a Dispatch at `d`, including the inclusive-anchor boundary;
--   * exact selection: a request anchored below `d` that selects the step is
--     the choice when it is the latest one;
--   * no request means the sealed base;
--   * grant restriction: the choice is always the base or the alternate;
--   * compare-and-set classification: a request is appended only at the
--     current length, below the bound, on a non-terminal run; a terminal run
--     is refused before any retry detection.
-- The CAS retry result and exact production equivalence are covered by the
-- Quint model and the Odin unit and process tests.

namespace Modelswitch

inductive Target where
  | base
  | alt
  deriving DecidableEq, Repr

structure Row where
  anchor : Nat
  steps : List Nat
  target : Target
  deriving DecidableEq, Repr

abbrev History := List Row

def pick (s d : Nat) (acc : Target) (r : Row) : Target :=
  if r.anchor < d ∧ s ∈ r.steps then r.target else acc

def choose (h : History) (s d : Nat) : Target :=
  h.foldl (pick s d) Target.base

theorem choose_nil (s d : Nat) : choose [] s d = Target.base := by
  simp [choose]

theorem choose_append_late (h : History) (r : Row) (s d : Nat) (hd : d ≤ r.anchor) :
    choose (h ++ [r]) s d = choose h s d := by
  have hn : ¬ r.anchor < d := Nat.not_lt.mpr hd
  simp [choose, List.foldl_append, pick, hn]

theorem choose_append_selected (h : History) (r : Row) (s d : Nat)
    (ha : r.anchor < d) (hs : s ∈ r.steps) :
    choose (h ++ [r]) s d = r.target := by
  simp [choose, List.foldl_append, pick, ha, hs]

theorem choose_append_unselected (h : History) (r : Row) (s d : Nat) (hs : s ∉ r.steps) :
    choose (h ++ [r]) s d = choose h s d := by
  simp [choose, List.foldl_append, pick, hs]

theorem choose_inclusive_anchor (h : History) (r : Row) (s d : Nat) (he : r.anchor = d) :
    choose (h ++ [r]) s d = choose h s d :=
  choose_append_late h r s d (Nat.le_of_eq he.symm)

theorem choose_restricted (h : History) (s d : Nat) :
    choose h s d = Target.base ∨ choose h s d = Target.alt := by
  cases choose h s d <;> simp

-- Compare-and-set classification of one request against a history of length
-- `len`, the run's terminal flag and the request bound `max`.
inductive Kind where
  | terminal
  | future
  | retry
  | exhausted
  | append
  deriving DecidableEq, Repr

def classify (len exp : Nat) (term : Bool) (max : Nat) : Kind :=
  if term = true then Kind.terminal
  else if len < exp then Kind.future
  else if exp < len then Kind.retry
  else if max ≤ len then Kind.exhausted
  else Kind.append

theorem classify_terminal (len exp max : Nat) : classify len exp true max = Kind.terminal := by
  simp [classify]

theorem classify_append_intro (len exp max : Nat) (h1 : exp = len) (h2 : len < max) :
    classify len exp false max = Kind.append := by
  have h3 : ¬ max ≤ len := Nat.not_le.mpr h2
  simp [classify, h1, h3]

theorem classify_append_only (len exp max : Nat) (term : Bool)
    (h : classify len exp term max = Kind.append) :
    term = false ∧ exp = len ∧ len < max := by
  cases term <;> by_cases h1 : len < exp <;> by_cases h2 : exp < len <;> by_cases h3 : max ≤ len <;>
    simp [classify, h1, h2, h3] at h <;> simp <;> omega

theorem classify_retry_intro (len exp max : Nat) (h1 : exp < len) :
    classify len exp false max = Kind.retry := by
  have h2 : ¬ len < exp := Nat.not_lt.mpr (Nat.le_of_lt h1)
  simp [classify, h1, h2]

-- Positive witnesses: a request anchored at the Dispatch revision is invisible
-- to it, a request one revision earlier is selected, and no request selects the
-- base.
example : choose [] 3 7 = Target.base := by decide
example : choose [⟨7, [3], Target.alt⟩] 3 7 = Target.base := by decide
example : choose [⟨6, [3], Target.alt⟩] 3 7 = Target.alt := by decide
example : choose [⟨6, [3], Target.alt⟩] 4 7 = Target.base := by decide
example : choose [⟨2, [3], Target.alt⟩, ⟨5, [3], Target.base⟩] 3 7 = Target.base := by decide
example : choose [⟨2, [3], Target.alt⟩, ⟨7, [3], Target.base⟩] 3 7 = Target.alt := by decide
example : classify 2 2 false 64 = Kind.append := by decide
example : classify 2 1 false 64 = Kind.retry := by decide
example : classify 64 64 false 64 = Kind.exhausted := by decide
example : classify 2 3 false 64 = Kind.future := by decide
example : classify 2 2 true 64 = Kind.terminal := by decide

end Modelswitch
