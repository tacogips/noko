/-
The model rule of odin/instancepatch resolve: 0 stands for "no model". One
durable run has one grant, so every agent node must need the same model, and a
grant that already names a model is never overridden by a different patch.
This models the rule only. The effort and route rules and the JSON splice are
checked by the unit tests and by check_applied at run time.
-/

def need (base : Nat) (p : Option Nat) : Nat := p.getD base

def resolve (base : Nat) : List (Option Nat) → Option Nat
  | [] => none
  | p :: ps =>
    if (base = 0 ∨ need base p = base) ∧ ∀ q ∈ ps, need base q = need base p
    then some (need base p) else none

/-- A chosen model is the one every agent node needs. -/
theorem resolve_sound (base m : Nat) (ps : List (Option Nat))
    (h : resolve base ps = some m) : ∀ p ∈ ps, need base p = m := by
  cases ps with
  | nil => simp [resolve] at h
  | cons p ps =>
    simp only [resolve] at h
    split at h
    · rename_i hc
      have hm : need base p = m := Option.some.inj h
      intro q hq
      cases List.mem_cons.mp hq with
      | inl e => rw [e]; exact hm
      | inr e => rw [hc.2 q e]; exact hm
    · cases h

/-- A grant with a model is never overridden. -/
theorem resolve_keeps_base (base m : Nat) (ps : List (Option Nat))
    (h : resolve base ps = some m) (hb : base ≠ 0) : m = base := by
  cases ps with
  | nil => simp [resolve] at h
  | cons p ps =>
    simp only [resolve] at h
    split at h
    · rename_i hc
      have hm : need base p = m := Option.some.inj h
      cases hc.1 with
      | inl z => exact absurd z hb
      | inr e => rw [← hm]; exact e
    · cases h

/-- Agreement on one acceptable model is never refused. -/
theorem resolve_complete (base m : Nat) (ps : List (Option Nat)) (hne : ps ≠ [])
    (hall : ∀ p ∈ ps, need base p = m) (hb : base = 0 ∨ m = base) :
    resolve base ps = some m := by
  cases ps with
  | nil => exact absurd rfl hne
  | cons p ps =>
    have hp : need base p = m := hall p (List.mem_cons.mpr (Or.inl rfl))
    have hc : (base = 0 ∨ need base p = base) ∧ ∀ q ∈ ps, need base q = need base p := by
      constructor
      · cases hb with
        | inl z => exact Or.inl z
        | inr e => exact Or.inr (by rw [hp]; exact e)
      · intro q hq
        rw [hp]
        exact hall q (List.mem_cons.mpr (Or.inr hq))
    simp only [resolve]
    rw [ite_eq_left hc, hp]
