-- The two cache retention comparisons of odin/cachepolicy. Scope and key
-- stand for their binary order ranks. Unit tests check that mapping in Odin.
-- This says nothing about SQLite, durability or the command line.

namespace CacheRetention

/-! ## Expiry -/

def cutoff (now ttl : Int) : Int := now - ttl * 1000

/-- A row is at or below the cutoff exactly when it is at least ttl old. -/
theorem expired_iff_elapsed (fetched now ttl : Int) :
    fetched ≤ cutoff now ttl ↔ ttl * 1000 ≤ now - fetched := by
  unfold cutoff
  omega

/-- Equality with ttl expires. -/
theorem expired_at_equality (fetched ttl : Int) :
    fetched ≤ cutoff (fetched + ttl * 1000) ttl := by
  unfold cutoff
  omega

/-- One millisecond earlier is still live. -/
theorem live_before_equality (fetched ttl : Int) :
    ¬ fetched ≤ cutoff (fetched + ttl * 1000 - 1) ttl := by
  unfold cutoff
  omega

/-! ## The last writable year -/

/-- 9999-12-31T23:59:59.999Z in milliseconds. -/
def maxTime : Int := 253402300799999

/-- The accepted expiry. The bound is tested before the addition. -/
def expiry (fetched ttl : Int) : Option Int :=
  if 0 ≤ fetched ∧ fetched ≤ maxTime - ttl * 1000 then some (fetched + ttl * 1000) else none

/-- An accepted sum has a four digit year and is not before the row. -/
theorem expiry_in_range (fetched ttl e : Int) (positive : 0 ≤ ttl) (accepted : expiry fetched ttl = some e) :
    fetched ≤ e ∧ 0 ≤ e ∧ e ≤ maxTime := by
  unfold expiry at accepted
  split at accepted
  · rename_i bound
    obtain ⟨early, late⟩ := bound
    injection accepted with sum
    unfold maxTime at late ⊢
    omega
  · cases accepted

/-- Every sum with a four digit year is accepted. -/
theorem expiry_accepts (fetched ttl : Int) (early : 0 ≤ fetched) (fits : fetched + ttl * 1000 ≤ maxTime) :
    expiry fetched ttl = some (fetched + ttl * 1000) := by
  have room : fetched ≤ maxTime - ttl * 1000 := by omega
  simp [expiry, early, room]

example : expiry 253402300798999 1 = some 253402300799999 := by decide
example : expiry 253402300799000 1 = none := by decide

/-- The written form keeps the day, the clock and three fraction digits, and
those give back the same millisecond. The civil calendar of the day is checked
by unit vectors. -/
theorem millisecond_round_trip (ms : Int) :
    (ms / 1000 / 86400 * 86400 + ms / 1000 % 86400 / 3600 * 3600 + ms / 1000 % 86400 / 60 % 60 * 60
      + ms / 1000 % 86400 % 60) * 1000 + ms % 1000 = ms := by
  omega

/-! ## Victim selection -/

structure Row where
  seq : Nat
  scope : Nat
  key : Nat
  prot : Bool

def below (a b : Row) : Prop :=
  a.seq < b.seq ∨ (a.seq = b.seq ∧ (a.scope < b.scope ∨ (a.scope = b.scope ∧ a.key < b.key)))

instance (a b : Row) : Decidable (below a b) := by
  unfold below
  infer_instance

theorem below_irrefl (a : Row) : ¬ below a a := by
  unfold below
  omega

theorem below_shadow (x r best : Row) (h1 : below r best) (h2 : ¬ below x best) :
    ¬ below x r := by
  unfold below at *
  omega

def pick : List Row → Option Row
  | [] => none
  | r :: rest =>
    match pick rest with
    | none => if r.prot then none else some r
    | some best => if r.prot then some best else if below r best then some r else some best

/-- Eviction happens only while the total strictly exceeds capacity. -/
def victim (rows : List Row) (total capacity : Nat) : Option Row :=
  if total ≤ capacity then none else pick rows

theorem pick_none (rows : List Row) (h : pick rows = none) : ∀ r ∈ rows, r.prot = true := by
  induction rows with
  | nil =>
    intro r hr
    cases hr
  | cons a rest ih =>
    intro r hr
    cases hp : pick rest with
    | none =>
      cases ha : a.prot with
      | false => simp [pick, hp, ha] at h
      | true =>
        rcases List.mem_cons.mp hr with e | m
        · rw [e]
          exact ha
        · exact ih hp r m
    | some best =>
      cases ha : a.prot with
      | false =>
        by_cases hb : below a best
        · simp [pick, hp, ha, hb] at h
        · simp [pick, hp, ha, hb] at h
      | true => simp [pick, hp, ha] at h

/-- The selected row is unprotected and no unprotected row is below it. -/
theorem pick_minimum (rows : List Row) :
    ∀ v, pick rows = some v →
      v ∈ rows ∧ v.prot = false ∧ ∀ r ∈ rows, r.prot = false → ¬ below r v := by
  induction rows with
  | nil =>
    intro v h
    simp [pick] at h
  | cons a rest ih =>
    intro v h
    cases hp : pick rest with
    | none =>
      cases ha : a.prot with
      | true => simp [pick, hp, ha] at h
      | false =>
        simp [pick, hp, ha] at h
        rw [← h]
        refine ⟨List.mem_cons.mpr (Or.inl rfl), ha, ?_⟩
        intro r hr hf
        rcases List.mem_cons.mp hr with e | m
        · rw [e]
          exact below_irrefl a
        · have kept := pick_none rest hp r m
          rw [kept] at hf
          cases hf
    | some best =>
      obtain ⟨bm, bf, bmin⟩ := ih best hp
      cases ha : a.prot with
      | true =>
        simp [pick, hp, ha] at h
        rw [← h]
        refine ⟨List.mem_cons.mpr (Or.inr bm), bf, ?_⟩
        intro r hr hf
        rcases List.mem_cons.mp hr with e | m
        · rw [e, ha] at hf
          cases hf
        · exact bmin r m hf
      | false =>
        by_cases hb : below a best
        · simp [pick, hp, ha, hb] at h
          rw [← h]
          refine ⟨List.mem_cons.mpr (Or.inl rfl), ha, ?_⟩
          intro r hr hf
          rcases List.mem_cons.mp hr with e | m
          · rw [e]
            exact below_irrefl a
          · exact below_shadow r a best hb (bmin r m hf)
        · simp [pick, hp, ha, hb] at h
          rw [← h]
          refine ⟨List.mem_cons.mpr (Or.inr bm), bf, ?_⟩
          intro r hr hf
          rcases List.mem_cons.mp hr with e | m
          · rw [e]
            exact hb
          · exact bmin r m hf

theorem victim_only_above (rows : List Row) (total capacity : Nat) (v : Row)
    (h : victim rows total capacity = some v) : capacity < total := by
  unfold victim at h
  split at h
  · cases h
  · omega

theorem victim_none_at_capacity (rows : List Row) (capacity : Nat) :
    victim rows capacity capacity = none := by
  simp [victim]

theorem victim_above_capacity (rows : List Row) (capacity : Nat) :
    victim rows (capacity + 1) capacity = pick rows := by
  have over : ¬ capacity + 1 ≤ capacity := by omega
  simp [victim, over]

end CacheRetention
