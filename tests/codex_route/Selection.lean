namespace Selection
inductive Route where | claude | codex deriving DecidableEq, Repr
inductive Effort where | none | low | medium | high | xhigh | max deriving DecidableEq, Repr
structure Input where
  consent : Bool
  claude : Bool
  codex : Bool
  supported : Bool
  valid : Bool
  effort : Option Effort

def eligible (i : Input) : Prop :=
  i.consent = true ∧ (i.claude = true ∧ i.codex = false ∨ i.claude = false ∧ i.codex = true) ∧ i.supported = true ∧ i.valid = true ∧ (i.claude = true → i.effort = none)

def resolve (e : Option Effort) : Effort := e.getD .medium

-- The selector makes its own decisions; admission is specified independently above.
def select (i : Input) : Option (Route × Effort) :=
  if i.consent && i.supported && i.valid then
    match i.claude, i.codex with
    | true, false => if i.effort == none then some (.claude, resolve i.effort) else none
    | false, true => some (.codex, resolve i.effort)
    | _, _ => none
  else none

def selects (i : Input) (r : Route) : Prop :=
  ∃ e, select i = some (r, e)

theorem selection_iff_consent (i : Input) :
    (∃ r, selects i r) ↔ eligible i := by
  cases i with
  | mk consent claude codex supported valid effort =>
    cases consent <;> cases claude <;> cases codex <;> cases supported <;> cases valid <;> cases effort <;>
      simp [selects, select, eligible]

theorem exclusivity_validity (i : Input) (r : Route) (h : selects i r) :
    i.consent = true ∧ i.supported = true ∧ i.valid = true ∧
    (i.claude = true ∧ i.codex = false ∨ i.claude = false ∧ i.codex = true) := by
  have e := (selection_iff_consent i).mp ⟨r, h⟩
  exact ⟨e.1, e.2.2.1, e.2.2.2.1, e.2.1⟩

theorem route_fidelity (i : Input) (r : Route) (h : selects i r) :
    (r = .claude ∧ i.claude = true ∧ i.codex = false) ∨
    (r = .codex ∧ i.codex = true ∧ i.claude = false) := by
  cases i with
  | mk consent claude codex supported valid effort =>
    cases consent <;> cases claude <;> cases codex <;> cases supported <;> cases valid <;>
      cases effort <;> cases r <;> simp_all [selects, select]

theorem uniqueness (i : Input) (r s : Route) (hr : selects i r) (hs : selects i s) : r = s := by
  rcases hr with ⟨e, he⟩
  rcases hs with ⟨f, hf⟩
  rw [he] at hf
  cases hf
  rfl

theorem claude_explicit_effort_rejected (i : Input) (e : Effort) (h : i.effort = some e) :
    ¬ selects i .claude := by
  cases i with
  | mk consent claude codex supported valid effort =>
    cases consent <;> cases claude <;> cases codex <;> cases supported <;> cases valid <;>
      simp_all [selects, select]

theorem omitted_effort_medium (i : Input) (h : i.effort = none)
    (hs : selects i .codex) : select i = some (.codex, .medium) := by
  cases i with
  | mk consent claude codex supported valid effort =>
    cases consent <;> cases claude <;> cases codex <;> cases supported <;> cases valid <;>
      simp_all [selects, select, resolve]
end Selection
