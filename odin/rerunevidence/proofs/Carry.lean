-- Ordered carry obligations for odin/rerunevidence.
--
-- Scope: a list model of committed attempts of one logical instance, oldest
-- first. Theorems:
--   * appending a later failed attempt makes a carry decision impossible
--     regardless of earlier history,
--   * a carry decision returns exactly the latest attempt and it succeeded,
--   * the projection of slots preserves slot order and origin,
--   * imports add zero to the executed count.
-- This assumes verified records. It does not prove filesystem IO or that the
-- Odin code equals this model. The link to production is the native suite in
-- odin/rerunevidence. No `sorry`, no admits, no added axioms.

namespace RerunEvidence

inductive Outcome where
  | open | success | failure | revoked | uncertain
  deriving DecidableEq, Repr

/-- Attempt of one instance: attempt number and outcome. -/
abbrev Att := Nat × Outcome

/-- Latest attempt in an oldest-first history. -/
def latest : List Att → Option Att
  | [] => none
  | [a] => some a
  | _ :: t => latest t

/-- Carry succeeds only when the latest attempt is a success. -/
def carry (h : List Att) : Option Att :=
  match latest h with
  | some (n, .success) => some (n, .success)
  | _ => none

theorem latest_append_singleton (h : List Att) (a : Att) :
    latest (h ++ [a]) = some a := by
  induction h with
  | nil => rfl
  | cons x t ih =>
    cases t with
    | nil => rfl
    | cons y u => simpa [latest] using ih

/-- A later failed attempt makes carry impossible whatever came before. -/
theorem failure_shadows_success (h : List Att) (n : Nat) :
    carry (h ++ [(n, .failure)]) = none := by
  simp [carry, latest_append_singleton]

theorem open_shadows_success (h : List Att) (n : Nat) :
    carry (h ++ [(n, .open)]) = none := by
  simp [carry, latest_append_singleton]

theorem revoked_shadows_success (h : List Att) (n : Nat) :
    carry (h ++ [(n, .revoked)]) = none := by
  simp [carry, latest_append_singleton]

theorem uncertain_shadows_success (h : List Att) (n : Nat) :
    carry (h ++ [(n, .uncertain)]) = none := by
  simp [carry, latest_append_singleton]

/-- A carry result is the latest attempt and it succeeded. -/
theorem carry_is_latest_success (h : List Att) (a : Att) (e : carry h = some a) :
    latest h = some a ∧ a.2 = .success := by
  unfold carry at e
  cases hl : latest h with
  | none => simp [hl] at e
  | some p =>
    obtain ⟨n, o⟩ := p
    cases o <;> simp [hl] at e
    subst e
    exact ⟨rfl, rfl⟩

/-- A later success after any history restores the carry. -/
theorem success_after_failure (h : List Att) (n : Nat) :
    carry (h ++ [(n, .success)]) = some (n, .success) := by
  simp [carry, latest_append_singleton]

/-- Projection of required slots through a lookup preserves order and origin. -/
def project (look : Nat → Option Att) : List Nat → Option (List (Nat × Att))
  | [] => some []
  | s :: t =>
    match look s, project look t with
    | some a, some r => some ((s, a) :: r)
    | _, _ => none

theorem project_map_fst (look : Nat → Option Att) (slots : List Nat) (r : List (Nat × Att))
    (e : project look slots = some r) : r.map Prod.fst = slots := by
  induction slots generalizing r with
  | nil => simp [project] at e; subst e; rfl
  | cons s t ih =>
    unfold project at e
    cases hl : look s with
    | none => simp [hl] at e
    | some a =>
      cases hp : project look t with
      | none => simp [hl, hp] at e
      | some q =>
        simp [hl, hp] at e
        subst e
        simp [ih q hp]

theorem project_origin (look : Nat → Option Att) (slots : List Nat) (r : List (Nat × Att))
    (e : project look slots = some r) : ∀ p ∈ r, look p.1 = some p.2 := by
  induction slots generalizing r with
  | nil => simp [project] at e; subst e; simp
  | cons s t ih =>
    unfold project at e
    cases hl : look s with
    | none => simp [hl] at e
    | some a =>
      cases hp : project look t with
      | none => simp [hl, hp] at e
      | some q =>
        simp [hl, hp] at e
        subst e
        intro p hp'
        simp at hp'
        rcases hp' with h | h
        · subst h; exact hl
        · exact ih q hp p h

/-- Records: true is a dispatch, false is an import. -/
def executed (rs : List Bool) : Nat := (rs.filter id).length

theorem imports_add_zero (n : Nat) (rs : List Bool) :
    executed (List.replicate n false ++ rs) = executed rs := by
  induction n with
  | zero => rfl
  | succ k ih => simp [executed, List.replicate_succ]

-- Runnable boundary vectors, checked against the Odin tests.
#eval carry [(1, .success), (2, .failure)]
#eval carry [(1, .failure), (2, .success)]
#eval carry []
#eval executed [false, true, false]

example : carry [(1, .success), (2, .failure)] = none := by decide
example : carry [(1, .failure), (2, .success)] = some (2, .success) := by decide
example : executed [false, true, false] = 1 := by decide

end RerunEvidence
