-- Grant and prefix obligations of `noko work serve`
-- (docs/migration/noko-graphql-work.md, "Acceptance before merge").
--
-- Scope: two pure decisions of odin/workgraph. A grant needs a valid scope,
-- the exact identity, a validated query and root, live gating, a live
-- borrow and no earlier dispatch. The prefix keeps exactly the first six rows
-- with the full count and a truncation flag. The snapshot and parser contracts
-- are assumed here and exercised by the native and process tests. Every
-- theorem has a complete proof and adds no assumptions.

namespace WorkGraph

def limit : Nat := 6

/-- The single read grant. -/
def grant (scope identity queryRoot live borrow : Bool) (dispatches : Nat) : Bool :=
  scope && identity && queryRoot && live && borrow && decide (dispatches = 0)

theorem grant_requires_all (s i q a b : Bool) (d : Nat)
    (h : grant s i q a b d = true) :
    s = true ∧ i = true ∧ q = true ∧ a = true ∧ b = true ∧ d = 0 := by
  unfold grant at h
  simp only [Bool.and_eq_true, decide_eq_true_eq] at h
  obtain ⟨⟨⟨⟨⟨hs, hi⟩, hq⟩, ha⟩, hb⟩, hd⟩ := h
  exact ⟨hs, hi, hq, ha, hb, hd⟩

/-- Negative control: dropping the identity check grants a foreign principal. -/
def grantNoIdentity (scope queryRoot live borrow : Bool) (dispatches : Nat) : Bool :=
  scope && queryRoot && live && borrow && decide (dispatches = 0)

/-- A denied guard emits no rows; a granted one emits the prefix. -/
def emit (g : Bool) (rows : List Nat) : List Nat := if g then rows.take limit else []

theorem denial_emits_nothing (rows : List Nat) : emit false rows = [] := rfl

theorem success_is_prefix (rows : List Nat) : emit true rows = rows.take 6 := rfl

theorem prefix_length (rows : List Nat) :
    (emit true rows).length = min rows.length 6 := by
  simp [emit, limit, List.length_take] <;> omega

/-- Truncation holds exactly when more than six rows exist. -/
def truncated (total : Nat) : Bool := decide (limit < total)

theorem truncated_iff (total : Nat) : truncated total = true ↔ 6 < total := by
  unfold truncated limit
  exact decide_eq_true_iff

/-- The shown count never exceeds the bound or the total. -/
def shown (total : Nat) : Nat := min total limit

theorem shown_bounded (total : Nat) : shown total ≤ 6 ∧ shown total ≤ total := by
  unfold shown limit
  omega

-- Executable vectors at the boundaries the design names.
example : shown 0 = 0 ∧ shown 1 = 1 ∧ shown 5 = 5 ∧ shown 6 = 6 ∧ shown 7 = 6 := by decide
example : truncated 6 = false ∧ truncated 7 = true := by decide
example : shown 18446744073709551615 = 6 := by simp [shown, limit]

end WorkGraph
