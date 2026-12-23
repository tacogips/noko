-- Proofs for the pure decisions of `odin/nodecatalog` over byte strings.
--   1. The query predicate is exactly contiguous occurrence.
--   2. A registry ID is eligible only with an empty query or an exact package name.
--   3. Ordered insertion keeps a strict order, preserves membership and so
--      collapses equal IDs. The built rows are exactly the eligible set.
--   4. Metadata sources alone never grant execution.
-- File access, decoding and the command line are tested separately.

namespace Nodecatalog

/-! ## Byte order -/

def lt : List Nat → List Nat → Bool
  | [], [] => false
  | [], _ :: _ => true
  | _ :: _, [] => false
  | a :: xs, b :: ys => if a < b then true else if b < a then false else lt xs ys

theorem lt_cons (a b : Nat) (xs ys : List Nat) :
    lt (a :: xs) (b :: ys) = true ↔ a < b ∨ (a = b ∧ lt xs ys = true) := by
  simp only [lt]
  split
  · rename_i h
    exact ⟨fun _ => Or.inl h, fun _ => rfl⟩
  · rename_i h
    split
    · rename_i h'
      constructor
      · intro hf
        exact absurd hf Bool.false_ne_true
      · intro hr
        cases hr with
        | inl x => exact absurd x h
        | inr x =>
          have := x.1
          omega
    · rename_i h'
      have e : a = b := by omega
      constructor
      · intro ht
        exact Or.inr ⟨e, ht⟩
      · intro hr
        cases hr with
        | inl x => exact absurd x h
        | inr x => exact x.2

theorem lt_irrefl : ∀ l : List Nat, lt l l = false
  | [] => rfl
  | a :: xs => by
    cases h : lt (a :: xs) (a :: xs) with
    | false => rfl
    | true =>
      cases (lt_cons a a xs xs).mp h with
      | inl x => exact absurd x (Nat.lt_irrefl a)
      | inr x =>
        have ih := lt_irrefl xs
        rw [x.2] at ih
        exact ih

theorem lt_trans : ∀ x y z : List Nat, lt x y = true → lt y z = true → lt x z = true
  | [], [], _, h, _ => by simp [lt] at h
  | [], _ :: _, [], _, h => by simp [lt] at h
  | [], _ :: _, _ :: _, _, _ => rfl
  | _ :: _, [], _, h, _ => by simp [lt] at h
  | _ :: _, _ :: _, [], _, h => by simp [lt] at h
  | a :: xs, b :: ys, c :: zs, h1, h2 => by
    rw [lt_cons] at h1 h2 ⊢
    cases h1 with
    | inl p =>
      cases h2 with
      | inl q => exact Or.inl (Nat.lt_trans p q)
      | inr q =>
        have := q.1
        exact Or.inl (by omega)
    | inr p =>
      cases h2 with
      | inl q =>
        have := p.1
        exact Or.inl (by omega)
      | inr q => exact Or.inr ⟨p.1.trans q.1, lt_trans xs ys zs p.2 q.2⟩

theorem lt_total : ∀ x y : List Nat, lt x y = false → x ≠ y → lt y x = true
  | [], [], _, h => absurd rfl h
  | [], _ :: _, h, _ => by simp [lt] at h
  | _ :: _, [], _, _ => rfl
  | a :: xs, b :: ys, h, ne => by
    rw [lt_cons]
    by_cases hab : a < b
    · have t : lt (a :: xs) (b :: ys) = true := (lt_cons a b xs ys).mpr (Or.inl hab)
      rw [t] at h
      cases h
    · by_cases hba : b < a
      · exact Or.inl hba
      · have e : a = b := by omega
        refine Or.inr ⟨e.symm, lt_total xs ys ?_ ?_⟩
        · cases ht : lt xs ys with
          | false => rfl
          | true =>
            have t : lt (a :: xs) (b :: ys) = true := (lt_cons a b xs ys).mpr (Or.inr ⟨e, ht⟩)
            rw [t] at h
            cases h
        · intro same
          exact ne (by rw [e, same])

/-! ## Ordered insertion -/

def ins (x : List Nat) : List (List Nat) → List (List Nat)
  | [] => [x]
  | y :: ys => if lt x y then x :: y :: ys else if x = y then y :: ys else y :: ins x ys

def Sorted : List (List Nat) → Prop
  | [] => True
  | y :: ys => (∀ z ∈ ys, lt y z = true) ∧ Sorted ys

theorem mem_ins (x z : List Nat) : ∀ l, z ∈ ins x l ↔ z = x ∨ z ∈ l
  | [] => by simp [ins]
  | y :: ys => by
    simp only [ins]
    split
    · exact List.mem_cons
    · split
      · rename_i h
        constructor
        · intro m
          exact Or.inr m
        · intro m
          cases m with
          | inl e => exact List.mem_cons.mpr (Or.inl (e.trans h))
          | inr m => exact m
      · rw [List.mem_cons, mem_ins x z ys, List.mem_cons]
        exact
          ⟨fun h => h.elim (fun a => Or.inr (Or.inl a)) (fun r => r.elim Or.inl (fun b => Or.inr (Or.inr b))),
            fun h => h.elim (fun a => Or.inr (Or.inl a)) (fun r => r.elim Or.inl (fun b => Or.inr (Or.inr b)))⟩

theorem ins_sorted (x : List Nat) : ∀ l, Sorted l → Sorted (ins x l)
  | [], _ => by
    refine ⟨?_, trivial⟩
    intro z m
    cases m
  | y :: ys, h => by
    simp only [ins]
    split
    · rename_i hxy
      refine ⟨?_, h⟩
      intro z m
      cases List.mem_cons.mp m with
      | inl e =>
        rw [e]
        exact hxy
      | inr m => exact lt_trans x y z hxy (h.1 z m)
    · rename_i hxy
      split
      · exact h
      · rename_i ne
        refine ⟨?_, ins_sorted x ys h.2⟩
        intro z m
        cases (mem_ins x z ys).mp m with
        | inl e =>
          rw [e]
          have low : lt x y = false := by
            cases hb : lt x y with
            | false => rfl
            | true => exact absurd hb hxy
          exact lt_total x y low ne
        | inr m => exact h.1 z m

theorem sorted_head_distinct (y : List Nat) (ys : List (List Nat)) (h : Sorted (y :: ys)) : y ∉ ys := by
  intro m
  have bad := h.1 y m
  rw [lt_irrefl] at bad
  cases bad

def build : List (List Nat) → List (List Nat)
  | [] => []
  | x :: xs => ins x (build xs)

theorem build_sorted : ∀ l, Sorted (build l)
  | [] => trivial
  | x :: xs => ins_sorted x (build xs) (build_sorted xs)

theorem mem_build (z : List Nat) : ∀ l, z ∈ build l ↔ z ∈ l
  | [] => Iff.rfl
  | x :: xs => by
    simp only [build]
    rw [mem_ins, mem_build z xs, List.mem_cons]

theorem rows_are_eligible_set (p : List Nat → Bool) (ids : List (List Nat)) (z : List Nat) :
    z ∈ build (ids.filter p) ↔ z ∈ ids ∧ p z = true := by
  rw [mem_build, List.mem_filter]

/-! ## Query and package guard -/

def startsWith : List Nat → List Nat → Bool
  | [], _ => true
  | _ :: _, [] => false
  | q :: qs, s :: ss => q == s && startsWith qs ss

def occurs (q : List Nat) : List Nat → Bool
  | [] => startsWith q []
  | s :: ss => startsWith q (s :: ss) || occurs q ss

theorem startsWith_iff : ∀ q s : List Nat, startsWith q s = true ↔ ∃ t, s = q ++ t
  | [], s => by simp [startsWith]
  | _ :: _, [] => by simp [startsWith]
  | q :: qs, s :: ss => by
    simp only [startsWith, Bool.and_eq_true, beq_iff_eq, List.cons_append, List.cons.injEq]
    rw [startsWith_iff qs ss]
    constructor
    · intro h
      obtain ⟨e, t, ht⟩ := h
      exact ⟨t, e.symm, ht⟩
    · intro h
      obtain ⟨t, e, ht⟩ := h
      exact ⟨e.symm, t, ht⟩

theorem occurs_iff (q : List Nat) : ∀ s : List Nat, occurs q s = true ↔ ∃ a b, s = a ++ q ++ b
  | [] => by
    simp only [occurs]
    rw [startsWith_iff]
    constructor
    · intro ⟨t, h⟩
      exact ⟨[], t, h⟩
    · intro ⟨a, b, h⟩
      cases a with
      | nil => exact ⟨b, h⟩
      | cons _ _ => cases h
  | c :: s => by
    simp only [occurs, Bool.or_eq_true]
    rw [startsWith_iff, occurs_iff q s]
    constructor
    · intro h
      cases h with
      | inl h =>
        obtain ⟨t, ht⟩ := h
        exact ⟨[], t, ht⟩
      | inr h =>
        obtain ⟨a, b, hab⟩ := h
        exact ⟨c :: a, b, by simp [hab]⟩
    · intro ⟨a, b, h⟩
      cases a with
      | nil => exact Or.inl ⟨b, h⟩
      | cons x xs =>
        injection h with _ tail
        exact Or.inr ⟨xs, b, tail⟩

def eligible (q name id : List Nat) : Bool :=
  q.isEmpty || (name == q && occurs q id)

theorem eligible_iff (q name id : List Nat) :
    eligible q name id = true ↔ q = [] ∨ (name = q ∧ ∃ a b, id = a ++ q ++ b) := by
  simp only [eligible, Bool.or_eq_true, Bool.and_eq_true, beq_iff_eq, List.isEmpty_iff, occurs_iff]

/-! ## Support -/

inductive Source where
  | builtin | user | project | store | registry
  deriving DecidableEq

def executable (s : List Source) : Bool := s.any (· == Source.builtin)

theorem metadata_never_executes (s : List Source) (h : Source.builtin ∉ s) : executable s = false := by
  cases hs : executable s with
  | false => rfl
  | true =>
    obtain ⟨x, member, isBuiltin⟩ := List.any_eq_true.mp hs
    have e : x = Source.builtin := eq_of_beq isBuiltin
    exact absurd (e ▸ member) h

theorem merge_keeps_witness (a b : List Source) :
    executable (a ++ b) = (executable a || executable b) :=
  List.any_append

/-! ## Vectors shared with the Odin tests: "ass", "pass", "Pass", "ail", "mail" -/

example : occurs [97, 115, 115] [112, 97, 115, 115] = true := rfl
example : occurs [80, 97, 115, 115] [112, 97, 115, 115] = false := rfl
example : occurs [] [112] = true := rfl
example : eligible [97, 105, 108] [109, 97, 105, 108] [109, 97, 105, 108] = false := rfl
example : eligible [109, 97, 105, 108] [109, 97, 105, 108] [47, 109, 97, 105, 108] = true := rfl
example : lt [90] [97] = true := rfl
example : lt [122] [195, 169] = true := rfl
example : executable [Source.user, Source.registry] = false := rfl

end Nodecatalog
