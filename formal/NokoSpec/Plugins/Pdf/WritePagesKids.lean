import NokoSpec.Plugins.Pdf.WriteBridge
import NokoSpec.Plugins.Pdf.WriteFieldFixpoint

/-! The full pipeline never cuts a page-tree /Kids link to a kept page
(architect, PDFW-B3 D-KEY). The structure fallback in the model removes
references to everything reachable from a structure root, a known divergence
from Rust (P9-DIV-PDF-STRUCT-FALLBACK), so the theorem assumes, about the
INPUT only, that no structure-fallback set contains a page. -/
namespace NokoSpec.Plugins.Pdf

/-- Input premise: no page is in any structure root's fallback set. -/
def StructFallbackSparesPages (d : Doc) : Prop :=
  ∀ r x, (r, NodeKind.structRoot) ∈ d.nodes → x ∈ structForbidden d r →
    (x, NodeKind.page) ∉ d.nodes

theorem reachable_mono_edges (c d : Doc) (hn : c.nodes = d.nodes)
    (sub : ∀ e, e ∈ c.edges → e ∈ d.edges) (r x : Nat)
    (h : x ∈ reachable c r) : x ∈ reachable d r := by
  simp only [reachable, reachAvoiding, List.not_mem_nil, ↓reduceIte, reachFuel,
    Oracle.Fuel.clamp, Nat.min_self] at h ⊢
  rw [← hn]
  exact reachFuelSteps_mono c d [] [r] [r] c.nodes.length sub (fun _ hx => hx) x h

theorem reachable_filter_mono (c d : Doc) (hn : c.nodes = d.nodes)
    (sub : ∀ e, e ∈ c.edges → e ∈ d.edges) (q : Nat × Label × Nat → Bool) (r x : Nat)
    (h : x ∈ reachable { c with edges := c.edges.filter q } r) :
    x ∈ reachable { d with edges := d.edges.filter q } r :=
  reachable_mono_edges { c with edges := c.edges.filter q } { d with edges := d.edges.filter q }
    hn (fun e he => by
      simp only [List.mem_filter] at he ⊢
      exact ⟨sub e he.1, he.2⟩) r x h

theorem structForbidden_mono (c d : Doc) (hn : c.nodes = d.nodes)
    (sub : ∀ e, e ∈ c.edges → e ∈ d.edges) (r x : Nat)
    (h : x ∈ structForbidden c r) : x ∈ structForbidden d r := by
  simp only [structForbidden, List.mem_append, List.mem_flatMap, List.mem_filterMap] at h ⊢
  rcases h with h | ⟨t, ⟨⟨u, l, v⟩, he, ht⟩, hx⟩
  · exact Or.inl (reachable_filter_mono c d hn sub _ r x h)
  · right
    refine ⟨t, ⟨(u, l, v), sub _ he, ?_⟩,
      reachable_filter_mono c d hn sub _ t x hx⟩
    simp only at ht ⊢
    split at ht
    next hc =>
      split
      next => exact ht
      next hd =>
        apply absurd _ hd
        simp only [Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq, List.contains_iff_mem] at hc ⊢
        exact ⟨hc.1.imp id (reachable_filter_mono c d hn sub _ r u), hc.2⟩
    next => simp at ht

/-- Ids added by the field-parent loop are widgets or fields. -/
theorem pruneFieldParents_kinds (d : Doc) :
    ∀ (fuel : Nat) (r : List Nat),
      (∀ x ∈ r, (x, NodeKind.annotWidget) ∈ d.nodes ∨ (x, NodeKind.field) ∈ d.nodes) →
      ∀ x ∈ pruneFieldParents d fuel r,
        (x, NodeKind.annotWidget) ∈ d.nodes ∨ (x, NodeKind.field) ∈ d.nodes
  | 0, _, h => h
  | fuel + 1, r, h => by
    apply pruneFieldParents_kinds d fuel
    intro x hx
    by_cases hr : x ∈ r
    · exact h x hr
    · exact Or.inr (field_parent_round_new_is_field d r x hr hx)

/-- Walked outline ids are outline-item nodes. -/
theorem outlineWalk_kind (c : Doc) :
    ∀ (fuel depth : Nat) (start : Option Nat) (vis : List Nat) (id : Nat),
      id ∈ flattenOutlines (outlineWalk c fuel depth start vis).1 →
        (id, NodeKind.outlineItem) ∈ c.nodes
  | 0, _, _, _, id, h => by simp [outlineWalk, flattenOutlines] at h
  | _ + 1, _, none, _, id, h => by simp [outlineWalk, flattenOutlines] at h
  | fuel + 1, depth, some x, vis, id, h => by
    simp only [outlineWalk] at h
    split at h
    next => simp [flattenOutlines] at h
    next hcond =>
      have hk' : (x, NodeKind.outlineItem) ∈ c.nodes := by
        simp only [Bool.or_eq_true, decide_eq_true_eq, Bool.not_eq_true', not_or,
          Bool.not_eq_false] at hcond
        simpa using hcond.2
      simp only [flattenOutlines, flattenOutline, List.mem_append, List.mem_cons] at h
      rcases h with (rfl | hc) | hn
      · exact hk'
      · exact outlineWalk_kind c fuel (depth + 1) _ _ id hc
      · exact outlineWalk_kind c fuel depth _ _ id hn

theorem stripXfa_keeps_kids (d : Doc) (removed : List Nat) (u v : Nat)
    (he : (u, Label.kids, v) ∈ d.edges) : (u, Label.kids, v) ∈ (stripXfa d removed).edges := by
  unfold stripXfa
  split
  · simp [List.mem_filter, he]
  · exact he

/-- The full pipeline keeps every page-tree /Kids link from a pages node to a
kept page. -/
theorem prunePages_preserves_kids (d p : Doc) (removed : List Nat) (w : List Warning)
    (hwf : WellFormed d removed) (hspare : StructFallbackSparesPages d)
    (h : prunePages d removed = .ok (p, w)) (u v : Nat)
    (he : (u, Label.kids, v) ∈ d.edges) (hv : (v, NodeKind.page) ∈ d.nodes)
    (hvr : v ∉ removed) (hu : (u, NodeKind.pagesNode) ∈ d.nodes) :
    (u, Label.kids, v) ∈ p.edges := by
  have notKind : ∀ x k, k ≠ NodeKind.page → (x, k) ∈ d.nodes → (x, NodeKind.page) ∈ d.nodes →
      False := fun x k hk h1 h2 => hk (kind_unique d.nodes x k .page hwf.ids_unique h1 h2)
  -- stripXfa
  have h1 := stripXfa_keeps_kids d removed u v he
  have c1n : (stripXfa d removed).nodes = d.nodes := by
    unfold stripXfa; split <;> rfl
  have c1e : ∀ e, e ∈ (stripXfa d removed).edges → e ∈ d.edges := by
    intro e hm; unfold stripXfa at hm
    split at hm
    · exact (List.mem_filter.mp hm).1
    · exact hm
  -- files and widgets
  have c2n : (pruneFilesAndWidgets (stripXfa d removed) removed).nodes = d.nodes := by
    rw [← c1n]; rfl
  have c2e : ∀ e, e ∈ (pruneFilesAndWidgets (stripXfa d removed) removed).edges → e ∈ d.edges := by
    intro e hm
    simp only [pruneFilesAndWidgets, removeReferences, List.mem_filter] at hm
    exact c1e e hm.1.1
  have h2 : (u, Label.kids, v) ∈ (pruneFilesAndWidgets (stripXfa d removed) removed).edges := by
    simp only [pruneFilesAndWidgets, removeReferences, List.mem_filter]
    refine ⟨⟨h1, by simp⟩, ?_⟩
    rw [Bool.not_eq_true', Bool.eq_false_iff]
    intro hc
    have hmem := List.contains_iff_mem.mp hc
    have hk := pruneFieldParents_kinds (stripXfa d removed) _ _ (by
      intro x hx
      simp only [List.mem_filterMap] at hx
      obtain ⟨⟨id, kind⟩, hn, hr⟩ := hx
      split at hr
      next hcond =>
        simp only [Option.some.injEq] at hr
        subst hr
        simp only [Bool.and_eq_true, beq_iff_eq] at hcond
        left; rw [← hcond.1]; exact hn
      next => simp at hr) v hmem
    rw [c1n] at hk
    rcases hk with hk | hk
    · exact notKind v _ (by decide) hk hv
    · exact notKind v _ (by decide) hk hv
  -- structure
  have h3 : (u, Label.kids, v) ∈ (prunedSnapshot d removed).edges := by
    simp only [prunedSnapshot, applyStructPruning]
    split
    next result hr =>
      unfold pruneStruct at hr
      split at hr
      · simp at hr
      · simp only [Option.some.injEq] at hr
        subst hr
        simp only [removeReferences, List.mem_filter]
        refine ⟨h2, ?_⟩
        rw [Bool.not_eq_true', Bool.eq_false_iff]
        intro hc
        simp only [List.contains_iff_mem, List.mem_filterMap] at hc
        obtain ⟨⟨id, kind⟩, hn, hr⟩ := hc
        split at hr
        next hcond =>
          simp only [Option.some.injEq] at hr
          subst hr
          simp only [Bool.and_eq_true, beq_iff_eq] at hcond
          rw [hcond.1, c2n] at hn
          exact notKind _ _ (by decide) hn hv
        next => simp at hr
    next =>
      simp only [dropStructTrees, removeReferences, List.mem_filter]
      refine ⟨h2, ?_⟩
      rw [Bool.not_eq_true', Bool.eq_false_iff]
      intro hc
      simp only [List.contains_iff_mem, List.mem_flatMap] at hc
      obtain ⟨⟨r, kind⟩, hn, hx⟩ := hc
      split at hx
      next hk =>
        simp only [beq_iff_eq] at hk
        subst hk
        rw [c2n] at hn
        exact hspare r v hn (structForbidden_mono _ d c2n c2e r v hx) hv
      next => simp at hx
  obtain ⟨_, sn, _⟩ := prunedSnapshot_sub d removed
  -- outline promotion
  have h4 : (u, Label.kids, v) ∈ (promoteOutlineGraph (prunedSnapshot d removed) (destinationEnv d) removed).edges := by
    unfold promoteOutlineGraph
    split
    · exact h3
    next o ho =>
      simp only [List.mem_append]
      left; left
      simp only [List.mem_filter]
      refine ⟨h3, ?_⟩
      have itemKind : ∀ x, x ∈ (outlinesEntries (outlineChain (prunedSnapshot d removed) (prunedSnapshot d removed).nodes.length
          (edgeTarget (prunedSnapshot d removed) o .first))).filterMap (fun (id, dst) =>
            if dst.any (removedDestIds (prunedSnapshot d removed) (destinationEnv d) removed).contains then some id
            else none) → (x, NodeKind.outlineItem) ∈ d.nodes := by
        intro x hx
        simp only [List.mem_filterMap] at hx
        obtain ⟨⟨y, dst⟩, hy, hr⟩ := hx
        split at hr
        · simp only [Option.some.injEq] at hr
          subst hr
          rw [← sn]
          exact outlineWalk_kind (prunedSnapshot d removed) _ _ _ _ y (outlinesEntries_fst _ y dst hy)
        · simp at hr
      have uNot : ¬ (u, NodeKind.outlineItem) ∈ d.nodes := fun hx =>
        absurd (kind_unique d.nodes u _ _ hwf.ids_unique hx hu) (by decide)
      have vNot : ¬ (v, NodeKind.outlineItem) ∈ d.nodes := fun hx =>
        notKind v _ (by decide) hx hv
      simp only [Bool.and_eq_true, Bool.not_eq_eq_eq_not, Bool.not_true]
      refine ⟨⟨by simp [outlineLabels], ?_⟩, ?_⟩
      · rw [Bool.eq_false_iff]; intro hc
        exact uNot (itemKind u (List.contains_iff_mem.mp hc))
      · rw [Bool.eq_false_iff]; intro hc
        exact vNot (itemKind v (List.contains_iff_mem.mp hc))
  -- removed names
  have h5 : (u, Label.kids, v) ∈ (pruneRemovedNames (promoteOutlineGraph (prunedSnapshot d removed) (destinationEnv d)
      removed) (removedNames d removed)).edges := by
    simp only [pruneRemovedNames, List.mem_filter]
    refine ⟨h4, ?_⟩
    rw [Bool.not_eq_true', Bool.eq_false_iff]
    intro hc
    simp only [namedRemoved, List.any_eq_true, Bool.and_eq_true, beq_iff_eq] at hc
    obtain ⟨⟨id, kind⟩, hn, hid, hk⟩ := hc
    subst hid
    rw [(promoteOutlineGraph_nodes_root _ _ _).1, sn] at hn
    cases kind <;> simp at hk
    exact notKind _ _ (by simp) hn hv
  -- links and removed references
  rw [prunePages_ok d p removed w h]
  simp only [removeReferences, pruneLinksFromSnapshot, List.mem_filter]
  refine ⟨⟨h5, by simp⟩, ?_⟩
  simpa using hvr

end NokoSpec.Plugins.Pdf
