-- Publication obligations of `noko workflow serve --loop-views`
-- (docs/migration/noko-graphql-loop-evidence.md, "Acceptance and integration").
--
-- Scope. A response is published over a list of demanded rows, each a run ID
-- with its observed revision, and a grant map of run IDs to revisions. This
-- models the decisions of odin/loopviews. It does not prove filesystem IO,
-- journal replay or engine encoding. Every theorem has a complete proof and
-- adds no assumptions.

namespace LoopViews

def lookup : List (Nat × Nat) → Nat → Option Nat
  | [], _ => none
  | (id, rev) :: rest, want => if id = want then some rev else lookup rest want

def rowsOk (grants : List (Nat × Nat)) : List (Nat × Nat) → Bool
  | [] => true
  | (id, rev) :: rest => (lookup grants id == some rev) && rowsOk grants rest

def publish (grants rows : List (Nat × Nat)) (poisoned fenced settled : Bool) : Bool :=
  !poisoned && rowsOk grants rows && fenced && settled

/-- Every demanded row is a member of the grant map at its granted revision. -/
theorem rows_sound (grants : List (Nat × Nat)) :
    ∀ rows, rowsOk grants rows = true → ∀ row ∈ rows, lookup grants row.1 = some row.2 := by
  intro rows
  induction rows with
  | nil =>
    intro _ row member
    cases member
  | cons head tail ih =>
    intro h row member
    obtain ⟨id, rev⟩ := head
    simp only [rowsOk, Bool.and_eq_true, beq_iff_eq] at h
    cases member with
    | head => exact h.1
    | tail _ inner => exact ih h.2 row inner

theorem publish_sound (grants rows : List (Nat × Nat)) (poisoned fenced settled : Bool)
    (h : publish grants rows poisoned fenced settled = true) :
    (∀ row ∈ rows, lookup grants row.1 = some row.2) ∧ fenced = true ∧ settled = true ∧ poisoned = false := by
  unfold publish at h
  simp only [Bool.and_eq_true, Bool.not_eq_true'] at h
  obtain ⟨⟨⟨clean, rows_ok⟩, held⟩, done⟩ := h
  exact ⟨rows_sound grants rows rows_ok, held, done, clean⟩

/-- A published comparison covers the baseline and the candidate. -/
theorem comparison_covered (grants rest : List (Nat × Nat)) (baseline candidate : Nat × Nat)
    (poisoned fenced settled : Bool)
    (h : publish grants (baseline :: candidate :: rest) poisoned fenced settled = true) :
    lookup grants baseline.1 = some baseline.2 ∧ lookup grants candidate.1 = some candidate.2 := by
  have all := (publish_sound grants _ poisoned fenced settled h).1
  exact ⟨all baseline (List.mem_cons_self ..),
    all candidate (List.mem_cons_of_mem _ (List.mem_cons_self ..))⟩

theorem poisoned_never_publishes (grants rows : List (Nat × Nat)) (fenced settled : Bool) :
    publish grants rows true fenced settled = false := by
  simp [publish]

/-- Once poisoned, no later event clears it. -/
theorem poison_absorbing (failures : List Bool) :
    failures.foldl (fun poisoned failed => poisoned || failed) true = true := by
  induction failures with
  | nil => rfl
  | cons head tail ih => simpa using ih

def total : List Nat → Nat
  | [] => 0
  | gates :: rest => gates + total rest

theorem total_le (pages : List Nat) : (∀ gates ∈ pages, gates ≤ 128) → total pages ≤ pages.length * 128 := by
  induction pages with
  | nil =>
    intro _
    simp [total]
  | cons head tail ih =>
    intro h
    have first : head ≤ 128 := h head (List.mem_cons_self ..)
    have others := ih (fun gates member => h gates (List.mem_cons_of_mem _ member))
    simp only [total, List.length_cons]
    omega

theorem page_total_bounded (pages : List Nat) (count : pages.length ≤ 8)
    (h : ∀ gates ∈ pages, gates ≤ 128) : total pages ≤ 8 * 128 := by
  have bound := total_le pages h
  omega

end LoopViews
