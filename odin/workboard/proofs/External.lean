-- Obligations for external references and filtered lists.
--
-- A reference key is the sequence task, kind, target bytes, compared
-- lexicographically. This is the order of the production table. The theorems
-- cover exact membership, kind separation, sorted uniqueness, duplicate and
-- refusal identity, one version step without overflow, the list selection over
-- every placement and the publication rule at the rename. Codec, syscall and
-- memory behavior are established by native tests. No added axioms.

namespace BoardExternal

def code (task kind : Nat) (bytes : List Nat) : List Nat := task :: kind :: bytes

def blt : List Nat → List Nat → Bool
  | [], [] => false
  | [], _ :: _ => true
  | _ :: _, [] => false
  | a :: as, b :: bs => decide (a < b) || (decide (a = b) && blt as bs)

theorem blt_irrefl : ∀ a, blt a a = false
  | [] => rfl
  | a :: as => by simp [blt, blt_irrefl as]

theorem blt_trans : ∀ a b c, blt a b = true → blt b c = true → blt a c = true
  | [], [], _, h, _ => by simp [blt] at h
  | [], _ :: _, [], _, h => by simp [blt] at h
  | [], _ :: _, _ :: _, _, _ => rfl
  | _ :: _, [], _, h, _ => by simp [blt] at h
  | _ :: _, _ :: _, [], _, h => by simp [blt] at h
  | a :: as, b :: bs, c :: cs, h1, h2 => by
      simp only [blt, Bool.or_eq_true, Bool.and_eq_true, decide_eq_true_eq] at h1 h2 ⊢
      cases h1 with
      | inl h1 =>
        cases h2 with
        | inl h2 => exact Or.inl (Nat.lt_trans h1 h2)
        | inr h2 => exact Or.inl (by have := h2.1; omega)
      | inr h1 =>
        cases h2 with
        | inl h2 => exact Or.inl (by have := h1.1; omega)
        | inr h2 => exact Or.inr ⟨h1.1.trans h2.1, blt_trans as bs cs h1.2 h2.2⟩

theorem blt_total : ∀ a b, blt a b = false → a ≠ b → blt b a = true
  | [], [], _, ne => absurd rfl ne
  | [], _ :: _, h, _ => by simp [blt] at h
  | _ :: _, [], _, _ => rfl
  | a :: as, b :: bs, h, ne => by
      simp only [blt, Bool.or_eq_false_iff, Bool.and_eq_false_imp, decide_eq_false_iff_not,
        decide_eq_true_eq] at h
      simp only [blt, Bool.or_eq_true, Bool.and_eq_true, decide_eq_true_eq]
      by_cases hab : a = b
      · have tail : as ≠ bs := fun e => ne (by rw [hab, e])
        exact Or.inr ⟨hab.symm, blt_total as bs (h.2 hab) tail⟩
      · exact Or.inl (by have := h.1; omega)

/-- Sorted insertion that leaves an existing key alone. -/
def place (k : List Nat) : List (List Nat) → List (List Nat)
  | [] => [k]
  | x :: xs => if k = x then x :: xs else if blt k x then k :: x :: xs else x :: place k xs

def Sorted (l : List (List Nat)) : Prop := l.Pairwise (fun a b => blt a b = true)

theorem mem_place (y k : List Nat) : ∀ l, y ∈ place k l ↔ y = k ∨ y ∈ l
  | [] => by simp [place]
  | x :: xs => by
      unfold place
      by_cases h : k = x
      · rw [h]
        split
        next => exact ⟨Or.inr, fun m => m.elim (fun e => by simp [e]) id⟩
        next ne => exact absurd rfl ne
      · by_cases hlt : blt k x = true
        · simp [h, hlt]
        · simp only [h, hlt, Bool.false_eq_true, ite_false, List.mem_cons, mem_place y k xs]
          exact or_left_comm

theorem place_sorted (k : List Nat) : ∀ l, Sorted l → Sorted (place k l)
  | [], _ => by simp [Sorted, place]
  | x :: xs, s => by
      have head := (List.pairwise_cons.mp s).1
      have tail := (List.pairwise_cons.mp s).2
      unfold place
      by_cases h : k = x
      · simpa [h] using s
      · by_cases hlt : blt k x = true
        · simp only [h, hlt, ite_false, ite_true]
          refine List.pairwise_cons.mpr ⟨?_, s⟩
          intro y m
          cases List.mem_cons.mp m with
          | inl e => rw [e]; exact hlt
          | inr m => exact blt_trans _ _ _ hlt (head y m)
        · simp only [h, hlt, ite_false]
          refine List.pairwise_cons.mpr ⟨?_, place_sorted k xs tail⟩
          intro y m
          cases (mem_place y k xs).mp m with
          | inl e =>
            rw [e]
            exact blt_total k x (by simpa using hlt) h
          | inr m => exact head y m

theorem sorted_unique (l : List (List Nat)) (s : Sorted l) : l.Nodup :=
  List.Pairwise.imp (fun {a b} h e => by
    subst e
    rw [blt_irrefl] at h
    cases h) s

theorem kinds_separate (task : Nat) (bytes : List Nat) : code task 1 bytes ≠ code task 2 bytes := by
  simp [code]

def maxVersion : Nat := 18446744073709551615

structure Board where
  ver : Nat
  refs : List (List Nat)

def edit (s : Board) (expected : Nat) (admitted : Bool) (k : List Nat) : Board :=
  if expected = s.ver ∧ s.ver < maxVersion ∧ admitted = true then
    if k ∈ s.refs then s else ⟨s.ver + 1, place k s.refs⟩
  else s

theorem refusal_identity (s : Board) (expected : Nat) (admitted : Bool) (k : List Nat)
    (h : ¬(expected = s.ver ∧ s.ver < maxVersion ∧ admitted = true)) :
    edit s expected admitted k = s := by
  unfold edit
  split
  next hc => exact absurd hc h
  next => rfl

theorem duplicate_identity (s : Board) (expected : Nat) (admitted : Bool) (k : List Nat)
    (m : k ∈ s.refs) : edit s expected admitted k = s := by
  unfold edit
  simp only [m, ite_true, ite_self]

theorem fresh_step (s : Board) (k : List Nat) (room : s.ver < maxVersion) (fresh : k ∉ s.refs) :
    (edit s s.ver true k).ver = s.ver + 1 ∧ (edit s s.ver true k).ver ≤ maxVersion ∧
    ∀ y, y ∈ (edit s s.ver true k).refs ↔ y = k ∨ y ∈ s.refs := by
  have r : edit s s.ver true k = ⟨s.ver + 1, place k s.refs⟩ := by simp [edit, room, fresh]
  rw [r]
  exact ⟨rfl, room, fun y => mem_place y k s.refs⟩

structure Item where
  topic : Nat
  status : Nat
  -- Every placement, primary and secondary.
  parents : List Nat

def selected (topic : Nat) (parent status : Option Nat) (i : Item) : Bool :=
  decide (i.topic = topic) &&
  (match parent with
    | none => true
    | some p => decide (p ∈ i.parents)) &&
  (match status with
    | none => true
    | some w => decide (i.status = w))

theorem selection_iff (topic : Nat) (parent status : Option Nat) (i : Item) :
    selected topic parent status i = true ↔
      i.topic = topic ∧ (∀ p, parent = some p → p ∈ i.parents) ∧
      (∀ w, status = some w → i.status = w) := by
  cases parent <;> cases status <;> simp [selected, and_assoc]

theorem filtered_exact (topic : Nat) (parent status : Option Nat) (items : List Item) (i : Item) :
    i ∈ items.filter (selected topic parent status) ↔
      i ∈ items ∧ selected topic parent status i = true :=
  List.mem_filter

/-- The committed image after a failure at a numbered boundary. Zero is none. -/
def visible (cut : Nat) (old new : Board) : Board := if 1 ≤ cut ∧ cut ≤ 4 then old else new

theorem before_rename_keeps_old (cut : Nat) (old new : Board) (lo : 1 ≤ cut) (hi : cut ≤ 4) :
    visible cut old new = old := by
  unfold visible
  split
  next => rfl
  next h => exact absurd ⟨lo, hi⟩ h

theorem rename_shows_whole (cut : Nat) (old new : Board) (after : 5 ≤ cut) :
    visible cut old new = new := by
  unfold visible
  split
  next h => exact absurd h.2 (by omega)
  next => rfl

theorem never_partial (cut : Nat) (old new : Board) :
    visible cut old new = old ∨ visible cut old new = new := by
  unfold visible
  split
  next => exact Or.inl rfl
  next => exact Or.inr rfl

example : place (code 1 1 [2]) [code 1 2 [1]] = [code 1 1 [2], code 1 2 [1]] := by decide
example : place (code 1 1 [2]) [code 1 1 [2]] = [code 1 1 [2]] := by decide
example : (edit ⟨maxVersion, []⟩ maxVersion true [1]).ver = maxVersion := by decide
example : (edit ⟨0, []⟩ 0 true [1]).ver = 1 := by decide
example : selected 1 (some 7) none ⟨1, 0, [3, 7]⟩ = true := by decide
example : selected 1 (some 7) (some 2) ⟨1, 0, [3, 7]⟩ = false := by decide

end BoardExternal
