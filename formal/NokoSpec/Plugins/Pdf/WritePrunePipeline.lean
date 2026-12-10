import NokoSpec.Plugins.Pdf.WritePrune

namespace NokoSpec.Plugins.Pdf

/-- Clean links in the current graph using the pre-cleaning snapshot to resolve
GoTo actions. Earlier passes may already have removed an action's destination
edge from the current graph. -/
def pruneLinksFromSnapshot (d snapshot : Doc) (env : DestinationEnv)
    (removed : List Nat) : Doc :=
  { d with edges := d.edges.filter fun (_, label, target) =>
    !((label == .dest || label == .openAction) &&
      targetRemoved env removed 129 (.reference target)) &&
    !(label == .a && snapshot.nodes.contains (target, .gotoAction) &&
      snapshot.edges.any (fun (source, kind, dest) => source == target && kind == .dest &&
        targetRemoved env removed 129 (.reference dest))) }

/-- A GoTo remains identifiable from the snapshot even if its destination
edge has already been deleted from the graph being cleaned. -/
private theorem pruneLinksFromSnapshot_removed_goto (d snapshot : Doc)
    (env : DestinationEnv) (removed : List Nat) (source action dest : Nat)
    (ha : (action, .gotoAction) ∈ snapshot.nodes)
    (he : (action, .dest, dest) ∈ snapshot.edges)
    (hd : targetRemoved env removed 129 (.reference dest) = true) :
    (source, .a, action) ∉ (pruneLinksFromSnapshot d snapshot env removed).edges := by
  simp [pruneLinksFromSnapshot, ha]
  intro _
  exact ⟨action, .dest, dest, he, rfl, rfl, hd⟩

/-- The filtering passes without outline promotion or removed-name pruning.
The full pipeline in Rust order is `prunePages` in WriteBridge.lean. -/
def prunePagesCore (d : Doc) (removed : List Nat) : Except PdfErr (Doc × List Warning) :=
  match directFileOnRemovedPage d removed with
  | .error e => .error e
  | .ok _ =>
    let files := pruneFilesAndWidgets (stripXfa d removed) removed
    let result := applyStructPruning files removed
    let env := destinationEnv d
    let snapshot := result.1
    let cleaned := removeReferences (pruneLinksFromSnapshot result.1 snapshot env removed) removed
    .ok (cleaned, if result.2 then [.structureFallback] else [])

/-- A destination edge rejected by the original catalog environment is absent
from both the pruned graph and its garbage-collected projection. -/
theorem prunePagesCore_removed_destination (d p : Doc) (removed : List Nat)
    (warnings : List Warning) (h : prunePagesCore d removed = .ok (p, warnings))
    (source target : Nat) (label : Label)
    (hl : label = .dest ∨ label = .openAction)
    (hd : targetRemoved (destinationEnv d) removed 129 (.reference target) = true) :
    (source, label, target) ∉ p.edges ∧ (source, label, target) ∉ (gc p).edges := by
  have absent : (source, label, target) ∉ p.edges := by
    unfold prunePagesCore at h
    split at h
    next e he => simp at h
    next a he =>
      simp only [Except.ok.injEq, Prod.mk.injEq] at h
      rw [← h.1]
      intro member
      have member' := (List.mem_filter.mp member).1
      exact pruneLinks_removed_destination _ _ _ source target label hl hd member'
  exact ⟨absent, fun member => absent (List.mem_filter.mp member).1⟩

/-- Resolve a catalog name through its referenced page before pruning links. -/
theorem prunePagesCore_removed_named_destination (d p : Doc) (removed : List Nat)
    (warnings : List Warning) (h : prunePagesCore d removed = .ok (p, warnings))
    (source nameNode page : Nat) (key : String) (label : Label)
    (hl : label = .dest ∨ label = .openAction)
    (hname : (destinationEnv d).objects.lookup nameNode = some (.name key))
    (hbinding : (destinationEnv d).names.lookup key = some (.reference page))
    (hobject : (destinationEnv d).objects.lookup page = some (.page page))
    (hpage : page ∈ removed) :
    (source, label, nameNode) ∉ p.edges ∧ (source, label, nameNode) ∉ (gc p).edges :=
  prunePagesCore_removed_destination d p removed warnings h source nameNode label hl
    (named_reference_destination_removed (destinationEnv d) removed key nameNode page
      hname hbinding hobject hpage)

/-- A named GoTo is unlinked when its action and destination survive the
preceding structure pass. The premises describe that intermediate graph. -/
theorem prunePagesCore_removed_named_goto (d p : Doc) (removed : List Nat)
    (warnings : List Warning) (h : prunePagesCore d removed = .ok (p, warnings))
    (source action nameNode page : Nat) (key : String)
    (ha : (action, .gotoAction) ∈
      (applyStructPruning (pruneFilesAndWidgets (stripXfa d removed) removed) removed).1.nodes)
    (he : (action, .dest, nameNode) ∈
      (applyStructPruning (pruneFilesAndWidgets (stripXfa d removed) removed) removed).1.edges)
    (hname : (destinationEnv d).objects.lookup nameNode = some (.name key))
    (hbinding : (destinationEnv d).names.lookup key = some (.reference page))
    (hobject : (destinationEnv d).objects.lookup page = some (.page page))
    (hpage : page ∈ removed) :
    (source, .a, action) ∉ p.edges ∧ (source, .a, action) ∉ (gc p).edges := by
  have absent : (source, .a, action) ∉ p.edges := by
    unfold prunePagesCore at h
    split at h
    next e he' => simp at h
    next a he' =>
      simp only [Except.ok.injEq, Prod.mk.injEq] at h
      rw [← h.1]
      intro member
      exact pruneLinks_removed_goto _ _ _ source action nameNode ha he
        (named_reference_destination_removed (destinationEnv d) removed key nameNode page
          hname hbinding hobject hpage) (List.mem_filter.mp member).1
  exact ⟨absent, fun member => absent (List.mem_filter.mp member).1⟩

/-- The final pass removes every edge into the removed set. -/
theorem core_no_retained_edge_into_removed (d p : Doc) (removed : List Nat)
    (warnings : List Warning) (h : prunePagesCore d removed = .ok (p, warnings))
    (u v : Nat) (label : Label) (member : (u, label, v) ∈ (gc p).edges) :
    v ∉ removed := by
  unfold prunePagesCore at h
  split at h
  next e he => simp at h
  next a he =>
    simp only [Except.ok.injEq, Prod.mk.injEq] at h
    rw [← h.1] at member
    simp only [gc, subgraph, List.mem_filter] at member
    exact no_edge_into_forbidden _ removed u v label member.1

/-- Traversal cannot enter forbidden nodes if no graph edge targets them. -/
theorem reachFuelSteps_avoids_of_no_incoming (d : Doc) (removed seen : List Nat)
    (fuel : Nat) (initial : ∀ x ∈ seen, x ∉ removed)
    (edges : ∀ u l v, (u, l, v) ∈ d.edges → v ∉ removed) :
    ∀ x ∈ reachFuelSteps d [] fuel seen, x ∉ removed := by
  induction fuel generalizing seen with
  | zero => exact initial
  | succ fuel ih =>
    apply ih
    intro x hx
    simp only [expand, List.mem_append, List.mem_filterMap] at hx
    rcases hx with hx | ⟨⟨u, l, v⟩, he, hv⟩
    · exact initial x hx
    · simp only at hv
      split at hv
      next cond =>
        simp only [Option.some.injEq] at hv
        subst v
        exact edges u l x he
      next => contradiction

/-- Filtering passes preserve the original nodes and root and introduce no edges. -/
theorem prunePagesCore_edges_subset_nodes_root (d p : Doc) (removed : List Nat)
    (warnings : List Warning) (h : prunePagesCore d removed = .ok (p, warnings)) :
    (∀ e, e ∈ p.edges → e ∈ d.edges) ∧ p.nodes = d.nodes ∧ p.root = d.root := by
  unfold prunePagesCore at h
  split at h
  next e he => simp at h
  next a he =>
    simp only [Except.ok.injEq, Prod.mk.injEq] at h
    rw [← h.1]
    constructor
    · intro e hm
      simp only [removeReferences, List.mem_filter] at hm
      have hm := pruneLinks_edges_subset _ _ _ e hm.1
      simp only [applyStructPruning] at hm
      split at hm
      next result hr =>
        unfold pruneStruct at hr
        split at hr
        next hc => simp at hr
        next hc =>
          simp only [Option.some.injEq] at hr
          subst result
          simp only [removeReferences, List.mem_filter] at hm
          have hm := hm.1
          simp only [pruneFilesAndWidgets, removeReferences, List.mem_filter] at hm
          have hm := hm.1.1
          unfold stripXfa at hm
          split at hm <;> simp_all only [List.mem_filter]
      next hr =>
        simp only [dropStructTrees, removeReferences, List.mem_filter] at hm
        have hm := hm.1
        simp only [pruneFilesAndWidgets, removeReferences, List.mem_filter] at hm
        have hm := hm.1.1
        unfold stripXfa at hm
        split at hm <;> simp_all only [List.mem_filter]
    · simp only [removeReferences, pruneLinksFromSnapshot, applyStructPruning]
      split
      next result hr =>
        unfold pruneStruct at hr
        split at hr
        next hc => simp at hr
        next hc =>
          simp only [Option.some.injEq] at hr
          subst result
          simp only [removeReferences, pruneFilesAndWidgets]
          unfold stripXfa
          split <;> simp
      next hr =>
        simp only [dropStructTrees, removeReferences, pruneFilesAndWidgets]
        unfold stripXfa
        split <;> simp

/-- The later filtering passes cannot restore an edge removed by stripXfa. -/
theorem prunePagesCore_edges_subset_stripXfa (d p : Doc) (removed : List Nat)
    (warnings : List Warning) (h : prunePagesCore d removed = .ok (p, warnings)) :
    ∀ e, e ∈ p.edges → e ∈ (stripXfa d removed).edges := by
  unfold prunePagesCore at h
  split at h
  next e he => simp at h
  next a he =>
    simp only [Except.ok.injEq, Prod.mk.injEq] at h
    rw [← h.1]
    intro e hm
    simp only [removeReferences, List.mem_filter] at hm
    have hm := pruneLinks_edges_subset _ _ _ e hm.1
    simp only [applyStructPruning] at hm
    split at hm
    next result hr =>
      unfold pruneStruct at hr
      split at hr
      next hc => simp at hr
      next hc =>
        simp only [Option.some.injEq] at hr
        subst result
        simp only [removeReferences, pruneFilesAndWidgets, List.mem_filter] at hm
        exact hm.1.1.1
    next hr =>
      simp only [dropStructTrees, removeReferences, pruneFilesAndWidgets, List.mem_filter] at hm
      exact hm.1.1.1

/-- Successful pruning retains no XFA edge on the original catalog form. -/
theorem prunePagesCore_xfa_absent (d p : Doc) (removed : List Nat)
    (warnings : List Warning) (h : prunePagesCore d removed = .ok (p, warnings))
    (form value : Nat) (hne : removed ≠ [])
    (hform : (d.root, .acroForm, form) ∈ d.edges) :
    (form, .xfa, value) ∉ (gc p).edges := by
  intro hm
  simp only [gc, subgraph, List.mem_filter] at hm
  exact xfa_absent_when_any_removed d removed form value hne hform
    (prunePagesCore_edges_subset_stripXfa d p removed warnings h _ hm.1)

theorem reachFuelSteps_no_incoming_mono (d : Doc) (removed : List Nat)
    (fuel : Nat) (xs ys : List Nat)
    (edges : ∀ u l v, (u, l, v) ∈ d.edges → v ∉ removed)
    (initial : ∀ x, x ∈ xs → x ∈ ys) :
    ∀ x, x ∈ reachFuelSteps d [] fuel xs → x ∈ reachFuelSteps d removed fuel ys := by
  induction fuel generalizing xs ys with
  | zero => exact initial
  | succ fuel ih =>
    apply ih _ _
    intro x hx
    simp only [expand, List.mem_append, List.mem_filterMap] at hx ⊢
    rcases hx with hx | ⟨⟨u, l, v⟩, he, hv⟩
    · exact Or.inl (initial x hx)
    · simp only at hv
      split at hv
      next cond =>
        simp only [Option.some.injEq] at hv
        subst v
        by_cases hm : x ∈ ys
        · exact Or.inl hm
        · right
          exact ⟨(u, l, x), he, by simp [initial u cond.1, edges u l x he, hm]⟩
      next => contradiction

/-- Garbage-collected output remains reachable in the original graph without
    crossing a removed page, provided the catalog itself is retained. -/
theorem core_privacy_retained_reachable_avoiding_removed (d p : Doc) (removed : List Nat)
    (warnings : List Warning) (h : prunePagesCore d removed = .ok (p, warnings))
    (root_kept : d.root ∉ removed) (id : Nat) (kind : NodeKind)
    (member : (id, kind) ∈ (gc p).nodes) : id ∈ reachAvoiding d d.root removed := by
  obtain ⟨edges_subset, nodes_eq, root_eq⟩ := prunePagesCore_edges_subset_nodes_root d p removed warnings h
  have incoming : ∀ u l v, (u, l, v) ∈ p.edges → v ∉ removed := by
    intro u l v he
    unfold prunePagesCore at h
    split at h
    next e he' => simp at h
    next a he' =>
      simp only [Except.ok.injEq, Prod.mk.injEq] at h
      rw [← h.1] at he
      exact no_edge_into_forbidden _ removed u v l he
  have reach : id ∈ reachable p p.root := by
    simpa [gc, subgraph] using (List.mem_filter.mp member).2
  simp only [reachable, reachAvoiding, List.not_mem_nil, ↓reduceIte, reachFuel,
    Oracle.Fuel.clamp, Nat.min_self] at reach
  have avoid := reachFuelSteps_no_incoming_mono p removed p.nodes.length [p.root] [p.root]
    incoming (fun _ hx => hx) id reach
  have original := reachFuelSteps_mono p d removed [p.root] [d.root] p.nodes.length
    edges_subset (by simp [root_eq]) id avoid
  simpa [reachAvoiding, root_kept, reachFuel, Oracle.Fuel.clamp, nodes_eq] using original

/-- The catalog must be outside the removed set: otherwise garbage collection
retains its root while avoiding reachability is empty. A Doc-level proof must
derive this premise from page selection and document well-formedness. -/
example : let d : Doc := ⟨[(0, .catalog)], [], 0⟩
    prunePagesCore d [0] = .ok (d, []) ∧
      (0, .catalog) ∈ (gc d).nodes ∧ 0 ∉ reachAvoiding d d.root [0] := by
  dsimp only
  constructor
  · rfl
  · constructor <;> decide

theorem core_removed_pages_unreachable (d p : Doc) (removed : List Nat)
    (warnings : List Warning) (h : prunePagesCore d removed = .ok (p, warnings))
    (root_kept : d.root ∉ removed) (id : Nat) (kind : NodeKind)
    (member : (id, kind) ∈ (gc p).nodes) : id ∉ removed :=
  reachAvoiding_avoids d d.root removed id
    (core_privacy_retained_reachable_avoiding_removed d p removed warnings h root_kept id kind member)

/-- A removed page cannot survive garbage collection when the root is kept. -/
theorem core_removed_pages_not_retained (d p : Doc) (removed : List Nat)
    (warnings : List Warning) (h : prunePagesCore d removed = .ok (p, warnings))
    (root_kept : p.root ∉ removed) (id : Nat) (kind : NodeKind)
    (member : (id, kind) ∈ (gc p).nodes) : id ∉ removed := by
  have incoming : ∀ u l v, (u, l, v) ∈ p.edges → v ∉ removed := by
    intro u l v he
    unfold prunePagesCore at h
    split at h
    next e he' => simp at h
    next a he' =>
      simp only [Except.ok.injEq, Prod.mk.injEq] at h
      rw [← h.1] at he
      exact no_edge_into_forbidden _ removed u v l he
  have reach : id ∈ reachable p p.root := by
    simpa [gc, subgraph] using (List.mem_filter.mp member).2
  simp only [reachable, reachAvoiding, List.not_mem_nil, ↓reduceIte, reachFuel,
    Oracle.Fuel.clamp, Nat.min_self] at reach
  exact reachFuelSteps_avoids_of_no_incoming p removed [p.root] p.nodes.length
    (by simpa using root_kept) incoming id reach

end NokoSpec.Plugins.Pdf
