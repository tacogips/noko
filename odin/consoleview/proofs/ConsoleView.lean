-- Publication obligation of the read-only host console
-- (docs/migration/noko-console-observation.md, "Acceptance and handoff" item 1).
--
-- Scope: the decision of odin/consoleview `revision_admits` and `publish`.
-- `valid` stands for the result of the candidate check. `value` stands for the
-- whole published content.
--
-- Acceptance implies validity and a strictly higher revision than any prior
-- publication. Rejection keeps the whole prior value. This proves neither host
-- provenance nor native memory safety. No sorry, no admits, no added axioms.

namespace ConsoleView

def maxRevision : Int := 2147483647

structure Pub where
  revision : Int
  value : Nat

def admits (prior : Option Pub) (next : Pub) (valid : Bool) : Bool :=
  valid && decide (0 ≤ next.revision) && decide (next.revision ≤ maxRevision) &&
    match prior with
    | none => true
    | some p => decide (p.revision < next.revision)

def publish (prior : Option Pub) (next : Pub) (valid : Bool) : Option Pub :=
  if admits prior next valid then some next else prior

theorem accepted_valid (prior : Option Pub) (next : Pub) (valid : Bool)
    (h : admits prior next valid = true) : valid = true := by
  unfold admits at h
  simp only [Bool.and_eq_true] at h
  exact h.1.1.1

theorem accepted_bounded (prior : Option Pub) (next : Pub) (valid : Bool)
    (h : admits prior next valid = true) :
    0 ≤ next.revision ∧ next.revision ≤ maxRevision := by
  unfold admits at h
  simp only [Bool.and_eq_true, decide_eq_true_eq] at h
  exact ⟨h.1.1.2, h.1.2⟩

theorem accepted_grows (p next : Pub) (valid : Bool)
    (h : admits (some p) next valid = true) : p.revision < next.revision := by
  unfold admits at h
  simp only [Bool.and_eq_true, decide_eq_true_eq] at h
  exact h.2

theorem accepted_publishes (prior : Option Pub) (next : Pub) (valid : Bool)
    (h : admits prior next valid = true) : publish prior next valid = some next := by
  unfold publish
  rw [h]
  rfl

theorem rejected_preserves (prior : Option Pub) (next : Pub) (valid : Bool)
    (h : admits prior next valid = false) : publish prior next valid = prior := by
  unfold publish
  rw [h]
  rfl

-- First zero, equality, decrease and the Int32 maximum.
example : admits none ⟨0, 1⟩ true = true := by decide
example : admits (some ⟨3, 1⟩) ⟨3, 2⟩ true = false := by decide
example : admits (some ⟨3, 1⟩) ⟨2, 2⟩ true = false := by decide
example : admits (some ⟨2147483646, 1⟩) ⟨2147483647, 2⟩ true = true := by decide
example : admits (some ⟨2147483647, 1⟩) ⟨2147483647, 2⟩ true = false := by decide
example : admits none ⟨2147483648, 1⟩ true = false := by decide
example : admits none ⟨-1, 1⟩ true = false := by decide

end ConsoleView
