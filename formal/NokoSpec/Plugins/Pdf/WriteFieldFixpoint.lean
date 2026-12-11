import NokoSpec.Plugins.Pdf.WritePrune

/-! The field-parent pruning loop reaches a fixed point within `d.nodes.length`
rounds, and at that fixed point a field outside the initial set is removed
exactly when it has children and all of them are removed (architect, after
P9-PLUGLEAN-PDFW-B). -/
namespace NokoSpec.Plugins.Pdf

/-- Field nodes not yet removed. Every productive round decreases it. -/
def retainedFieldCount (d : Doc) (removed : List Nat) : Nat :=
  d.nodes.countP fun (id, kind) => kind == .field && !removed.contains id

theorem countP_le_of_imp {α : Type} (p q : α → Bool) :
    ∀ l : List α, (∀ x ∈ l, p x = true → q x = true) → l.countP p ≤ l.countP q
  | [], _ => by simp
  | a :: l, h => by
    simp only [List.countP_cons]
    have ih := countP_le_of_imp p q l (fun x hx => h x (List.mem_cons_of_mem a hx))
    have ha := h a List.mem_cons_self
    cases hp : p a <;> cases hq : q a <;> simp_all <;> omega

theorem countP_lt_of_imp {α : Type} (p q : α → Bool) :
    ∀ l : List α, (∀ x ∈ l, p x = true → q x = true) →
      (∃ x ∈ l, q x = true ∧ p x = false) → l.countP p < l.countP q
  | [], _, ⟨_, hx, _⟩ => by simp at hx
  | a :: l, h, ⟨x, hx, hqx, hpx⟩ => by
    simp only [List.countP_cons]
    have hle := countP_le_of_imp p q l (fun y hy => h y (List.mem_cons_of_mem a hy))
    have ha := h a List.mem_cons_self
    simp only [List.mem_cons] at hx
    rcases hx with rfl | hx
    · simp [hqx, hpx]; omega
    · have ih := countP_lt_of_imp p q l (fun y hy => h y (List.mem_cons_of_mem a hy))
        ⟨x, hx, hqx, hpx⟩
      cases hp : p a <;> cases hq : q a <;> simp_all <;> omega

/-- A productive round strictly decreases the retained field count. -/
theorem retainedFieldCount_round_lt (d : Doc) (removed : List Nat)
    (h : fieldParentRound d removed ≠ removed) :
    retainedFieldCount d (fieldParentRound d removed) < retainedFieldCount d removed := by
  obtain ⟨id, hin, hnot, hfield⟩ := field_parent_round_progress d removed h
  apply countP_lt_of_imp
  · intro ⟨x, k⟩ _ hp
    simp only [Bool.and_eq_true, beq_iff_eq, Bool.not_eq_true'] at hp ⊢
    refine ⟨hp.1, ?_⟩
    rw [Bool.eq_false_iff] at hp ⊢
    intro hx
    exact hp.2 (List.contains_iff_mem.mpr
      (fieldParentRound_preserves d removed x (List.contains_iff_mem.mp hx)))
  · refine ⟨(id, .field), hfield, ?_, ?_⟩
    · simpa using hnot
    · simpa using hin

/-- A fixed set stays fixed for any number of further rounds. -/
theorem pruneFieldParents_of_fixed (d : Doc) :
    ∀ (fuel : Nat) (r : List Nat), fieldParentRound d r = r → pruneFieldParents d fuel r = r
  | 0, _, _ => rfl
  | fuel + 1, r, h => by
    simp only [pruneFieldParents, h]
    exact pruneFieldParents_of_fixed d fuel r h

/-- With fuel at least the number of retained fields, the result is a fixed point. -/
theorem pruneFieldParents_fixed (d : Doc) :
    ∀ (fuel : Nat) (r : List Nat), retainedFieldCount d r ≤ fuel →
      fieldParentRound d (pruneFieldParents d fuel r) = pruneFieldParents d fuel r
  | 0, r, hm => by
    simp only [pruneFieldParents]
    apply Classical.byContradiction
    intro hne
    have := retainedFieldCount_round_lt d r hne
    omega
  | fuel + 1, r, hm => by
    simp only [pruneFieldParents]
    by_cases hfix : fieldParentRound d r = r
    · rw [hfix, pruneFieldParents_of_fixed d fuel r hfix]
      exact hfix
    · have := retainedFieldCount_round_lt d r hfix
      exact pruneFieldParents_fixed d fuel _ (by omega)

/-- The Rust loop bound `d.nodes.length` always reaches the fixed point. -/
theorem pruneFieldParents_fixpoint (d : Doc) (r : List Nat) :
    fieldParentRound d (pruneFieldParents d d.nodes.length r) =
      pruneFieldParents d d.nodes.length r :=
  pruneFieldParents_fixed d _ r (List.countP_le_length)

/-- Rounds never restore a removed identifier. -/
theorem pruneFieldParents_superset (d : Doc) :
    ∀ (fuel : Nat) (r : List Nat) (x : Nat), x ∈ r → x ∈ pruneFieldParents d fuel r
  | 0, _, _, h => h
  | fuel + 1, r, x, h => by
    simp only [pruneFieldParents]
    exact pruneFieldParents_superset d fuel _ x (fieldParentRound_preserves d r x h)

/-- Children of a field through its /Kids edges. -/
def fieldKids (d : Doc) (id : Nat) : List Nat :=
  d.edges.filterMap fun (u, l, v) => if u == id && l == .kids then some v else none

theorem all_contains_mono (kids small large : List Nat)
    (sub : ∀ x, x ∈ small → x ∈ large) (h : kids.all small.contains = true) :
    kids.all large.contains = true := by
  rw [List.all_eq_true] at h ⊢
  intro x hx
  exact List.contains_iff_mem.mpr (sub x (List.contains_iff_mem.mp (h x hx)))

/-- Anything a run of rounds adds is a field whose children were all removed. -/
theorem pruneFieldParents_added (d : Doc) :
    ∀ (fuel : Nat) (r : List Nat) (id : Nat), id ∈ pruneFieldParents d fuel r → id ∉ r →
      (id, NodeKind.field) ∈ d.nodes ∧ (fieldKids d id).isEmpty = false ∧
        (fieldKids d id).all (pruneFieldParents d fuel r).contains = true
  | 0, _, _, h, hnew => absurd h hnew
  | fuel + 1, r, id, h, hnew => by
    simp only [pruneFieldParents] at h ⊢
    by_cases hround : id ∈ fieldParentRound d r
    · obtain ⟨hf, hne, hall⟩ := (field_parent_round_iff_all_kids_removed d r id hnew).mp hround
      refine ⟨hf, hne, all_contains_mono _ r _ ?_ hall⟩
      intro x hx
      exact pruneFieldParents_superset d fuel _ x (fieldParentRound_preserves d r x hx)
    · exact pruneFieldParents_added d fuel _ id h hround

/-- At the fixed point, a field outside the initial removed set is removed
exactly when it has children and all of them are removed. -/
theorem field_parent_removed_iff_all_kids_removed (d : Doc) (r : List Nat) (id : Nat)
    (hnew : id ∉ r) :
    id ∈ pruneFieldParents d d.nodes.length r ↔
      (id, NodeKind.field) ∈ d.nodes ∧ (fieldKids d id).isEmpty = false ∧
        (fieldKids d id).all (pruneFieldParents d d.nodes.length r).contains = true := by
  constructor
  · exact fun h => pruneFieldParents_added d _ r id h hnew
  · rintro ⟨hf, hne, hall⟩
    apply Classical.byContradiction
    intro hout
    have hround := field_parent_round_removes d (pruneFieldParents d d.nodes.length r) id hf
      ⟨hne, hall⟩ hout
    rw [pruneFieldParents_fixpoint] at hround
    exact hout hround

end NokoSpec.Plugins.Pdf
