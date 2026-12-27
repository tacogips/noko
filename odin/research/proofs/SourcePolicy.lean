import Lean

namespace SourcePolicy

abbrev Topic := Nat

def eligible (chosen general : Topic) (hits : List Topic) : Prop :=
  ∀ id ∈ hits, id = chosen ∨ id = general

def required (chosen : Topic) (hits : List Topic) (id : Topic) : Prop :=
  id = chosen ∨ id ∈ hits

def selectGeneral (chosen general : Topic) (initial : Bool) (hits : List Topic) : Bool :=
  hits.foldl (fun kept id => kept || (id != chosen && id == general)) initial

def represents (chosen general : Topic) (kept : Bool) (id : Topic) : Prop :=
  id = chosen ∨ (kept = true ∧ id = general)

theorem fold_represents (chosen general : Topic) (hits : List Topic)
    (valid : eligible chosen general hits) (initial : Bool) (id : Topic) :
    represents chosen general (selectGeneral chosen general initial hits) id ↔
      required chosen hits id ∨ (initial = true ∧ id = general) := by
  induction hits generalizing initial with
  | nil => simp [selectGeneral, represents, required]
  | cons head tail ih =>
    have headValid := valid head (by simp)
    have tailValid : eligible chosen general tail := by
      intro x hx
      exact valid x (by simp [hx])
    change represents chosen general
      (selectGeneral chosen general (initial || (head != chosen && head == general)) tail) id ↔ _
    rw [ih tailValid]
    simp only [required, List.mem_cons, Bool.or_eq_true, Bool.and_eq_true,
      bne_iff_ne, beq_iff_eq]
    rcases headValid with h | h
    · subst head
      simp
    · subst head
      by_cases alias : general = chosen
      · subst general
        simp
      · simp [alias]
        grind

theorem selection_exact (chosen general : Topic) (hits : List Topic)
    (valid : eligible chosen general hits) (id : Topic) :
    represents chosen general (selectGeneral chosen general false hits) id ↔
      required chosen hits id := by
  simpa using fold_represents chosen general hits valid false id

theorem alias_has_one_slot (chosen : Topic) (hits : List Topic) :
    selectGeneral chosen chosen false hits = false := by
  have unchanged (initial : Bool) :
      selectGeneral chosen chosen initial hits = initial := by
    induction hits generalizing initial with
    | nil => rfl
    | cons head tail ih =>
      change selectGeneral _ _ _ tail = _
      rw [ih]
      by_cases h : head = chosen <;> simp [h]
  exact unchanged false

theorem empty_requires_chosen (chosen id : Topic) :
    required chosen [] id ↔ id = chosen := by simp [required]

structure Fact where
  owner : Nat
  id : Topic
  active : Bool
  revision : Nat
  deriving DecidableEq

-- Lookup represents a unique observed row, with missing or duplicate rows
-- represented by none. The native adapter supplies this observation.
def tupleMatches (owner : Nat) (id : Topic) (before : Fact) (after : Option Fact) : Bool :=
  owner != 0 && before.owner == owner && before.id == id && before.active &&
    before.revision != 0 && after == some before

def validate (complete : Bool) (original current owner : Nat) (chosen general : Topic)
    (chosenFact generalFact : Fact) (kept : Bool) (lookup : Topic → Option Fact) : Bool :=
  complete && original == current && tupleMatches owner chosen chosenFact (lookup chosen) &&
    (!kept || tupleMatches owner general generalFact (lookup general))

theorem validation_exact (complete : Bool) (original current owner : Nat) (chosen general : Topic)
    (chosenFact generalFact : Fact) (kept : Bool) (lookup : Topic → Option Fact)
    (distinct : kept = true → general ≠ chosen) :
    validate complete original current owner chosen general chosenFact generalFact kept lookup = true ↔
      complete = true ∧ original = current ∧
      ∀ id, represents chosen general kept id →
        let fact := if id = chosen then chosenFact else generalFact
        owner ≠ 0 ∧ fact.owner = owner ∧ fact.id = id ∧ fact.active = true ∧
          fact.revision ≠ 0 ∧ lookup id = some fact := by
  simp only [validate, tupleMatches, Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq,
    bne_iff_ne]
  constructor
  · intro h
    refine ⟨by grind, by grind, ?_⟩
    intro id member
    rcases member with hId | ⟨hKept, hId⟩
    · subst id
      simp
      grind
    · subst id
      simp [distinct hKept]
      grind
  · rintro ⟨ready, identity, requiredFacts⟩
    have c := requiredFacts chosen (Or.inl rfl)
    simp at c
    by_cases keep : kept = true
    · have g := requiredFacts general (Or.inr ⟨keep, rfl⟩)
      simp [distinct keep] at g
      grind
    · have noKeep : kept = false := by cases kept <;> simp_all
      grind

theorem changed_revision_rejected (complete : Bool) (original current owner : Nat)
    (chosen general : Topic) (chosenFact generalFact : Fact) (kept : Bool)
    (lookup : Topic → Option Fact) (distinct : kept = true → general ≠ chosen)
    (id : Topic) (row : Fact) (member : represents chosen general kept id)
    (observed : lookup id = some row)
    (changed : row.revision ≠ (if id = chosen then chosenFact else generalFact).revision) :
    validate complete original current owner chosen general chosenFact generalFact kept lookup = false := by
  cases checked : validate complete original current owner chosen general chosenFact generalFact kept lookup
  · rfl
  · have accepted := (validation_exact _ _ _ _ _ _ _ _ _ _ distinct).mp checked
    have exactRow := (accepted.2.2 id member).2.2.2.2.2
    rw [observed] at exactRow
    cases exactRow
    exact (changed rfl).elim

theorem unrelated_invariant (complete : Bool) (original current owner : Nat)
    (chosen general : Topic) (chosenFact generalFact : Fact) (kept : Bool)
    (left right : Topic → Option Fact)
    (same : ∀ id, represents chosen general kept id → left id = right id) :
    validate complete original current owner chosen general chosenFact generalFact kept left =
    validate complete original current owner chosen general chosenFact generalFact kept right := by
  unfold validate
  rw [same chosen (Or.inl rfl)]
  cases kept
  · simp
  · rw [same general (Or.inr ⟨rfl, rfl⟩)]

end SourcePolicy
