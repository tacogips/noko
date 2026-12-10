import NokoSpec.Plugins.Pdf.WriteBridge

namespace NokoSpec.Plugins.Pdf

/-- Traverse page-tree Kids in document order, bounding malformed cycles. -/
def pageTreePages (d : Doc) : Nat → Nat → List Nat
  | 0, _ => []
  | fuel + 1, id =>
    if (id, .page) ∈ d.nodes then [id]
    else (d.edges.filterMap fun (u, label, v) =>
      if u == id && (label == .kids || (id == d.root && label == .pages))
      then some v else none).flatMap
        (pageTreePages d fuel)

def docPages (d : Doc) : List Nat := pageTreePages d (d.nodes.length + 1) d.root

/-- The bounded page walk lists distinct, explicitly typed page nodes. -/
def PageTreeWellFormed (d : Doc) : Prop :=
  (docPages d).Nodup ∧ ∀ page ∈ docPages d, (page, .page) ∈ d.nodes

/-- Every page selected by the bounded tree walk is explicitly a page node. -/
theorem pageTreePages_mem_page (d : Doc) (fuel id page : Nat)
    (h : page ∈ pageTreePages d fuel id) : (page, .page) ∈ d.nodes := by
  induction fuel generalizing id with
  | zero => simp [pageTreePages] at h
  | succ fuel ih =>
    simp only [pageTreePages] at h
    split at h
    next hp =>
      simp only [List.mem_singleton] at h
      simpa [h] using hp
    next hp =>
      simp only [List.mem_flatMap] at h
      obtain ⟨child, _, hc⟩ := h
      exact ih child hc

/-- The catalog root is never among the removed pages when it is not a page. -/
theorem docPages_removed_root_kept (d : Doc) (kept : List Nat)
    (root_not_page : (d.root, .page) ∉ d.nodes) :
    d.root ∉ (docPages d).filter (fun id => !kept.contains id) := by
  intro h
  have member : d.root ∈ docPages d := (List.mem_filter.mp h).1
  exact root_not_page (pageTreePages_mem_page d _ _ _ member)

/-- Allocate an identifier outside the node and edge identifiers in the input. -/
def freshPageTreeId (d : Doc) : Nat :=
  1 + d.edges.foldl (fun n e => max n (max e.1 e.2.2))
    (d.nodes.foldl (fun n p => max n p.1) d.root)

private theorem fold_max_bound {α : Type} (f : α → Nat) (xs : List α)
    (acc n : Nat) (h : n ≤ acc ∨ ∃ x ∈ xs, n ≤ f x) :
    n ≤ xs.foldl (fun a x => max a (f x)) acc := by
  induction xs generalizing acc with
  | nil => simpa using h
  | cons x xs ih =>
    simp only [List.foldl_cons]
    apply ih
    rcases h with h | ⟨y, hy, hn⟩
    · exact Or.inl (Nat.le_trans h (Nat.le_max_left _ _))
    · simp only [List.mem_cons] at hy
      rcases hy with rfl | hy
      · exact Or.inl (Nat.le_trans hn (Nat.le_max_right _ _))
      · exact Or.inr ⟨y, hy, hn⟩

/-- The newly allocated page-tree identifier is above the original root. -/
theorem root_lt_freshPageTreeId (d : Doc) : d.root < freshPageTreeId d := by
  have hn := fold_max_bound (fun p : Nat × NodeKind => p.1) d.nodes d.root d.root
    (Or.inl (Nat.le_refl _))
  have he := fold_max_bound (fun e : Nat × Label × Nat => max e.1 e.2.2)
    d.edges _ d.root (Or.inl hn)
  simp only [freshPageTreeId]
  omega

/-- No original node uses the newly allocated page-tree identifier. -/
theorem freshPageTreeId_not_node (d : Doc) (kind : NodeKind) :
    (freshPageTreeId d, kind) ∉ d.nodes := by
  intro h
  have hn := fold_max_bound (fun p : Nat × NodeKind => p.1) d.nodes d.root
    (freshPageTreeId d) (Or.inr ⟨_, h, Nat.le_refl _⟩)
  have he := fold_max_bound (fun e : Nat × Label × Nat => max e.1 e.2.2)
    d.edges _ (freshPageTreeId d) (Or.inl hn)
  simp only [freshPageTreeId] at he
  omega

/-- A selected input page cannot be the newly allocated page-tree node. -/
theorem page_ne_freshPageTreeId (d : Doc) (page : Nat)
    (hpage : (page, .page) ∈ d.nodes) : page ≠ freshPageTreeId d := by
  intro h
  subst page
  exact freshPageTreeId_not_node d .page hpage

/-- A selected page cannot be the root when the root is not a page. -/
theorem page_ne_root (d : Doc) (page : Nat)
    (root_not_page : (d.root, .page) ∉ d.nodes)
    (hpage : (page, .page) ∈ d.nodes) : page ≠ d.root := by
  intro h
  subst page
  exact root_not_page hpage

/-- Both endpoints of every original edge precede the fresh identifier. -/
theorem edge_endpoints_lt_freshPageTreeId (d : Doc) (u v : Nat) (label : Label)
    (h : (u, label, v) ∈ d.edges) :
    u < freshPageTreeId d ∧ v < freshPageTreeId d := by
  have he := fold_max_bound (fun e : Nat × Label × Nat => max e.1 e.2.2)
    d.edges (d.nodes.foldl (fun n p => max n p.1) d.root) (max u v)
    (Or.inr ⟨(u, label, v), h, Nat.le_refl _⟩)
  simp only [freshPageTreeId]
  constructor <;> omega

/-- No input edge can originate at the newly allocated page-tree node. -/
theorem freshPageTreeId_no_outgoing_edge (d : Doc) (label : Label) (v : Nat) :
    (freshPageTreeId d, label, v) ∉ d.edges := by
  intro h
  have bound := (edge_endpoints_lt_freshPageTreeId d _ _ _ h).1
  exact (Nat.lt_irrefl _) bound

/-- Follow the first parent edge, bounded by the number of graph nodes. -/
def pageAncestors (d : Doc) : Nat → Nat → List Nat
  | 0, _ => []
  | fuel + 1, id =>
    match d.edges.find? (fun (u, label, _) => u == id && label == .parent) with
    | none => []
    | some (_, _, parent) => parent :: pageAncestors d fuel parent

/-- Structural assumptions needed when replacing the old page tree. -/
def PageTreeFlattenable (d : Doc) : Prop :=
  PageTreeWellFormed d ∧
  (d.root, .page) ∉ d.nodes ∧
  (∀ page ∈ docPages d, ∀ ancestor ∈ pageAncestors d d.nodes.length page,
    ancestor ≠ d.root ∧ (ancestor, .pagesNode) ∈ d.nodes ∧
      ancestor ∉ docPages d) ∧
  (∀ kind, (freshPageTreeId d, kind) ∉ d.nodes)

/-- Find the closest page-tree attribute, preferring the page's own value. -/
def inheritedPageAttribute (d : Doc) (page : Nat) (label : Label) : Option Nat :=
  (page :: pageAncestors d d.nodes.length page).findSome? fun id =>
    (d.edges.find? (fun (u, l, _) => u == id && l == label)).map (·.2.2)

/-- Install a new ordered page tree while preserving old objects for pruning. -/
def flattenPages (d : Doc) (kept : List Nat) : Doc :=
  let fresh := freshPageTreeId d
  let nodes := d.nodes ++ [(fresh, .pagesNode)]
  let edges := d.edges.filter fun (u, label, _) =>
    !(u == d.root && (label == .kids || label == .pages)) &&
      !(kept.contains u && (label == .parent ||
        label == .resources || label == .mediaBox || label == .cropBox || label == .rotate))
  let attributes := kept.flatMap fun id =>
    [Label.resources, .mediaBox, .cropBox, .rotate].filterMap fun label =>
      (inheritedPageAttribute d id label).map fun value => (id, label, value)
  ⟨nodes, edges ++ attributes ++ [(d.root, .pages, fresh)] ++
      kept.map (fun id => (fresh, .kids, id)) ++
      kept.map (fun id => (id, .parent, fresh)), d.root⟩

/-- Rust removes old page-tree objects and removed pages after pruning. -/
def finishFlatten (original flattened : Doc) (removed : List Nat) : Doc :=
  let old := (docPages original).flatMap (pageAncestors original original.nodes.length)
  let deleted := old ++ removed
  { flattened with
    nodes := flattened.nodes.filter fun (id, _) => !deleted.contains id
    edges := flattened.edges.filter fun (u, _, v) =>
      !deleted.contains u && !deleted.contains v }

def deletePages (d : Doc) (indices : List Nat) : Except PdfErr (Doc × List Warning) := do
  let pages := docPages d
  let kept ← deletePageSelection pages indices
  let removed := pages.filter fun id => !kept.contains id
  let flattened := flattenPages d kept
  if removed.isEmpty then
    pure (gc (finishFlatten d flattened removed), [])
  else
    let (pruned, warnings) ← prunePages flattened removed
    pure (gc (finishFlatten d pruned removed), warnings)

def extractPages (d : Doc) (indices : List Nat) : Except PdfErr (Doc × List Warning) := do
  let pages := docPages d
  let kept ← extractPageSelection pages indices
  let removed := pages.filter fun id => !kept.contains id
  let flattened := flattenPages d kept
  if removed.isEmpty then
    pure (gc (finishFlatten d flattened removed), [])
  else
    let (pruned, warnings) ← prunePages flattened removed
    pure (gc (finishFlatten d pruned removed), warnings)

def split (d : Doc) (selections : List (List Nat)) : Except PdfErr (List (Doc × List Warning)) :=
  selections.mapM (extractPages d)

/-- Finishing the flattened page tree removes the selected objects before GC,
even when the old page tree contains cycles or shared ancestors. -/
theorem finishFlatten_removed_not_retained (original flattened : Doc)
    (removed : List Nat) (id : Nat) (kind : NodeKind) (hremoved : id ∈ removed) :
    (id, kind) ∉ (gc (finishFlatten original flattened removed)).nodes := by
  simp [gc, subgraph, finishFlatten, hremoved]

/-- Successful deletion cannot retain a page excluded by the selection. -/
theorem deletePages_removed_not_retained (d result : Doc) (indices kept : List Nat)
    (warnings : List Warning)
    (selection : deletePageSelection (docPages d) indices = .ok kept)
    (output : deletePages d indices = .ok (result, warnings))
    (id : Nat) (kind : NodeKind)
    (hremoved : id ∈ (docPages d).filter (fun page => !kept.contains page)) :
    (id, kind) ∉ result.nodes := by
  simp only [deletePages, selection, Bind.bind, Except.bind] at output
  split at output
  · simp only [Pure.pure, Except.pure, Except.ok.injEq, Prod.mk.injEq] at output
    rw [← output.1]
    exact finishFlatten_removed_not_retained _ _ _ _ _ hremoved
  · split at output
    next e he => simp at output
    next p hp =>
      rcases p with ⟨pruned, ws⟩
      simp only [Pure.pure, Except.pure, Except.ok.injEq,
        Prod.mk.injEq] at output
      rw [← output.1]
      exact finishFlatten_removed_not_retained _ _ _ _ _ hremoved

/-- Successful extraction cannot retain a page excluded by the selection. -/
theorem extractPages_removed_not_retained (d result : Doc) (indices kept : List Nat)
    (warnings : List Warning)
    (selection : extractPageSelection (docPages d) indices = .ok kept)
    (output : extractPages d indices = .ok (result, warnings))
    (id : Nat) (kind : NodeKind)
    (hremoved : id ∈ (docPages d).filter (fun page => !kept.contains page)) :
    (id, kind) ∉ result.nodes := by
  simp only [extractPages, selection, Bind.bind, Except.bind] at output
  split at output
  · simp only [Pure.pure, Except.pure, Except.ok.injEq, Prod.mk.injEq] at output
    rw [← output.1]
    exact finishFlatten_removed_not_retained _ _ _ _ _ hremoved
  · split at output
    next e he => simp at output
    next p hp =>
      rcases p with ⟨pruned, ws⟩
      simp only [Pure.pure, Except.pure, Except.ok.injEq, Prod.mk.injEq] at output
      rw [← output.1]
      exact finishFlatten_removed_not_retained _ _ _ _ _ hremoved

/-- Deleting every page fails before the document is flattened or pruned. -/
theorem deletePages_all_pages_rejected (d : Doc) (indices : List Nat)
    (hvalid : validPageSelection (docPages d).length indices = true)
    (hcover : ∀ page index, (page, index) ∈ (docPages d).zipIdx → index + 1 ∈ indices) :
    deletePages d indices = .error .usage := by
  simp [deletePages, delete_all_pages_rejected (docPages d) indices hvalid hcover,
    Bind.bind, Except.bind]

/-- A malformed ParentTree may point to a page. The conservative structure
fallback then removes even an otherwise retained Kids edge into that page. -/
example :
    let d : Doc := ⟨[(0, .catalog), (1, .structRoot), (2, .numberNode),
      (3, .page), (4, .page)],
      [(0, .kids, 3), (1, .parentTree, 2), (2, .other, 3), (1, .idTree, 2)], 0⟩
    WellFormed d [4] ∧ (0, .kids, 3) ∈ d.edges ∧ 3 ∉ [4] ∧
      (3, .page) ∈ d.nodes ∧
      ∃ result warnings, prunePages d [4] = .ok (result, warnings) ∧
        (0, .kids, 3) ∉ result.edges := by
  refine ⟨⟨by decide, by decide, by decide⟩, by decide, by decide, by decide, ?_⟩
  exact ⟨_, _, rfl, by decide⟩

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

/-- A root typed as a page stops the walk before the new Pages node. -/
def flattenPageCounterexample : Doc :=
  ⟨[(0, .page), (1, .page)], [], 0⟩

theorem flattenPageCounterexample_kept_page :
    (1, .page) ∈ flattenPageCounterexample.nodes := by decide

theorem flattenPageCounterexample_result :
    docPages (flattenPages flattenPageCounterexample [1]) = [0] := by decide

/-- A page whose parent points at the catalog satisfies the stated premise,
    but finishing the flattened tree removes that catalog as an old ancestor. -/
def pageMapCounterexample : Doc :=
  ⟨[(0, .catalog), (1, .page)], [(0, .pages, 1), (1, .parent, 0)], 0⟩

theorem pageMapCounterexample_wellFormed : PageTreeWellFormed pageMapCounterexample := by
  simp [PageTreeWellFormed, pageMapCounterexample, docPages, pageTreePages]

theorem pageMapCounterexample_WF : WellFormed pageMapCounterexample [1] := by
  constructor <;> decide

theorem pageMapCounterexample_extract :
    (extractPages pageMapCounterexample [1]).map (fun result => docPages result.1) = .ok [] := by
  rfl

/-- Deletion also loses a retained page when the catalog is an old ancestor. -/
def deletePageMapCounterexample : Doc :=
  ⟨[(0, .catalog), (1, .page), (2, .page)],
    [(0, .pages, 1), (0, .pages, 2), (1, .parent, 0), (2, .parent, 0)], 0⟩

theorem deletePageMapCounterexample_wellFormed :
    PageTreeWellFormed deletePageMapCounterexample := by
  simp [PageTreeWellFormed, deletePageMapCounterexample, docPages, pageTreePages]

theorem deletePageMapCounterexample_WF : WellFormed deletePageMapCounterexample [1] := by
  constructor <;> decide

theorem deletePageMapCounterexample_delete :
    (deletePages deletePageMapCounterexample [1]).map (fun result => docPages result.1) = .ok [] := by
  rfl

end NokoSpec.Plugins.Pdf
