/-! The greedy split of `odin/datastep/batch.odin` `batch_plan`, over the encoded
size of each item. A batch closes when it holds `size` items, or when the next
item would push `[a,b]` over `limit` bytes. An item that cannot fit alone
refuses the whole input. `check.py pure` compares `batch_plan` with an
independent copy of this rule; nothing else connects the theorems to the code. -/

namespace Batch

def total : List Nat → Nat
  | [] => 0
  | x :: xs => x + total xs

/-- Bytes of one batch as a JSON array: two brackets, the items and the commas. -/
def cost (b : List Nat) : Nat := 2 + total b + (b.length - 1)

def go (size limit : Nat) : List Nat → List Nat → Option (List (List Nat))
  | cur, [] => some (if cur = [] then [] else [cur])
  | cur, x :: xs =>
    if limit < x + 2 then none
    else if cur.length = size ∨ (cur ≠ [] ∧ limit < cost cur + 1 + x) then
      (go size limit [x] xs).map (fun rest => cur :: rest)
    else go size limit (cur ++ [x]) xs

def plan (size limit : Nat) (xs : List Nat) : Option (List (List Nat)) :=
  go size limit [] xs

def Fits (size limit : Nat) (b : List Nat) : Prop :=
  b ≠ [] ∧ b.length ≤ size ∧ cost b ≤ limit

theorem total_append (a b : List Nat) : total (a ++ b) = total a + total b := by
  induction a with
  | nil => simp [total]
  | cons x a ih => simp [total, ih, Nat.add_assoc]

theorem cost_push (cur : List Nat) (x : Nat) (h : cur ≠ []) :
    cost (cur ++ [x]) = cost cur + 1 + x := by
  have hl : 0 < cur.length := List.length_pos_iff.mpr h
  simp only [cost, total_append, total, List.length_append, List.length_cons, List.length_nil]
  omega

theorem go_flatten (size limit : Nat) (xs : List Nat) :
    ∀ cur bs, go size limit cur xs = some bs → bs.flatten = cur ++ xs := by
  induction xs with
  | nil =>
    intro cur bs h
    simp only [go, Option.some.injEq] at h
    subst h
    by_cases hc : cur = []
    · simp [hc]
    · simp [hc]
  | cons x xs ih =>
    intro cur bs h
    simp only [go] at h
    split at h
    · simp at h
    · split at h
      · rw [Option.map_eq_some_iff] at h
        obtain ⟨rest, hrest, hb⟩ := h
        subst hb
        rw [List.flatten_cons, ih _ _ hrest]
        simp
      · rw [ih _ _ h]
        simp

theorem go_fits (size limit : Nat) (hs : 1 ≤ size) (xs : List Nat) :
    ∀ cur bs, (cur = [] ∨ Fits size limit cur) → go size limit cur xs = some bs →
      ∀ b ∈ bs, Fits size limit b := by
  induction xs with
  | nil =>
    intro cur bs hc h b hb
    simp only [go, Option.some.injEq] at h
    subst h
    by_cases he : cur = []
    · simp [he] at hb
    · simp [he] at hb
      subst hb
      cases hc with
      | inl h0 => exact absurd h0 he
      | inr h1 => exact h1
  | cons x xs ih =>
    intro cur bs hc h b hb
    simp only [go] at h
    split at h
    · simp at h
    · rename_i hx
      have single : Fits size limit [x] := by
        refine ⟨by simp, by simpa using hs, ?_⟩
        simp only [cost, total, List.length_cons, List.length_nil]
        omega
      split at h
      · rename_i hclose
        rw [Option.map_eq_some_iff] at h
        obtain ⟨rest, hrest, hbs⟩ := h
        subst hbs
        cases List.mem_cons.mp hb with
        | inl hcur =>
          cases hc with
          | inr h1 => rw [hcur]; exact h1
          | inl h0 =>
            -- An empty batch is never closed.
            rcases hclose with hl | ⟨hne, _⟩
            · rw [h0, List.length_nil] at hl
              omega
            · exact absurd h0 hne
        | inr hlater => exact ih _ _ (Or.inr single) hrest b hlater
      · rename_i hopen
        refine ih _ _ (Or.inr ?_) h b hb
        by_cases he : cur = []
        · rw [he, List.nil_append]
          exact single
        · cases hc with
          | inl h0 => exact absurd h0 he
          | inr h1 =>
            have hlen : cur.length ≠ size := fun e => hopen (Or.inl e)
            have hcost : ¬ limit < cost cur + 1 + x := fun e => hopen (Or.inr ⟨he, e⟩)
            have hmost : cur.length ≤ size := h1.2.1
            refine ⟨by simp, ?_, ?_⟩
            · simp only [List.length_append, List.length_cons, List.length_nil]
              omega
            · rw [cost_push cur x he]
              omega

theorem go_none (size limit : Nat) (xs : List Nat) :
    ∀ cur, go size limit cur xs = none ↔ ∃ x ∈ xs, limit < x + 2 := by
  induction xs with
  | nil => intro cur; simp [go]
  | cons x xs ih =>
    intro cur
    simp only [go, List.mem_cons, exists_eq_or_imp]
    split
    · rename_i hx
      simp [hx]
    · rename_i hx
      split
      · rw [Option.map_eq_none_iff, ih]
        simp [hx]
      · rw [ih]
        simp [hx]

/-- No item is lost, added or moved. -/
theorem plan_flatten (size limit : Nat) (xs : List Nat) (bs : List (List Nat))
    (h : plan size limit xs = some bs) : bs.flatten = xs := by
  simpa using go_flatten size limit xs [] bs h

/-- Every batch is nonempty and within both limits. -/
theorem plan_fits (size limit : Nat) (hs : 1 ≤ size) (xs : List Nat) (bs : List (List Nat))
    (h : plan size limit xs = some bs) :
    ∀ b ∈ bs, b ≠ [] ∧ b.length ≤ size ∧ cost b ≤ limit :=
  go_fits size limit hs xs [] bs (Or.inl rfl) h

/-- The input is refused exactly when one item cannot fit alone. -/
theorem plan_none (size limit : Nat) (xs : List Nat) :
    plan size limit xs = none ↔ ∃ x ∈ xs, limit < x + 2 :=
  go_none size limit xs []

end Batch
