-- The arithmetic of cutting one block list into append requests
-- (docs/migration/noko-notion-write.md, sections 6 and 8): `append_fits` and
-- `take` of odin/connectors/notion/blocks.odin.
--
-- Scope: the greedy split by block count, nested count and bytes keeps every
-- block in order and every part within the limits. It does not speak for the
-- tree walk, the JSON text or the network. `main` prints the decision table
-- that tests/notion_write/vectors prints from the Odin code; the gate compares
-- the two byte for byte. Only Lean's standard axioms are used.

namespace NotionPublish

structure B where
  nested : Nat
  bytes : Nat

def fits (count nested bytes n b : Nat) : Bool :=
  decide (count < 100) && decide (nested + n ≤ 900) &&
    decide (bytes + (if count > 0 then 1 else 0) + b ≤ 399488)

theorem fits_iff (count nested bytes n b : Nat) :
    fits count nested bytes n b = true ↔
      count < 100 ∧ nested + n ≤ 900 ∧ bytes + (if count > 0 then 1 else 0) + b ≤ 399488 := by
  simp [fits, and_assoc]

def sumNested : List B → Nat
  | [] => 0
  | b :: rest => b.nested + sumNested rest

def sumBytes : List B → Nat
  | [] => 0
  | b :: rest => b.bytes + sumBytes rest

theorem sumNested_append (a b : List B) : sumNested (a ++ b) = sumNested a + sumNested b := by
  induction a with
  | nil => simp [sumNested]
  | cons x rest ih => simp [sumNested, ih, Nat.add_assoc]

theorem sumBytes_append (a b : List B) : sumBytes (a ++ b) = sumBytes a + sumBytes b := by
  induction a with
  | nil => simp [sumBytes]
  | cons x rest ih => simp [sumBytes, ih, Nat.add_assoc]

/-- The size of the block array of one request, brackets and commas included. -/
def bytesOf (current : List B) : Nat := 2 + sumBytes current + (current.length - 1)

def valid (c : List B) : Prop :=
  0 < c.length ∧ c.length ≤ 100 ∧ sumNested c ≤ 900 ∧ 2 + sumBytes c + (c.length - 1) ≤ 399488

def go : List B → List B → Option (List (List B))
  | [], current => if current.isEmpty then some [] else some [current]
  | b :: rest, current =>
    if fits current.length (sumNested current) (bytesOf current) b.nested b.bytes then
      go rest (current ++ [b])
    else if fits 0 0 2 b.nested b.bytes then
      (go rest [b]).map (current :: ·)
    else
      none

def chunks (input : List B) : Option (List (List B)) := go input []

theorem valid_extend (current : List B) (b : B)
    (h : fits current.length (sumNested current) (bytesOf current) b.nested b.bytes = true) :
    valid (current ++ [b]) := by
  rw [fits_iff] at h
  obtain ⟨h1, h2, h3⟩ := h
  have hn : sumNested (current ++ [b]) = sumNested current + b.nested := by
    simp [sumNested_append, sumNested]
  have hb : sumBytes (current ++ [b]) = sumBytes current + b.bytes := by
    simp [sumBytes_append, sumBytes]
  have hl : (current ++ [b]).length = current.length + 1 := by simp
  unfold valid
  refine ⟨by omega, by omega, by omega, ?_⟩
  rw [hb, hl]
  unfold bytesOf at h3
  cases current with
  | nil => simp [sumBytes] at h3 ⊢; omega
  | cons x rest => simp at h3 ⊢; omega

theorem valid_one (b : B) (h : fits 0 0 2 b.nested b.bytes = true) : valid [b] := by
  have h' : fits ([] : List B).length (sumNested []) (bytesOf []) b.nested b.bytes = true := by
    simpa [bytesOf, sumBytes, sumNested] using h
  simpa using valid_extend [] b h'

theorem go_sound : ∀ (input current : List B) (out : List (List B)),
    (current = [] ∨ valid current) → go input current = some out →
      out.flatten = current ++ input ∧ ∀ c ∈ out, valid c := by
  intro input
  induction input with
  | nil =>
    intro current out hcurrent h
    cases current with
    | nil =>
      simp [go] at h
      subst h
      simp
    | cons x rest =>
      simp [go] at h
      subst h
      refine ⟨by simp, ?_⟩
      intro c hc
      simp at hc
      subst hc
      cases hcurrent with
      | inl e => exact absurd e (by simp)
      | inr v => exact v
  | cons b rest ih =>
    intro current out hcurrent h
    simp only [go] at h
    split at h
    · rename_i hf
      have := ih (current ++ [b]) out (Or.inr (valid_extend current b hf)) h
      simpa using this
    · rename_i hf
      split at h
      · rename_i hb
        cases hg : go rest [b] with
        | none =>
          rw [hg] at h
          simp at h
        | some tail =>
          rw [hg] at h
          simp at h
          subst h
          have tailSound := ih [b] tail (Or.inr (valid_one b hb)) hg
          have currentValid : valid current := by
            cases hcurrent with
            | inl e =>
              subst e
              exact absurd (by simpa [bytesOf, sumBytes, sumNested] using hb) hf
            | inr v => exact v
          refine ⟨by simp [tailSound.1], ?_⟩
          intro c hc
          rcases List.mem_cons.mp hc with e | hc
          · exact e ▸ currentValid
          · exact tailSound.2 c hc
      · simp at h

theorem chunks_keep_everything (input : List B) (out : List (List B)) (h : chunks input = some out) :
    out.flatten = input := by
  simpa using (go_sound input [] out (Or.inl rfl) h).1

theorem chunks_within_limits (input : List B) (out : List (List B)) (h : chunks input = some out) :
    ∀ c ∈ out, c ≠ [] ∧ c.length ≤ 100 ∧ sumNested c ≤ 900 ∧ 2 + sumBytes c + (c.length - 1) ≤ 399488 := by
  intro c hc
  obtain ⟨v1, v2, v3, v4⟩ := (go_sound input [] out (Or.inl rfl) h).2 c hc
  refine ⟨?_, v2, v3, v4⟩
  intro e
  subst e
  simp at v1

/-- A list sent in two pieces, the first with its parent, keeps its order. -/
theorem cut_keeps_order {α : Type} (k : Nat) (l : List α) : l.take k ++ l.drop k = l :=
  List.take_append_drop k l

end NotionPublish

open NotionPublish in
def main : IO Unit := do
  for count in [0, 1, 99, 100] do
    for nested in [0, 899, 900] do
      for bytes in [2, 399486, 399487, 399488] do
        for n in [0, 1] do
          for b in [0, 1] do
            let result := if fits count nested bytes n b then 1 else 0
            IO.println s!"fits {count} {nested} {bytes} {n} {b} {result}"
