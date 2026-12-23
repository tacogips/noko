/-!
Abstract publication ledger of the historical manager wire.

A step appends one entry only when it is authorized, its optional key is new,
the failure it retries is unspent and the ledger is below its limit. Every
other step leaves the publication history unchanged. This proves the abstract
pure transition only, not storage or delivery.
-/

namespace ManagerLegacy

structure Entry where
  key : Option Nat
  order : Nat
  source : Option Nat

structure Request where
  authorized : Bool
  key : Option Nat
  source : Option Nat

def known (s : List Entry) : Option Nat → Bool
  | none => false
  | some k => s.any (fun e => e.key == some k)

def spent (s : List Entry) : Option Nat → Bool
  | none => false
  | some o => s.any (fun e => e.source == some o)

def admits (limit : Nat) (s : List Entry) (r : Request) : Bool :=
  r.authorized && !known s r.key && !spent s r.source && decide (s.length < limit)

def entry (s : List Entry) (r : Request) : Entry :=
  ⟨r.key, s.length + 1, r.source⟩

def step (limit : Nat) (s : List Entry) (r : Request) : List Entry :=
  if admits limit s r = true then s ++ [entry s r] else s

theorem refused_preserves (limit : Nat) (s : List Entry) (r : Request)
    (h : admits limit s r = false) : step limit s r = s := by
  unfold step
  split
  · rename_i hc
    rw [h] at hc
    exact Bool.noConfusion hc
  · rfl

theorem denied_preserves (limit : Nat) (s : List Entry) (r : Request)
    (h : r.authorized = false) : step limit s r = s := by
  apply refused_preserves
  unfold admits
  simp only [h, Bool.false_and]

theorem hit_preserves (limit : Nat) (s : List Entry) (r : Request)
    (h : known s r.key = true) : step limit s r = s := by
  apply refused_preserves
  unfold admits
  simp only [h, Bool.not_true, Bool.and_false, Bool.false_and]

theorem spent_preserves (limit : Nat) (s : List Entry) (r : Request)
    (h : spent s r.source = true) : step limit s r = s := by
  apply refused_preserves
  unfold admits
  simp only [h, Bool.not_true, Bool.and_false, Bool.false_and]

theorem fresh_extends (limit : Nat) (s : List Entry) (r : Request)
    (h : admits limit s r = true) : step limit s r = s ++ [entry s r] := by
  unfold step
  split
  · rfl
  · rename_i hc
    exact absurd h hc

theorem step_prefix (limit : Nat) (s : List Entry) (r : Request) :
    s <+: step limit s r := by
  unfold step
  split
  · exact List.prefix_append s _
  · exact List.prefix_refl s

theorem mapping_preserved (limit : Nat) (s : List Entry) (r : Request) (k : Nat) (e : Entry)
    (h : s.find? (fun x => x.key == some k) = some e) :
    (step limit s r).find? (fun x => x.key == some k) = some e := by
  obtain ⟨t, ht⟩ := step_prefix limit s r
  rw [← ht]
  exact List.find?_append.trans (congrArg (Option.or · (t.find? (fun x => x.key == some k))) h)

/-- Orders are exactly one to the length, the bound holds and no failure has two
retry children. -/
def Good (limit : Nat) (s : List Entry) : Prop :=
  s.map Entry.order = List.range' 1 s.length ∧ s.length ≤ limit ∧ (s.filterMap Entry.source).Nodup

theorem unspent_not_source (s : List Entry) (o : Nat) (h : spent s (some o) = false) :
    o ∉ s.filterMap Entry.source := by
  intro hm
  obtain ⟨x, hx, hxs⟩ := List.mem_filterMap.mp hm
  have hany : spent s (some o) = true :=
    List.any_eq_true.mpr ⟨x, hx, beq_iff_eq.mpr hxs⟩
  rw [h] at hany
  exact Bool.noConfusion hany

theorem admitted_parts (limit : Nat) (s : List Entry) (r : Request)
    (h : admits limit s r = true) : spent s r.source = false ∧ s.length < limit := by
  unfold admits at h
  rw [Bool.and_eq_true, Bool.and_eq_true, Bool.and_eq_true] at h
  obtain ⟨⟨⟨_, _⟩, hs⟩, hl⟩ := h
  refine ⟨?_, of_decide_eq_true hl⟩
  cases hv : spent s r.source
  · rfl
  · rw [hv] at hs
    exact absurd hs (by decide)

theorem step_good (limit : Nat) (s : List Entry) (r : Request)
    (h : Good limit s) : Good limit (step limit s r) := by
  obtain ⟨ho, hb, hn⟩ := h
  cases hv : admits limit s r
  · rw [refused_preserves limit s r hv]
    exact ⟨ho, hb, hn⟩
  · obtain ⟨hs, hl⟩ := admitted_parts limit s r hv
    rw [fresh_extends limit s r hv]
    refine ⟨?_, ?_, ?_⟩
    · rw [List.map_append, ho, List.length_append, List.length_singleton, List.range'_concat]
      exact congrArg (List.range' 1 s.length ++ ·)
        (by
          show [s.length + 1] = [1 + 1 * s.length]
          rw [Nat.one_mul, Nat.add_comm])
    · rw [List.length_append, List.length_singleton]
      omega
    · rw [List.filterMap_append]
      cases hsrc : r.source with
      | none =>
        have hempty : [entry s r].filterMap Entry.source = [] :=
          (List.filterMap_cons_none (f := Entry.source) (a := entry s r) hsrc).trans List.filterMap_nil
        rw [hempty, List.append_nil]
        exact hn
      | some o =>
        have hone : [entry s r].filterMap Entry.source = [o] :=
          (List.filterMap_cons_some (f := Entry.source) (a := entry s r) hsrc).trans
            (congrArg (o :: ·) List.filterMap_nil)
        rw [hone, List.nodup_append]
        refine ⟨hn, List.pairwise_singleton _ _, ?_⟩
        intro a ha b hbm hab
        have hb' : b = o := List.mem_singleton.mp hbm
        rw [hsrc] at hs
        exact unspent_not_source s o hs (by
          rw [← hb', ← hab]
          exact ha)

theorem run_good (limit : Nat) (rs : List Request) (s : List Entry)
    (h : Good limit s) : Good limit (rs.foldl (step limit) s) := by
  induction rs generalizing s with
  | nil => exact h
  | cons r rs ih => exact ih (step limit s r) (step_good limit s r h)

theorem every_history_good (limit : Nat) (rs : List Request) :
    Good limit (rs.foldl (step limit) []) :=
  run_good limit rs [] ⟨rfl, Nat.zero_le limit, List.Pairwise.nil⟩

end ManagerLegacy
