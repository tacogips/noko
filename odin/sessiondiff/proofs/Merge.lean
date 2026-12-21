-- Ordered merge obligations for odin/sessiondiff.
--
-- Scope: a model of the key-sorted row lists that the production merge walks.
-- Rows are (key, value) pairs and keys are strictly increasing. Theorems:
--   * a key is emitted exactly when the two lists disagree about it,
--   * the merge emits nothing exactly when the two maps agree,
--   * lifted to run flags (definition, policy, terminal and rows), the
--     classification of a valid pair is symmetric, equal exactly when every
--     compared field and every row agree, and an invalid operand never
--     classifies as equal or different.
-- This assumes validated projections. It does not prove Darwin IO or that
-- the Odin code equals this model. The link to production is the native test
-- suite in odin/sessiondiff and the replay of the same decisions in
-- odin/sessiondiff/replay. No `sorry`, no admits, no added axioms.

namespace SessionDiff

abbrev Row := Nat × Nat
abbrev Diff := Nat × Option Nat × Option Nat

/-- Value stored under key `q`, if any. -/
def look : List Row → Nat → Option Nat
  | [], _ => none
  | p :: t, q => if p.1 = q then some p.2 else look t q

/-- Strictly increasing keys. -/
def Sorted : List Row → Prop
  | [] => True
  | p :: t => (∀ x ∈ t, p.1 < x.1) ∧ Sorted t

/-- The ordered merge. Equal keys with equal values emit nothing. -/
def merge : List Row → List Row → List Diff
  | [], [] => []
  | p :: s, [] => (p.1, some p.2, none) :: merge s []
  | [], r :: t => (r.1, none, some r.2) :: merge [] t
  | p :: s, r :: t =>
    if p.1 < r.1 then (p.1, some p.2, none) :: merge s (r :: t)
    else if r.1 < p.1 then (r.1, none, some r.2) :: merge (p :: s) t
    else if p.2 = r.2 then merge s t
    else (p.1, some p.2, some r.2) :: merge s t
termination_by l r => l.length + r.length

theorem len_cons (p : Row) (s : List Row) : (p :: s).length = s.length + 1 := rfl

theorem len_nil : ([] : List Row).length = 0 := rfl

theorem merge_cons_nil (p : Row) (s : List Row) :
    merge (p :: s) [] = (p.1, some p.2, none) :: merge s [] := by
  first
    | (simp [merge]; done)
    | (rw [merge])

theorem merge_nil_cons (r : Row) (t : List Row) :
    merge [] (r :: t) = (r.1, none, some r.2) :: merge [] t := by
  first
    | (simp [merge]; done)
    | (rw [merge])

theorem merge_lt (p r : Row) (s t : List Row) (h : p.1 < r.1) :
    merge (p :: s) (r :: t) = (p.1, some p.2, none) :: merge s (r :: t) := by
  first
    | (simp [merge, h]; done)
    | (rw [merge, if_pos h])

theorem merge_gt (p r : Row) (s t : List Row) (h : r.1 < p.1) :
    merge (p :: s) (r :: t) = (r.1, none, some r.2) :: merge (p :: s) t := by
  have h' : ¬ p.1 < r.1 := by omega
  first
    | (simp [merge, h, h']; done)
    | (rw [merge, if_neg h', if_pos h])

theorem merge_same (p r : Row) (s t : List Row) (hk : p.1 = r.1) (hv : p.2 = r.2) :
    merge (p :: s) (r :: t) = merge s t := by
  have h1 : ¬ p.1 < r.1 := by omega
  have h2 : ¬ r.1 < p.1 := by omega
  first
    | (simp [merge, h1, h2, hv]; done)
    | (rw [merge, if_neg h1, if_neg h2, if_pos hv])

theorem merge_diff (p r : Row) (s t : List Row) (hk : p.1 = r.1) (hv : p.2 ≠ r.2) :
    merge (p :: s) (r :: t) = (p.1, some p.2, some r.2) :: merge s t := by
  have h1 : ¬ p.1 < r.1 := by omega
  have h2 : ¬ r.1 < p.1 := by omega
  first
    | (simp [merge, h1, h2, hv]; done)
    | (rw [merge, if_neg h1, if_neg h2, if_neg hv])

theorem look_hit (p : Row) (s : List Row) (q : Nat) (h : p.1 = q) :
    look (p :: s) q = some p.2 := by
  simp [look, h]

theorem look_miss (p : Row) (s : List Row) (q : Nat) (h : ¬ p.1 = q) :
    look (p :: s) q = look s q := by
  simp [look, h]

/-- Keys below the head of a sorted list are absent. -/
theorem look_below : ∀ (s : List Row) (a q : Nat), (∀ x ∈ s, a < x.1) → q ≤ a → look s q = none
  | [], _, _, _, _ => by simp [look]
  | p :: t, a, q, h, hq => by
    have h1 : a < p.1 := h p (by simp)
    have h2 : ¬ p.1 = q := by omega
    have h3 : look t q = none := look_below t a q (fun x hx => h x (by simp [hx])) hq
    rw [look_miss p t q h2]
    exact h3

theorem ex_cons {α : Type} (P : α → Prop) (a : α) (l : List α) :
    (∃ e, e ∈ a :: l ∧ P e) ↔ P a ∨ ∃ e, e ∈ l ∧ P e := by
  constructor
  · rintro ⟨e, he, hp⟩
    rcases List.mem_cons.mp he with h | h
    · subst h
      exact Or.inl hp
    · exact Or.inr ⟨e, h, hp⟩
  · rintro (h | ⟨e, he, hp⟩)
    · exact ⟨a, by simp, h⟩
    · exact ⟨e, by simp [he], hp⟩

/-- A key is emitted exactly when the lists disagree about it. -/
theorem merge_keys (n : Nat) : ∀ (l r : List Row), l.length + r.length ≤ n → Sorted l → Sorted r →
    ∀ q, (∃ e, e ∈ merge l r ∧ e.1 = q) ↔ look l q ≠ look r q := by
  induction n with
  | zero =>
    intro l r hn _ _ q
    cases l with
    | nil =>
      cases r with
      | nil => simp [merge, look]
      | cons r t =>
        exfalso
        have := len_cons r t
        have := len_nil
        omega
    | cons p s =>
      exfalso
      have := len_cons p s
      omega
  | succ n ih =>
    intro l r hn hl hr q
    cases l with
    | nil =>
      cases r with
      | nil => simp [merge, look]
      | cons r t =>
        have hr' : (∀ x ∈ t, r.1 < x.1) ∧ Sorted t := hr
        have e1 := len_cons r t
        have e0 := len_nil
        have ih' := ih [] t (by omega) trivial hr'.2 q
        rw [merge_nil_cons, ex_cons, ih']
        by_cases h : r.1 = q
        · rw [look_hit r t q h]
          simp [look, h]
        · rw [look_miss r t q h]
          simp [look, h]
    | cons p s =>
      have hl' : (∀ x ∈ s, p.1 < x.1) ∧ Sorted s := hl
      have e1 := len_cons p s
      cases r with
      | nil =>
        have e0 := len_nil
        have ih' := ih s [] (by omega) hl'.2 trivial q
        rw [merge_cons_nil, ex_cons, ih']
        by_cases h : p.1 = q
        · rw [look_hit p s q h]
          simp [look, h]
        · rw [look_miss p s q h]
          simp [look, h]
      | cons r t =>
        have hr' : (∀ x ∈ t, r.1 < x.1) ∧ Sorted t := hr
        have e2 := len_cons r t
        by_cases hlt : p.1 < r.1
        · have ih' := ih s (r :: t) (by omega) hl'.2 hr q
          rw [merge_lt p r s t hlt, ex_cons, ih']
          by_cases h : p.1 = q
          · have hn' : look (r :: t) q = none :=
              look_below (r :: t) p.1 q
                (fun x hx => by
                  rcases List.mem_cons.mp hx with h1 | h1
                  · subst h1
                    exact hlt
                  · have := hr'.1 x h1
                    omega)
                (by omega)
            rw [look_hit p s q h, hn']
            simp [h]
          · rw [look_miss p s q h]
            simp [h]
        · by_cases hgt : r.1 < p.1
          · have ih' := ih (p :: s) t (by omega) hl hr'.2 q
            rw [merge_gt p r s t hgt, ex_cons, ih']
            by_cases h : r.1 = q
            · have hn' : look (p :: s) q = none :=
                look_below (p :: s) r.1 q
                  (fun x hx => by
                    rcases List.mem_cons.mp hx with h1 | h1
                    · subst h1
                      exact hgt
                    · have := hl'.1 x h1
                      omega)
                  (by omega)
              rw [hn', look_hit r t q h]
              simp [h]
            · rw [look_miss r t q h]
              simp [h]
          · have hk : p.1 = r.1 := by omega
            have ih' := ih s t (by omega) hl'.2 hr'.2 q
            by_cases hv : p.2 = r.2
            · rw [merge_same p r s t hk hv, ih']
              by_cases h : p.1 = q
              · have hs : look s q = none := look_below s p.1 q hl'.1 (by omega)
                have ht : look t q = none := look_below t r.1 q hr'.1 (by omega)
                rw [look_hit p s q h, look_hit r t q (by omega), hs, ht]
                simp [hv]
              · rw [look_miss p s q h, look_miss r t q (by omega)]
            · rw [merge_diff p r s t hk hv, ex_cons, ih']
              by_cases h : p.1 = q
              · rw [look_hit p s q h, look_hit r t q (by omega)]
                simp [h, hv]
              · rw [look_miss p s q h, look_miss r t q (by omega)]
                simp [h]

/-- The merge emits nothing exactly when the two maps agree. -/
theorem merge_empty_iff (l r : List Row) (hl : Sorted l) (hr : Sorted r) :
    merge l r = [] ↔ ∀ q, look l q = look r q := by
  have key := merge_keys (l.length + r.length) l r (Nat.le_refl _) hl hr
  constructor
  · intro h q
    apply Classical.byContradiction
    intro hne
    obtain ⟨e, he, _⟩ := (key q).mpr hne
    rw [h] at he
    exact absurd he (by simp)
  · intro h
    cases hm : merge l r with
    | nil => rfl
    | cons e es =>
      exfalso
      have hex : ∃ x, x ∈ merge l r ∧ x.1 = e.1 := ⟨e, by rw [hm]; simp, rfl⟩
      exact ((key e.1).mp hex) (h e.1)

/-- The run flags that equality may depend on. IDs, revisions and chains are absent. -/
structure Run where
  definition : Nat
  policy : Nat
  terminal : Nat
  rows : List Row

inductive Verdict where
  | equal
  | different

/-- Every compared field and every aligned row agree. -/
def agree (a b : Run) : Prop :=
  a.definition = b.definition ∧ a.policy = b.policy ∧ a.terminal = b.terminal ∧ merge a.rows b.rows = []

instance (a b : Run) : Decidable (agree a b) :=
  inferInstanceAs (Decidable (a.definition = b.definition ∧ a.policy = b.policy ∧
    a.terminal = b.terminal ∧ merge a.rows b.rows = []))

/-- An operand that failed confirmation is `none` and never classifies. -/
def classify : Option Run → Option Run → Option Verdict
  | some a, some b => some (if agree a b then Verdict.equal else Verdict.different)
  | _, _ => none

theorem invalid_left (b : Option Run) : classify none b = none := by
  cases b <;> first | rfl | simp [classify]

theorem invalid_right (a : Option Run) : classify a none = none := by
  cases a <;> first | rfl | simp [classify]

theorem classified_operands_are_valid (a b : Option Run) (v : Verdict)
    (h : classify a b = some v) : a ≠ none ∧ b ≠ none := by
  cases a <;> cases b <;> simp_all [classify]

theorem classify_equal_iff (a b : Run) :
    classify (some a) (some b) = some Verdict.equal ↔ agree a b := by
  show (some (if agree a b then Verdict.equal else Verdict.different) = some Verdict.equal) ↔ agree a b
  by_cases h : agree a b
  · simp [h]
  · simp [h]

theorem classify_different_iff (a b : Run) :
    classify (some a) (some b) = some Verdict.different ↔ ¬ agree a b := by
  show (some (if agree a b then Verdict.equal else Verdict.different) = some Verdict.different) ↔ ¬ agree a b
  by_cases h : agree a b
  · simp [h]
  · simp [h]

/-- For validated sorted rows, equal means every field and every key's value agree. -/
theorem equal_iff_maps (a b : Run) (ha : Sorted a.rows) (hb : Sorted b.rows) :
    classify (some a) (some b) = some Verdict.equal ↔
      (a.definition = b.definition ∧ a.policy = b.policy ∧ a.terminal = b.terminal ∧
        ∀ q, look a.rows q = look b.rows q) := by
  rw [classify_equal_iff]
  unfold agree
  rw [merge_empty_iff a.rows b.rows ha hb]

/-- Swapping operands preserves equality. -/
theorem equal_swap (a b : Run) (ha : Sorted a.rows) (hb : Sorted b.rows) :
    classify (some a) (some b) = some Verdict.equal ↔
      classify (some b) (some a) = some Verdict.equal := by
  rw [equal_iff_maps a b ha hb, equal_iff_maps b a hb ha]
  constructor
  · rintro ⟨h1, h2, h3, h4⟩
    exact ⟨h1.symm, h2.symm, h3.symm, fun q => (h4 q).symm⟩
  · rintro ⟨h1, h2, h3, h4⟩
    exact ⟨h1.symm, h2.symm, h3.symm, fun q => (h4 q).symm⟩

end SessionDiff
