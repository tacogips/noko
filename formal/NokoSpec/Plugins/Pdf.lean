import NokoSpec.Plugins.Pdf.WritePagesKids
import NokoSpec.Plugins.Pdf.PageOps
import NokoSpec.Plugins.Pdf.ReadCli
import NokoSpec.Plugins.Pdf.WriteFieldFixpoint
import NokoSpec.Plugins.Pdf.WriteGraph
import NokoSpec.Plugins.Pdf.WritePages
import NokoSpec.Plugins.Pdf.WriteTrees

namespace NokoSpec.Plugins.Pdf

/-- A successful document extraction necessarily uses a successful page
selection, so its page map covers exactly the caller's selected positions. -/
theorem extractPages_selection_pageMap (d result : Doc) (indices : List Nat)
    (warnings : List Warning)
    (output : extractPages d indices = .ok (result, warnings)) :
    ∃ kept, extractPageSelection (docPages d) indices = .ok kept ∧
      kept.length = indices.length ∧
      (∀ new, 1 ≤ new → new ≤ indices.length →
        ∃ old, (old, new) ∈ pageMap indices) := by
  cases selection : extractPageSelection (docPages d) indices with
  | error err => simp [extractPages, selection, Bind.bind, Except.bind] at output
  | ok kept =>
    refine ⟨kept, rfl, extractPageSelection_length _ _ _ selection, ?_⟩
    have valid : validPageSelection (docPages d).length indices = true := by
      unfold extractPageSelection at selection
      split at selection
      next h => exact h
      next => contradiction
    exact (validPageSelection_pageMap_bijective _ _ valid).2

/-- The selection used by a successful extraction follows caller order and its
index map is injective and covers every output position. -/
theorem extractPages_selection_order_and_map (d result : Doc) (indices : List Nat)
    (warnings : List Warning)
    (output : extractPages d indices = .ok (result, warnings)) :
    ∃ kept, extractPageSelection (docPages d) indices = .ok kept ∧
      kept = indices.map (fun i => (docPages d)[i - 1]!) ∧
      (∀ old new new', (old, new) ∈ pageMap indices →
        (old, new') ∈ pageMap indices → new = new') ∧
      (∀ new, 1 ≤ new → new ≤ indices.length →
        ∃ old, (old, new) ∈ pageMap indices) := by
  cases selection : extractPageSelection (docPages d) indices with
  | error err => simp [extractPages, selection, Bind.bind, Except.bind] at output
  | ok kept =>
    have valid : validPageSelection (docPages d).length indices = true := by
      unfold extractPageSelection at selection
      split at selection
      next h => exact h
      next => contradiction
    exact ⟨kept, rfl, extractPageSelection_order _ _ _ selection,
      (validPageSelection_pageMap_bijective _ _ valid).1,
      (validPageSelection_pageMap_bijective _ _ valid).2⟩

/-- Each extraction output position has exactly one caller-supplied page number. -/
theorem extractPages_selection_unique_source (d result : Doc) (indices : List Nat)
    (warnings : List Warning)
    (_output : extractPages d indices = .ok (result, warnings)) :
    ∀ new, 1 ≤ new → new ≤ indices.length →
      ∃ old, (old, new) ∈ pageMap indices ∧
        ∀ old', (old', new) ∈ pageMap indices → old' = old := by
  intro new lower upper
  exact pageMap_unique_source indices new lower upper

/-- A successful extraction selects pages in caller order, and each output
position identifies exactly one caller-supplied source page number. -/
theorem extractPages_selection_order_and_unique_source (d result : Doc)
    (indices : List Nat) (warnings : List Warning)
    (output : extractPages d indices = .ok (result, warnings)) :
    ∃ kept, extractPageSelection (docPages d) indices = .ok kept ∧
      kept = indices.map (fun i => (docPages d)[i - 1]!) ∧
      kept.length = indices.length ∧
      ∀ new, 1 ≤ new → new ≤ kept.length →
        ∃ old, (old, new) ∈ pageMap indices ∧
          ∀ old', (old', new) ∈ pageMap indices → old' = old := by
  obtain ⟨kept, selection, order, _, _⟩ :=
    extractPages_selection_order_and_map d result indices warnings output
  have len := extractPageSelection_length _ _ _ selection
  refine ⟨kept, selection, order, len, ?_⟩
  intro new lower upper
  exact pageMap_unique_source indices new lower (by simpa [len] using upper)

/-- A successful document deletion uses an order-preserving selection. -/
theorem deletePages_selection_sublist (d result : Doc) (indices : List Nat)
    (warnings : List Warning)
    (output : deletePages d indices = .ok (result, warnings)) :
    ∃ kept, deletePageSelection (docPages d) indices = .ok kept ∧
      kept.Sublist (docPages d) := by
  cases selection : deletePageSelection (docPages d) indices with
  | error err => simp [deletePages, selection, Bind.bind, Except.bind] at output
  | ok kept => exact ⟨kept, rfl, deletePageSelection_sublist _ _ _ selection⟩

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

/-- Deleting pages preserves distinctness of the input page identifiers. -/
theorem deletePageSelection_nodup (pages indices kept : List Nat)
    (selection : deletePageSelection pages indices = .ok kept)
    (distinct : pages.Nodup) : kept.Nodup := by
  exact (deletePageSelection_sublist pages indices kept selection).nodup distinct

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

/-- Flattening retains the type of every original page. -/
theorem flattenPages_preserves_page (d : Doc) (kept : List Nat) (page : Nat)
    (h : (page, .page) ∈ d.nodes) : (page, .page) ∈ (flattenPages d kept).nodes := by
  simp [flattenPages, h]

/-- A typed page is returned immediately by a nonempty bounded walk. -/
theorem pageTreePages_of_page (d : Doc) (fuel page : Nat)
    (h : (page, .page) ∈ d.nodes) : pageTreePages d (fuel + 1) page = [page] := by
  simp [pageTreePages, h]

end NokoSpec.Plugins.Pdf


namespace NokoSpec.Plugins.Pdf

/-- The replacement Pages node cannot be mistaken for an input page. -/
theorem flattenPages_fresh_not_page (d : Doc) (kept : List Nat) :
    (freshPageTreeId d, .page) ∉ (flattenPages d kept).nodes := by
  simp [flattenPages, freshPageTreeId_not_node]

/-- Any retained input page leaves enough fuel for the three-node flat walk. -/
theorem flattenPages_page_fuel (d : Doc) (kept : List Nat) (page : Nat)
    (h : (page, .page) ∈ d.nodes) :
    3 ≤ (flattenPages d kept).nodes.length + 1 := by
  have hn : 0 < d.nodes.length := List.length_pos_of_mem h
  simp [flattenPages]
  omega

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

private theorem occurrence_of_member (parent : Option Nat) (ts : List OutlineTree)
    (t : OutlineTree) (h : t ∈ ts) : OutlineOccurrence parent ts parent t := by
  induction ts with
  | nil => simp at h
  | cons x xs ih =>
    simp only [List.mem_cons] at h
    rcases h with rfl | h
    · exact .here
    · exact .later (ih h)

private theorem occurrence_direct_child (parent enclosing : Option Nat) (ts : List OutlineTree)
    (t : OutlineTree) (occ : OutlineOccurrence parent ts enclosing t)
    (id : Nat) (dest : Option Nat) (closed : Bool) (cs : List OutlineTree)
    (eq : t = .item id dest closed cs) (child : OutlineTree) (hc : child ∈ cs) :
    OutlineOccurrence parent ts (some id) child := by
  induction occ with
  | here =>
    cases eq
    exact .child (occurrence_of_member (some id) cs child hc)
  | child _ ih => exact .child (ih eq)
  | later _ ih => exact .later (ih eq)

/-- A direct child of a source item has a uniquely identified relinked record
with that item as its parent. -/
theorem relink_parent_of_child (parent enclosing : Option Nat) (ts : List OutlineTree)
    (id : Nat) (dest : Option Nat) (closed : Bool) (cs : List OutlineTree)
    (occ : OutlineOccurrence parent ts enclosing (.item id dest closed cs))
    (child : OutlineTree) (hc : child ∈ cs)
    (hnd : (flattenOutlines ts).Nodup) :
    ∃ k ∈ relink parent ts, k.id = outlineId child ∧ k.parent = some id ∧
      ∀ k' ∈ relink parent ts, k'.id = outlineId child → k' = k := by
  have child_occ := occurrence_direct_child parent enclosing ts _ occ id dest closed cs rfl child hc
  obtain ⟨k, hk, hi, hp, _⟩ := relink_occurrence_record parent none (some id) ts child child_occ
  refine ⟨k, hk, hi, hp, ?_⟩
  intro k' hk' hi'
  exact relink_record_unique parent ts hnd k' k hk' hk (hi'.trans hi.symm)

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

/-- Every top-level source item has a record with the supplied parent. -/
theorem relink_top_level_parent (parent : Option Nat) (ts : List OutlineTree)
    (t : OutlineTree) (ht : t ∈ ts) :
    ∃ k ∈ relink parent ts, k.id = outlineId t ∧ k.parent = parent := by
  obtain ⟨k, hk, hi, hp, _⟩ :=
    relink_occurrence_record parent none parent ts t (occurrence_of_member parent ts t ht)
  exact ⟨k, hk, hi, hp⟩

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

/-- Filtering the old edges cannot introduce edges from the fresh tree node. -/
theorem flattenPages_old_edges_no_fresh (d : Doc) (kept : List Nat)
    (label : Label) (v : Nat) :
    (freshPageTreeId d, label, v) ∉
      d.edges.filter (fun (u, l, _) =>
        !(u == d.root && (l == .kids || l == .pages)) &&
          !(kept.contains u && (l == .parent || l == .resources ||
            l == .mediaBox || l == .cropBox || l == .rotate))) := by
  intro h
  exact freshPageTreeId_no_outgoing_edge d label v ((List.mem_filter.mp h).1)

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

/-- Flattening an empty selection yields an empty page walk. -/
theorem docPages_flattenPages_empty (d : Doc)
    (root_not_page : (d.root, .page) ∉ d.nodes) :
    docPages (flattenPages d []) = [] := by
  simp [docPages, flattenPages, pageTreePages, root_not_page,
    freshPageTreeId_not_node, List.filterMap_append]
  constructor
  · intro v u l he hf hu hl
    subst u
    simp_all
  constructor
  · intro v u l he hf hu hl
    subst u
    exact False.elim (freshPageTreeId_no_outgoing_edge d l v he)
  · intro h _
    have := root_lt_freshPageTreeId d
    omega

end NokoSpec.Plugins.Pdf
