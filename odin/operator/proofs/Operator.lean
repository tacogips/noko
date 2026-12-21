-- Registry identity obligations for odin/operator.
--
-- Scope: a model of the ordered qualified-ID list as byte lists. If the
-- production order equals a reference list with no repeated element, every ID
-- occurs exactly once and exact lookup is unambiguous: it returns the position
-- holding the key, and a key that does not occur misses. The link to
-- production is the native test in odin/operator/operator_test.odin, which
-- compares the real table against an independently written reference list.
-- No `sorry`, no admits, no added axioms.

namespace Operator

abbrev Key := List Nat

/-- Number of positions holding `k`. -/
def occ : List Key → Key → Nat
  | [], _ => 0
  | x :: xs, k => (if x = k then 1 else 0) + occ xs k

/-- No element repeats: each head is absent from its tail. -/
def Nodup : List Key → Prop
  | [] => True
  | x :: xs => occ xs x = 0 ∧ Nodup xs

def nth : List Key → Nat → Option Key
  | [], _ => none
  | x :: _, 0 => some x
  | _ :: xs, n + 1 => nth xs n

/-- Exact lookup: position of the first element equal to `k`, from offset `off`. -/
def find : List Key → Key → Nat → Option Nat
  | [], _, _ => none
  | x :: xs, k, off => if x = k then some off else find xs k (off + 1)

theorem occ_pos : ∀ (l : List Key) (i : Nat) (k : Key), nth l i = some k → 1 ≤ occ l k
  | [], i, k, h => by simp [nth] at h
  | x :: xs, 0, k, h => by
    have hx : x = k := by simpa [nth] using h
    show 1 ≤ (if x = k then 1 else 0) + occ xs k
    have e : (if x = k then 1 else 0 : Nat) = 1 := by simp [hx]
    rw [e]
    omega
  | x :: xs, i + 1, k, h => by
    have ih := occ_pos xs i k (by simpa [nth] using h)
    show 1 ≤ (if x = k then 1 else 0) + occ xs k
    by_cases hx : x = k
    · have e : (if x = k then 1 else 0 : Nat) = 1 := by simp [hx]
      rw [e]
      omega
    · have e : (if x = k then 1 else 0 : Nat) = 0 := by simp [hx]
      rw [e]
      omega

theorem occ_le_one : ∀ (l : List Key) (k : Key), Nodup l → occ l k ≤ 1
  | [], _, _ => by simp [occ]
  | x :: xs, k, hn => by
    have hn' : occ xs x = 0 ∧ Nodup xs := hn
    have ih := occ_le_one xs k hn'.2
    show (if x = k then 1 else 0) + occ xs k ≤ 1
    by_cases hx : x = k
    · have h0 : occ xs x = 0 := hn'.1
      rw [hx] at h0
      have e : (if x = k then 1 else 0 : Nat) = 1 := by simp [hx]
      rw [e]
      omega
    · have e : (if x = k then 1 else 0 : Nat) = 0 := by simp [hx]
      rw [e]
      omega

theorem find_nth : ∀ (l : List Key) (i off : Nat) (k : Key),
    Nodup l → nth l i = some k → find l k off = some (off + i)
  | [], i, off, k, _, h => by simp [nth] at h
  | x :: xs, 0, off, k, _, h => by
    have hx : x = k := by simpa [nth] using h
    show (if x = k then some off else find xs k (off + 1)) = some (off + 0)
    simp [hx]
  | x :: xs, i + 1, off, k, hn, h => by
    have hn' : occ xs x = 0 ∧ Nodup xs := hn
    have hk : nth xs i = some k := by simpa [nth] using h
    have hpos := occ_pos xs i k hk
    have hne : ¬ x = k := by
      intro hx
      have h0 : occ xs x = 0 := hn'.1
      rw [hx] at h0
      omega
    show (if x = k then some off else find xs k (off + 1)) = some (off + (i + 1))
    have e : (if x = k then some off else find xs k (off + 1)) = find xs k (off + 1) := by
      simp [hne]
    rw [e]
    exact (find_nth xs i (off + 1) k hn'.2 hk).trans (congrArg some (by omega))

theorem find_none : ∀ (l : List Key) (off : Nat) (k : Key), occ l k = 0 → find l k off = none
  | [], _, _, _ => rfl
  | x :: xs, off, k, h => by
    have h' : (if x = k then 1 else 0) + occ xs k = 0 := h
    by_cases hx : x = k
    · have e : (if x = k then 1 else 0 : Nat) = 1 := by simp [hx]
      rw [e] at h'
      exact absurd h' (by omega)
    · have e : (if x = k then 1 else 0 : Nat) = 0 := by simp [hx]
      rw [e] at h'
      show (if x = k then some off else find xs k (off + 1)) = none
      have e2 : (if x = k then some off else find xs k (off + 1)) = find xs k (off + 1) := by
        simp [hx]
      rw [e2]
      exact find_none xs (off + 1) k (by omega)

theorem find_some : ∀ (l : List Key) (off : Nat) (k : Key) (j : Nat),
    find l k off = some j → ∃ i, nth l i = some k ∧ j = off + i
  | [], _, _, _, h => by simp [find] at h
  | x :: xs, off, k, j, h => by
    have h' : (if x = k then some off else find xs k (off + 1)) = some j := h
    by_cases hx : x = k
    · have hj : off = j := by simpa [hx] using h'
      exact ⟨0, by simp [nth, hx], by omega⟩
    · have h'' : find xs k (off + 1) = some j := by simpa [hx] using h'
      obtain ⟨i, hi, hj⟩ := find_some xs (off + 1) k j h''
      exact ⟨i + 1, by simpa [nth] using hi, by omega⟩

/-- A list equal to a duplicate-free reference is itself duplicate-free. -/
theorem ordered_equal_reference (l ref : List Key) (heq : l = ref) (hd : Nodup ref) :
    Nodup l := by
  subst heq
  exact hd

/-- Every ID occurs at most once. -/
theorem unique_occurrence (l : List Key) (hn : Nodup l) (k : Key) : occ l k ≤ 1 :=
  occ_le_one l k hn

/-- Exact lookup of the key at position `i` returns `i`: no other entry shadows it. -/
theorem lookup_unambiguous (l : List Key) (hn : Nodup l) (i : Nat) (k : Key)
    (h : nth l i = some k) : find l k 0 = some i := by
  have := find_nth l i 0 k hn h
  simpa using this

/-- A hit names a position that really holds the key. -/
theorem lookup_sound (l : List Key) (k : Key) (j : Nat) (h : find l k 0 = some j) :
    nth l j = some k := by
  obtain ⟨i, hi, hj⟩ := find_some l 0 k j h
  have : j = i := by omega
  rw [this]
  exact hi

/-- A key that never occurs misses, so absent and near-miss keys never match. -/
theorem lookup_miss (l : List Key) (k : Key) (h : occ l k = 0) : find l k 0 = none :=
  find_none l 0 k h

end Operator
