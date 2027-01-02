/-!
Abstract publication ledger of `odin/managerpolicy`.

A step with a new key appends one entry at the next order while the ledger is
below its limit. A known key (equal retry or changed intent) and a full ledger
leave the state unchanged. This proves the abstract transition only.
-/

namespace ManagerLedger

def maxOrder : Nat := 9223372036854775807

structure Entry where
  key : Nat
  intent : Nat
  order : Nat

def lookup (s : List Entry) (k : Nat) : Option Entry :=
  s.find? (fun e => e.key == k)

def step (limit : Nat) (s : List Entry) (r : Nat × Nat) : List Entry :=
  match lookup s r.1 with
  | some _ => s
  | none => if s.length < limit then s ++ [⟨r.1, r.2, s.length + 1⟩] else s

def Good (limit : Nat) (s : List Entry) : Prop :=
  s.map Entry.order = List.range' 1 s.length ∧ (s.map Entry.key).Nodup ∧ s.length ≤ limit

theorem step_prefix (limit : Nat) (s : List Entry) (r : Nat × Nat) :
    s <+: step limit s r := by
  unfold step
  split
  · exact List.prefix_refl s
  · split
    · exact List.prefix_append s _
    · exact List.prefix_refl s

theorem fresh_extends (limit : Nat) (s : List Entry) (k i : Nat)
    (hn : lookup s k = none) (hl : s.length < limit) :
    step limit s (k, i) = s ++ [⟨k, i, s.length + 1⟩] := by
  simp only [step, hn, hl, ite_true]

theorem known_key_preserves (limit : Nat) (s : List Entry) (k i : Nat) (e : Entry)
    (h : lookup s k = some e) : step limit s (k, i) = s := by
  simp only [step, h]

theorem full_preserves (limit : Nat) (s : List Entry) (r : Nat × Nat)
    (h : ¬ s.length < limit) : step limit s r = s := by
  unfold step
  split
  · rfl
  · split
    · contradiction
    · rfl

theorem signed_max_preserves (s : List Entry) (r : Nat × Nat)
    (h : maxOrder ≤ s.length) : step maxOrder s r = s :=
  full_preserves maxOrder s r (Nat.not_lt.mpr h)

theorem mapping_preserved (limit : Nat) (s : List Entry) (r : Nat × Nat) (k : Nat) (e : Entry)
    (h : lookup s k = some e) : lookup (step limit s r) k = some e := by
  obtain ⟨t, ht⟩ := step_prefix limit s r
  rw [← ht]
  unfold lookup at h ⊢
  exact List.find?_append.trans (congrArg (Option.or · (t.find? (fun x => x.key == k))) h)

theorem step_good (limit : Nat) (s : List Entry) (r : Nat × Nat)
    (h : Good limit s) : Good limit (step limit s r) := by
  obtain ⟨ho, hk, hb⟩ := h
  unfold step
  split
  · exact ⟨ho, hk, hb⟩
  · rename_i hn
    split
    · rename_i hl
      refine ⟨?_, ?_, ?_⟩
      · rw [List.map_append, ho, List.length_append, List.length_singleton, List.range'_concat]
        exact congrArg (List.range' 1 s.length ++ ·)
          (by
            show [s.length + 1] = [1 + 1 * s.length]
            rw [Nat.one_mul, Nat.add_comm])
      · rw [List.map_append, List.nodup_append]
        refine ⟨hk, List.pairwise_singleton _ _, ?_⟩
        intro a ha b hbm hab
        have hb' : b = r.1 := List.mem_singleton.mp hbm
        obtain ⟨x, hx, hxa⟩ := List.mem_map.mp ha
        have hne := List.find?_eq_none.mp hn x hx
        exact hne (beq_iff_eq.mpr (hxa.trans (hab.trans hb')))
      · rw [List.length_append, List.length_singleton]
        omega
    · exact ⟨ho, hk, hb⟩

theorem run_good (limit : Nat) (rs : List (Nat × Nat)) (s : List Entry)
    (h : Good limit s) : Good limit (rs.foldl (step limit) s) := by
  induction rs generalizing s with
  | nil => exact h
  | cons r rs ih => exact ih (step limit s r) (step_good limit s r h)

theorem empty_good (limit : Nat) : Good limit [] :=
  ⟨rfl, List.Pairwise.nil, Nat.zero_le limit⟩

theorem every_history_good (limit : Nat) (rs : List (Nat × Nat)) :
    Good limit (rs.foldl (step limit) []) :=
  run_good limit rs [] (empty_good limit)

end ManagerLedger
