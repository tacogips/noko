import NokoSpec.Plugins.Pdf.WriteTrees

namespace NokoSpec.Plugins.Pdf

/-- Abstract destinations distinguish names, page arrays, references and /D dictionaries. -/
inductive Destination where
  | name (key : String)
  | page (id : Nat)
  | reference (id : Nat)
  | dict (id : Nat)
  deriving Repr, DecidableEq, BEq

structure DestinationEnv where
  names : List (String × Destination)
  objects : List (Nat × Destination)
  deriving Repr, DecidableEq, BEq

/-- Unresolved and over-depth destinations fail closed. -/
-- oracle-recursion: fuel; caller-supplied steps; targetRemoved_zero
def targetRemovedSteps (env : DestinationEnv) (removed : List Nat) : Nat → Destination → Bool
  | 0, _ => true
  | _fuel + 1, .page id => id ∈ removed
  | fuel + 1, .name key =>
      match env.names.lookup key with
      | none => true
      | some dest => targetRemovedSteps env removed fuel dest
  | fuel + 1, .reference id | fuel + 1, .dict id =>
      match env.objects.lookup id with
      | none => true
      | some dest => targetRemovedSteps env removed fuel dest

/-- The 129 evaluation steps allow 128 dereferences and one terminal page check.
Rust rejects another dereference when its depth reaches 128. -/
def targetRemoved (env : DestinationEnv) (removed : List Nat) (fuel : Nat) (dest : Destination) : Bool :=
  Oracle.Fuel.clamp (targetRemovedSteps env removed) (fun _ => 129) fuel dest

theorem targetRemoved_zero (env : DestinationEnv) (removed : List Nat) (dest : Destination) :
    targetRemoved env removed 0 dest = true := by
  simp [targetRemoved, Oracle.Fuel.clamp, targetRemovedSteps]

/-- A file is kept if a surviving page uses it directly or through an annotation. -/
def fileKept (d : Doc) (removed : List Nat) (file : Nat) : Bool :=
  d.nodes.any fun (page, kind) => kind == .page && !removed.contains page &&
    (d.edges.any (fun (u, l, v) => u == page && l == .af && v == file) ||
     d.edges.any (fun (u, l, annot) => u == page && l == .annots &&
       d.edges.any (fun (a, label, v) => a == annot && label == .fs && v == file)))

/-- A retained file has a surviving page owner, either through /AF or an
annotation's /FS; conversely either kind of ownership retains the file. -/
theorem file_kept_iff_used_by_kept_page (d : Doc) (removed : List Nat) (file : Nat) :
    fileKept d removed file = true ↔
      ∃ page, (page, .page) ∈ d.nodes ∧ page ∉ removed ∧
        ((page, .af, file) ∈ d.edges ∨
          ∃ annot, (page, .annots, annot) ∈ d.edges ∧ (annot, .fs, file) ∈ d.edges) := by
  simp [fileKept, List.any_eq_true, Prod.exists, and_assoc, and_left_comm, and_comm,
    beq_iff_eq]

def widgetRemoved (d : Doc) (removed : List Nat) (widget : Nat) : Bool :=
  d.edges.any fun (u, l, v) => u == widget && l == .p && removed.contains v

/-- A round removes field parents with a nonempty set of already removed children. -/
def fieldParentRound (d : Doc) (removed : List Nat) : List Nat :=
  removed ++ d.nodes.filterMap (fun (id, kind) =>
    let kids := d.edges.filterMap fun (u, l, v) =>
      if u == id && l == .kids then some v else none
    if kind == .field && !kids.isEmpty && kids.all removed.contains && !removed.contains id
    then some id else none)

/-- A field with at least one child is added by a pruning round when every
child has already been removed. -/
theorem field_parent_round_removes (d : Doc) (removed : List Nat) (id : Nat)
    (hfield : (id, .field) ∈ d.nodes)
    (hkids : let kids := d.edges.filterMap fun (u, l, v) =>
      if u == id && l == .kids then some v else none
      kids.isEmpty = false ∧ kids.all removed.contains = true)
    (hnew : id ∉ removed) : id ∈ fieldParentRound d removed := by
  simp only [fieldParentRound, List.mem_append, List.mem_filterMap]
  right
  refine ⟨(id, .field), hfield, ?_⟩
  have hn : removed.contains id = false := by simpa using hnew
  simp only [beq_self_eq_true, Bool.true_and, hkids.1, hkids.2, hn, Bool.not_false,
    ↓reduceIte]

-- oracle-recursion: fuel; caller-supplied steps; pruneFieldParents_zero
def pruneFieldParents (d : Doc) : Nat → List Nat → List Nat
  | 0, removed => removed
  | fuel + 1, removed => pruneFieldParents d fuel (fieldParentRound d removed)

theorem pruneFieldParents_zero (d : Doc) (removed : List Nat) :
    pruneFieldParents d 0 removed = removed := rfl

/-- A pruning round never restores a previously removed field or widget. -/
theorem fieldParentRound_preserves (d : Doc) (removed : List Nat) (id : Nat)
    (h : id ∈ removed) : id ∈ fieldParentRound d removed := by
  exact List.mem_append_left _ h

/-- For an initially retained field, a single round removes it exactly when
it has children and all of those children were already removed. -/
theorem field_parent_round_iff_all_kids_removed (d : Doc) (removed : List Nat)
    (id : Nat) (hnew : id ∉ removed) :
    id ∈ fieldParentRound d removed ↔
      (id, .field) ∈ d.nodes ∧
        (let kids := d.edges.filterMap fun (u, l, v) =>
          if u == id && l == .kids then some v else none
         kids.isEmpty = false ∧ kids.all removed.contains = true) := by
  constructor
  · intro h
    simp only [fieldParentRound, List.mem_append, List.mem_filterMap] at h
    rcases h with h | ⟨⟨candidate, kind⟩, hnode, hresult⟩
    · exact (hnew h).elim
    · split at hresult
      next condition =>
        simp only [Option.some.injEq] at hresult
        subst candidate
        simp only [Bool.and_eq_true, Bool.not_eq_true', beq_iff_eq] at condition
        rcases condition with ⟨⟨⟨hk, hn⟩, ha⟩, _⟩
        subst kind
        refine ⟨hnode, ?_, ?_⟩
        · simpa only [beq_iff_eq, Bool.and_eq_true] using hn
        · simpa only [beq_iff_eq, Bool.and_eq_true] using ha
      next => simp at hresult
  · rintro ⟨hfield, hkids⟩
    exact field_parent_round_removes d removed id hfield hkids hnew

/-- Every newly removed identifier in a round belongs to a field node. -/
theorem field_parent_round_new_is_field (d : Doc) (removed : List Nat) (id : Nat)
    (hnew : id ∉ removed) (hround : id ∈ fieldParentRound d removed) :
    (id, .field) ∈ d.nodes :=
  ((field_parent_round_iff_all_kids_removed d removed id hnew).mp hround).1

/-- A productive round adds a previously retained field identifier. -/
theorem field_parent_round_progress (d : Doc) (removed : List Nat)
    (h : fieldParentRound d removed ≠ removed) :
    ∃ id, id ∈ fieldParentRound d removed ∧ id ∉ removed ∧
      (id, .field) ∈ d.nodes := by
  let added := d.nodes.filterMap (fun (id, kind) =>
    let kids := d.edges.filterMap fun (u, l, v) =>
      if u == id && l == .kids then some v else none
    if kind == .field && !kids.isEmpty && kids.all removed.contains && !removed.contains id
    then some id else none)
  have heq : fieldParentRound d removed = removed ++ added := rfl
  cases ha : added with
  | nil => simp [heq, ha] at h
  | cons id rest =>
    have hid : id ∈ added := by simp [ha]
    have hround : id ∈ fieldParentRound d removed := by simp [heq, hid]
    have hnew : id ∉ removed := by
      simp only [added, List.mem_filterMap] at hid
      obtain ⟨⟨candidate, kind⟩, _, hresult⟩ := hid
      split at hresult
      next condition =>
        simp only [Option.some.injEq] at hresult
        subst candidate
        simp only [Bool.and_eq_true, Bool.not_eq_true'] at condition
        simpa using condition.2
      next => simp at hresult
    exact ⟨id, hround, hnew, field_parent_round_new_is_field d removed id hnew hround⟩

/-- Every fuel-bounded run preserves its initial removed set. -/
theorem pruneFieldParents_preserves (d : Doc) (fuel : Nat) (removed : List Nat)
    (id : Nat) (h : id ∈ removed) : id ∈ pruneFieldParents d fuel removed := by
  induction fuel generalizing removed with
  | zero => exact h
  | succ fuel ih =>
    exact ih (fieldParentRound d removed) (fieldParentRound_preserves d removed id h)

/-- At an actual fixed point, every field with nonempty, entirely removed kids
is removed. This does not assert that a given fuel bound has reached a fixed
point, nor that initially removed fields satisfy the converse. -/
theorem field_parent_fixed_point_closed (d : Doc) (removed : List Nat) (id : Nat)
    (hfixed : fieldParentRound d removed = removed)
    (hfield : (id, .field) ∈ d.nodes)
    (hkids : let kids := d.edges.filterMap fun (u, l, v) =>
      if u == id && l == .kids then some v else none
      kids.isEmpty = false ∧ kids.all removed.contains = true) : id ∈ removed := by
  by_cases h : id ∈ removed
  · exact h
  · have hround := field_parent_round_removes d removed id hfield hkids h
    simpa [hfixed] using hround

/-- The fallback considers structure descendants and ParentTree entries. -/
def structForbidden (d : Doc) (structureRoot : Nat) : List Nat :=
  let structureGraph := { d with edges := d.edges.filter (fun (_, label, _) => label == .k) }
  let elements := reachable structureGraph structureRoot
  let parentTrees := d.edges.filterMap (fun (u, label, v) =>
    if (u == structureRoot || elements.contains u) && label == .parentTree then some v else none)
  -- Number-tree Kids and generic entry edges represent indirect arrays and
  -- their values. Traverse them rather than retaining only the tree node.
  let numberGraph := { d with edges := d.edges.filter (fun (_, label, _) =>
    label == .kids || label == .other) }
  elements ++ parentTrees.flatMap (reachable numberGraph)

example : 4 ∈ structForbidden
    ⟨[(1, .structRoot), (2, .numberNode), (3, .numberNode), (4, .structElem)],
      [(1, .parentTree, 2), (2, .kids, 3), (3, .other, 4)], 1⟩ 1 := by
  decide

def removeReferences (d : Doc) (forbidden : List Nat) : Doc :=
  { d with edges := d.edges.filter (fun (_, _, v) => !forbidden.contains v) }

theorem no_edge_into_forbidden (d : Doc) (forbidden : List Nat) (u v : Nat) (l : Label)
    (h : (u, l, v) ∈ (removeReferences d forbidden).edges) : v ∉ forbidden := by
  simp [removeReferences] at h
  exact h.2

/-- Fallback reference removal also clears aliases to elements discovered only
through the ParentTree, provided they are included in the forbidden set. -/
theorem struct_fallback_clears_parenttree_alias (d : Doc) (structureRoot id source : Nat)
    (hforbidden : id ∈ structForbidden d structureRoot) :
    (source, .se, id) ∉ (removeReferences d (structForbidden d structureRoot)).edges := by
  intro hedge
  exact (no_edge_into_forbidden d (structForbidden d structureRoot) source id .se hedge) hforbidden

def gc (d : Doc) : Doc := subgraph d (reachable d d.root)

/-- Garbage collection only removes nodes.  Consequently any node-level
privacy invariant established by a pruning pass survives collection.  This
lemma does not assume that the pruning pass has established that invariant. -/
theorem gc_preserves_node_invariant (d : Doc) (P : Nat → Prop)
    (h : ∀ id kind, (id, kind) ∈ d.nodes → P id)
    (id : Nat) (kind : NodeKind) (member : (id, kind) ∈ (gc d).nodes) : P id := by
  apply h id kind
  simp [gc, subgraph] at member
  exact member.1

/-- A pruning pass that establishes avoiding reachability for every retained
node preserves that property after garbage collection. -/
theorem gc_preserves_avoiding_invariant (original pruned : Doc) (removed : List Nat)
    (h : ∀ id kind, (id, kind) ∈ pruned.nodes →
      id ∈ reachAvoiding original original.root removed)
    (id : Nat) (kind : NodeKind) (member : (id, kind) ∈ (gc pruned).nodes) :
    id ∈ reachAvoiding original original.root removed := by
  exact gc_preserves_node_invariant pruned
    (fun id => id ∈ reachAvoiding original original.root removed) h id kind member

/-- Garbage collection after restricting a document to objects reachable without
visiting removed nodes cannot retain an object outside that original set. -/
theorem gc_avoiding_subgraph_privacy (d : Doc) (removed : List Nat) (id : Nat)
    (kind : NodeKind)
    (h : (id, kind) ∈ (gc (subgraph d (reachAvoiding d d.root removed))).nodes) :
    id ∈ reachAvoiding d d.root removed := by
  simp [gc, subgraph] at h
  exact h.2.2

/-- Restricting to the avoiding graph and collecting garbage cannot retain a
removed object.  This is a property of the restriction, not yet a proof about
the PDF pruning pipeline. -/
theorem gc_avoiding_subgraph_excludes_removed (d : Doc) (removed : List Nat)
    (id : Nat) (kind : NodeKind)
    (h : (id, kind) ∈ (gc (subgraph d (reachAvoiding d d.root removed))).nodes) :
    id ∉ removed := by
  exact reachAvoiding_avoids d d.root removed id
    (gc_avoiding_subgraph_privacy d removed id kind h)

/-- Every edge in the collected avoiding subgraph has a destination outside
the removed set, including edges whose labels represent aliases. -/
theorem gc_avoiding_subgraph_no_edge_into_removed (d : Doc) (removed : List Nat)
    (u v : Nat) (label : Label)
    (h : (u, label, v) ∈ (gc (subgraph d (reachAvoiding d d.root removed))).edges) :
    v ∉ removed := by
  have hv : v ∈ reachAvoiding d d.root removed := by
    simp [gc, subgraph] at h
    exact h.2.2.2
  exact reachAvoiding_avoids d d.root removed v hv

/-- Map old one-based indices to their new one-based positions. -/
def pageMap (kept : List Nat) : List (Nat × Nat) :=
  kept.zipIdx.map fun (old, index) => (old, index + 1)

theorem pageMap_length (kept : List Nat) : (pageMap kept).length = kept.length := by
  simp [pageMap]
theorem pageMap_get (kept : List Nat) (i : Nat) (h : i < kept.length) :
    (pageMap kept)[i]'(by simpa [pageMap] using h) = (kept[i], i + 1) := by
  simp [pageMap, List.getElem_zipIdx]
theorem pageMap_mem_iff (kept : List Nat) (old new : Nat) :
    (old, new) ∈ pageMap kept ↔ ∃ i, ∃ h : i < kept.length, kept[i] = old ∧ i + 1 = new := by
  rw [List.mem_iff_getElem]
  constructor
  · rintro ⟨i, hi, he⟩
    have hk : i < kept.length := by simpa [pageMap] using hi
    refine ⟨i, hk, ?_⟩
    have := pageMap_get kept i hk
    rw [this] at he
    exact Prod.mk.inj he
  · rintro ⟨i, hi, ho, hn⟩
    refine ⟨i, by simpa [pageMap] using hi, ?_⟩
    rw [pageMap_get kept i hi, ho, hn]
theorem pageMap_new_range (kept : List Nat) (old new : Nat)
    (h : (old, new) ∈ pageMap kept) : 1 ≤ new ∧ new ≤ kept.length := by
  obtain ⟨i, hi, _, hn⟩ := (pageMap_mem_iff kept old new).mp h
  omega

theorem pageMap_new_unique (kept : List Nat) (old old' new : Nat)
    (h : (old, new) ∈ pageMap kept) (h' : (old', new) ∈ pageMap kept) : old = old' := by
  obtain ⟨i, hi, ho, hn⟩ := (pageMap_mem_iff kept old new).mp h
  obtain ⟨j, hj, ho', hn'⟩ := (pageMap_mem_iff kept old' new).mp h'
  have : i = j := by omega
  subst j
  exact ho.symm.trans ho'

theorem pageMap_covers_new_range (kept : List Nat) (new : Nat)
    (hlo : 1 ≤ new) (hhi : new ≤ kept.length) :
    ∃ old, (old, new) ∈ pageMap kept := by
  have hi : new - 1 < kept.length := by omega
  refine ⟨kept[new - 1], (pageMap_mem_iff kept _ _).mpr ?_⟩
  exact ⟨new - 1, hi, rfl, by omega⟩

/-- Every one-based output position identifies exactly one source page,
including when the input list contains duplicate page identifiers. -/
theorem pageMap_unique_source (kept : List Nat) (new : Nat)
    (hlo : 1 ≤ new) (hhi : new ≤ kept.length) :
    ∃ old, (old, new) ∈ pageMap kept ∧
      ∀ old', (old', new) ∈ pageMap kept → old' = old := by
  obtain ⟨old, h⟩ := pageMap_covers_new_range kept new hlo hhi
  exact ⟨old, h, fun old' h' => pageMap_new_unique kept old' old new h' h⟩

/-- For a duplicate-free selection the mapping is bijective onto the new
one-based range.  If the selection is increasing, it also preserves order;
an arbitrary permutation need not preserve order. -/
theorem pageMap_strict_mono_bijective (kept : List Nat) (hnodup : kept.Nodup) :
    (∀ old new new', (old, new) ∈ pageMap kept → (old, new') ∈ pageMap kept →
      new = new') ∧
    (∀ new, 1 ≤ new → new ≤ kept.length → ∃ old, (old, new) ∈ pageMap kept) ∧
    (kept.Pairwise (· < ·) → ∀ old old' new new',
      (old, new) ∈ pageMap kept → (old', new') ∈ pageMap kept →
      old < old' → new < new') := by
  refine ⟨?_, ?_, ?_⟩
  · intro old new new' h h'
    obtain ⟨i, hi, ho, hn⟩ := (pageMap_mem_iff kept old new).mp h
    obtain ⟨j, hj, ho', hn'⟩ := (pageMap_mem_iff kept old new').mp h'
    have hij : i = j := hnodup.getElem_inj.mp (ho.trans ho'.symm)
    omega
  · exact pageMap_covers_new_range kept
  · intro hsorted old old' new new' h h' hlt
    obtain ⟨i, hi, ho, hn⟩ := (pageMap_mem_iff kept old new).mp h
    obtain ⟨j, hj, ho', hn'⟩ := (pageMap_mem_iff kept old' new').mp h'
    have hij : i < j := by
      by_cases hij : i < j
      · exact hij
      · have hnlt := hij
        have hji : j ≤ i := by omega
        rcases Nat.eq_or_lt_of_le hji with heq | hlt'
        · subst j; omega
        · have := (List.pairwise_iff_getElem.mp hsorted) j i hj hi hlt'
          omega
    omega

/-- Follow a structure element's page association or its parent chain. -/
-- oracle-recursion: fuel; graph node count; effectivePage_zero
def effectivePageSteps (d : Doc) : Nat → Nat → Option Nat
  | 0, _ => none
  | fuel + 1, id =>
    match d.edges.findSome? (fun (u, label, v) =>
      if u == id && label == .pg then some v else none) with
    | some page => some page
    | none =>
      match d.edges.findSome? (fun (u, label, v) =>
        if u == id && label == .parent then some v else none) with
      | some parent => effectivePageSteps d fuel parent
      | none => none

def effectivePage (d : Doc) (id : Nat) : Option Nat :=
  Oracle.Fuel.clamp (effectivePageSteps d) (fun _ => d.nodes.length) d.nodes.length id

theorem effectivePage_zero (d : Doc) (id : Nat) : effectivePageSteps d 0 id = none := rfl

/-- Select explicitly page-associated structure elements; unknown pages need separate validation. -/
def retainedStructElements (d : Doc) (removed : List Nat) : List Nat :=
  d.nodes.filterMap fun (id, kind) =>
    if kind == .structElem && (effectivePage d id).any (fun page => !removed.contains page)
    then some id else none

theorem retainedStructElements_page_kept (d : Doc) (removed : List Nat) (id page : Nat)
    (h : id ∈ retainedStructElements d removed) (hp : effectivePage d id = some page) :
    page ∉ removed := by
  simp only [retainedStructElements, List.mem_filterMap] at h
  obtain ⟨⟨node, kind⟩, _, h⟩ := h
  simp only at h
  split at h
  next condition =>
    simp only [Option.some.injEq] at h
    subst node
    simp [hp] at condition
    exact condition.2
  next => contradiction

/-- An indexed structure tree takes the conservative fallback path.  On the
precise path, remove references to elements whose inherited page was removed;
elements with no page association are preserved. -/
def pruneStruct (d : Doc) (removed : List Nat) : Option Doc :=
  if d.edges.any (fun (_, label, _) => label == .idTree || label == .refIndex || label == .malformedK) then none
  else
    let forbidden := d.nodes.filterMap fun (id, kind) =>
      if kind == .structElem && (effectivePage d id).any removed.contains then some id else none
    some (removeReferences d forbidden)

/-- Apply the whole-tree fallback to every structure root. -/
def dropStructTrees (d : Doc) : Doc :=
  let forbidden := d.nodes.flatMap fun (id, kind) =>
    if kind == .structRoot then structForbidden d id else []
  removeReferences d forbidden

theorem struct_fallback_drops_parenttree_only_elements (d : Doc) (root id source : Nat)
    (hr : (root, .structRoot) ∈ d.nodes) (hf : id ∈ structForbidden d root) :
    (source, .se, id) ∉ (dropStructTrees d).edges := by
  intro he
  have hm : id ∈ d.nodes.flatMap (fun (id, kind) =>
      if kind == .structRoot then structForbidden d id else []) := by
    simp only [List.mem_flatMap]
    exact ⟨(root, .structRoot), hr, by simpa using hf⟩
  exact (no_edge_into_forbidden d _ source id .se he) hm

/-- Select the precise structure pass or the conservative whole-tree fallback.
The Boolean records whether the fallback was selected so callers can emit a warning. -/
def applyStructPruning (d : Doc) (removed : List Nat) : Doc × Bool :=
  match pruneStruct d removed with
  | some result => (result, false)
  | none => (dropStructTrees d, true)

/-- When the structure pass fails, the selected fallback clears aliases to
elements found through the ParentTree as well as through structure children. -/
theorem applyStructPruning_fallback_clears_alias (d : Doc) (removed : List Nat)
    (root id source : Nat) (hfail : pruneStruct d removed = none)
    (hr : (root, .structRoot) ∈ d.nodes) (hf : id ∈ structForbidden d root) :
    (source, .se, id) ∉ (applyStructPruning d removed).1.edges := by
  simpa [applyStructPruning, hfail] using
    struct_fallback_drops_parenttree_only_elements d root id source hr hf

/-- Action dictionaries are distinguished by node kind. Only GoTo actions have
their action edge removed; URI and other actions are preserved. A GoTo action's
destination is represented by its outgoing destination edge. -/
def pruneLinks (d : Doc) (env : DestinationEnv) (removed : List Nat) : Doc :=
  { d with edges := d.edges.filter fun (_, label, target) =>
    !((label == .dest || label == .openAction) &&
      targetRemoved env removed 129 (.reference target)) &&
    !(label == .a && d.nodes.contains (target, .gotoAction) &&
      d.edges.any (fun (source, kind, dest) => source == target && kind == .dest &&
        targetRemoved env removed 129 (.reference dest))) }

theorem pruneLinks_preserves_non_goto_action (d : Doc) (env : DestinationEnv)
    (removed : List Nat) (source target : Nat)
    (he : (source, .a, target) ∈ d.edges)
    (hn : (target, .gotoAction) ∉ d.nodes) :
    (source, .a, target) ∈ (pruneLinks d env removed).edges := by
  simp [pruneLinks, he, hn]

/-- A named destination resolving to a removed page is rejected. -/
theorem named_destination_removed (env : DestinationEnv) (removed : List Nat)
    (key : String) (page : Nat) (lookup : env.names.lookup key = some (.page page))
    (hpage : page ∈ removed) :
    targetRemoved env removed 129 (.name key) = true := by
  simp [targetRemoved, Oracle.Fuel.clamp, targetRemovedSteps, lookup, hpage]

/-- Resolve the reference representation used by catalog destination bindings. -/
theorem named_reference_destination_removed (env : DestinationEnv) (removed : List Nat)
    (key : String) (nameNode page : Nat)
    (hname : env.objects.lookup nameNode = some (.name key))
    (hbinding : env.names.lookup key = some (.reference page))
    (hobject : env.objects.lookup page = some (.page page))
    (hpage : page ∈ removed) :
    targetRemoved env removed 129 (.reference nameNode) = true := by
  simp [targetRemoved, Oracle.Fuel.clamp, targetRemovedSteps, hname, hbinding, hobject, hpage]

/-- Both direct Dest and OpenAction edges are removed when their destination
resolves to a removed page, including through a named destination. -/
theorem pruneLinks_removed_destination (d : Doc) (env : DestinationEnv)
    (removed : List Nat) (source target : Nat) (label : Label)
    (hl : label = .dest ∨ label = .openAction)
    (hd : targetRemoved env removed 129 (.reference target) = true) :
    (source, label, target) ∉ (pruneLinks d env removed).edges := by
  rcases hl with rfl | rfl <;> simp [pruneLinks, hd]

/-- A GoTo action whose /D resolves to a removed destination is unlinked. -/
theorem pruneLinks_removed_goto (d : Doc) (env : DestinationEnv)
    (removed : List Nat) (source action dest : Nat)
    (ha : (action, .gotoAction) ∈ d.nodes)
    (he : (action, .dest, dest) ∈ d.edges)
    (hd : targetRemoved env removed 129 (.reference dest) = true) :
    (source, .a, action) ∉ (pruneLinks d env removed).edges := by
  simp [pruneLinks, ha]
  intro _
  exact ⟨action, .dest, dest, he, rfl, rfl, hd⟩

/-- Link pruning cannot introduce a new graph edge. -/
theorem pruneLinks_edges_subset (d : Doc) (env : DestinationEnv) (removed : List Nat)
    (edge : Nat × Label × Nat) (h : edge ∈ (pruneLinks d env removed).edges) :
    edge ∈ d.edges := by
  exact (List.mem_filter.mp h).1

inductive PdfErr where
  | usage | unsupported
  deriving Repr, DecidableEq, BEq

/-- Direct file values on removed pages cannot safely be pruned. The marker
labels encode direct /AF and annotation /FS values respectively. -/
def directFileOnRemovedPage (d : Doc) (removed : List Nat) : Except PdfErr Unit :=
  if d.edges.any (fun (page, label, _) => removed.contains page && label == .directAf) ||
      d.edges.any (fun (page, label, annot) => removed.contains page && label == .annots &&
        d.nodes.contains (annot, .annotFile) &&
        d.edges.any (fun (u, l, _) => u == annot && l == .directFs)) then
    .error .unsupported
  else .ok ()

theorem direct_file_on_removed_page_fails_closed (d : Doc) (removed : List Nat)
    (page file : Nat) (hp : page ∈ removed) (he : (page, .directAf, file) ∈ d.edges) :
    directFileOnRemovedPage d removed = .error .unsupported := by
  have h : d.edges.any (fun (p, label, _) => removed.contains p && label == .directAf) = true := by
    simp only [List.any_eq_true, Prod.exists]
    exact ⟨page, .directAf, file, he, by simp [hp]⟩
  unfold directFileOnRemovedPage
  rw [h]
  rfl

/-- XFA and NeedsRendering are removed only when a catalog AcroForm exists,
matching the guard in the Rust page-pruning pass. -/
def stripXfa (d : Doc) (removed : List Nat) : Doc :=
  if !removed.isEmpty && d.edges.any (fun (u, l, _) => u == d.root && l == .acroForm) then
    { d with edges := d.edges.filter (fun (u, l, _) =>
      !(l == .xfa && d.edges.any (fun (source, label, form) =>
        source == d.root && label == .acroForm && form == u)) &&
      !(u == d.root && l == .needsRendering)) }
  else d

theorem stripXfa_empty (d : Doc) : stripXfa d [] = d := by
  simp [stripXfa]

/-- If pages were removed and the catalog has an AcroForm, the XFA edge
    from that form is removed. -/
theorem xfa_absent_when_any_removed (d : Doc) (removed : List Nat)
    (form value : Nat) (hne : removed ≠ [])
    (hform : (d.root, .acroForm, form) ∈ d.edges) :
    (form, .xfa, value) ∉ (stripXfa d removed).edges := by
  have ha : d.edges.any (fun (u, l, _) => u == d.root && l == .acroForm) = true := by
    simp only [List.any_eq_true, Prod.exists]
    exact ⟨d.root, .acroForm, form, hform, by simp⟩
  have hf : d.edges.any (fun (u, l, v) => u == d.root && l == .acroForm && v == form) = true := by
    simp only [List.any_eq_true, Prod.exists]
    exact ⟨d.root, .acroForm, form, hform, by simp⟩
  simp [stripXfa, hne, ha, hf]

/-- Direct attachment values on file annotations of a removed page fail closed. -/
theorem direct_annotation_file_fails_closed (d : Doc) (removed : List Nat)
    (page annot file : Nat) (hp : page ∈ removed)
    (ha : (page, .annots, annot) ∈ d.edges)
    (hk : (annot, .annotFile) ∈ d.nodes)
    (hf : (annot, .directFs, file) ∈ d.edges) :
    directFileOnRemovedPage d removed = .error .unsupported := by
  have hfs : d.edges.any (fun (u, l, _) => u == annot && l == .directFs) = true := by
    simp only [List.any_eq_true, Prod.exists]
    exact ⟨annot, .directFs, file, hf, by simp⟩
  have hann : d.edges.any (fun (p, l, a) => removed.contains p && l == .annots &&
      d.nodes.contains (a, .annotFile) &&
      d.edges.any (fun (u, label, _) => u == a && label == .directFs)) = true := by
    simp only [List.any_eq_true, Prod.exists]
    exact ⟨page, .annots, annot, ha, by simp [hp, hk, hfs]⟩
  unfold directFileOnRemovedPage
  rw [hann]
  simp

/-- Validate the page numbers before looking up one-based indices. -/
def validPageSelection (count : Nat) (indices : List Nat) : Bool :=
  !indices.isEmpty && indices.Nodup && indices.all (fun i => 0 < i && i ≤ count)

/-- Accepted page-number selections cannot contain duplicates. -/
theorem validPageSelection_nodup (count : Nat) (indices : List Nat)
    (h : validPageSelection count indices = true) : indices.Nodup := by
  simp [validPageSelection] at h
  exact h.1.2

/-- Accepted selections have a bijective old-index to output-position map. -/
theorem validPageSelection_pageMap_bijective (count : Nat) (indices : List Nat)
    (h : validPageSelection count indices = true) :
    (∀ old new new', (old, new) ∈ pageMap indices →
      (old, new') ∈ pageMap indices → new = new') ∧
    (∀ new, 1 ≤ new → new ≤ indices.length →
      ∃ old, (old, new) ∈ pageMap indices) := by
  have hm := pageMap_strict_mono_bijective indices (validPageSelection_nodup count indices h)
  exact ⟨hm.1, hm.2.1⟩

/-- Reordering a duplicate-free list preserves the one-to-one page map. -/
theorem pageMap_bijective_of_perm (pages reordered : List Nat)
    (hpages : pages.Nodup) (hperm : reordered.Perm pages) :
    (∀ old new new', (old, new) ∈ pageMap reordered →
      (old, new') ∈ pageMap reordered → new = new') ∧
    (∀ new, 1 ≤ new → new ≤ reordered.length →
      ∃ old, (old, new) ∈ pageMap reordered) := by
  have hnodup : reordered.Nodup := hperm.nodup_iff.mpr hpages
  exact ⟨(pageMap_strict_mono_bijective reordered hnodup).1,
    (pageMap_strict_mono_bijective reordered hnodup).2.1⟩

/-- Extraction preserves the input order, as does Rust's selected helper. -/
def extractPageSelection (pages indices : List Nat) : Except PdfErr (List Nat) :=
  if validPageSelection pages.length indices then
    .ok (indices.filterMap fun index => pages[index - 1]?)
  else .error .usage

/-- Every valid extraction index resolves to a page, so extraction preserves
the number and caller-specified order of the selected positions. -/
theorem extractPageSelection_length (pages indices kept : List Nat)
    (h : extractPageSelection pages indices = .ok kept) : kept.length = indices.length := by
  unfold extractPageSelection at h
  split at h
  next valid =>
    simp only [Except.ok.injEq] at h
    subst kept
    have bounds : ∀ i ∈ indices, 0 < i ∧ i ≤ pages.length := by
      simp [validPageSelection, List.all_eq_true] at valid
      exact valid.2
    clear valid
    induction indices with
    | nil => simp
    | cons i rest ih =>
      have hi := bounds i (by simp)
      have hrest : ∀ j ∈ rest, 0 < j ∧ j ≤ pages.length := by
        intro j hj
        exact bounds j (by simp [hj])
      have hindex : i - 1 < pages.length := by omega
      simp only [List.filterMap_cons, List.getElem?_eq_getElem hindex,
        List.length_cons, ih hrest]
  next => contradiction

/-- Every page returned by extraction belongs to the input page list. -/
theorem extractPageSelection_subset (pages indices kept : List Nat)
    (h : extractPageSelection pages indices = .ok kept) :
    ∀ page ∈ kept, page ∈ pages := by
  unfold extractPageSelection at h
  split at h
  next valid =>
    simp only [Except.ok.injEq] at h
    subst kept
    intro page hp
    obtain ⟨index, _, heq⟩ := List.mem_filterMap.mp hp
    exact List.mem_of_getElem? heq
  next => contradiction

/-- Successful extraction follows the caller's order exactly. -/
theorem extractPageSelection_order (pages indices kept : List Nat)
    (h : extractPageSelection pages indices = .ok kept) :
    kept = indices.map (fun i => pages[i - 1]!) := by
  unfold extractPageSelection at h
  split at h
  next valid =>
    simp only [Except.ok.injEq] at h
    subst kept
    have bounds : ∀ i ∈ indices, 0 < i ∧ i ≤ pages.length := by
      simp [validPageSelection, List.all_eq_true] at valid
      exact valid.2
    clear valid
    induction indices with
    | nil => simp
    | cons i rest ih =>
      have hi := bounds i (by simp)
      have hrest : ∀ j ∈ rest, 0 < j ∧ j ≤ pages.length := by
        intro j hj
        exact bounds j (by simp [hj])
      have hindex : i - 1 < pages.length := by omega
      simp [hindex, ih hrest]
  next => contradiction

/-- Successful extraction induces a bijection from selected page numbers to
their output positions, in the caller's selection order. -/
theorem extractPageSelection_index_map (pages indices kept : List Nat)
    (h : extractPageSelection pages indices = .ok kept) :
    kept = indices.map (fun i => pages[i - 1]!) ∧
    (∀ old new new', (old, new) ∈ pageMap indices →
      (old, new') ∈ pageMap indices → new = new') ∧
    (∀ new, 1 ≤ new → new ≤ kept.length →
      ∃ old, (old, new) ∈ pageMap indices) := by
  have valid : validPageSelection pages.length indices = true := by
    unfold extractPageSelection at h
    split at h
    · assumption
    · contradiction
  have bij := validPageSelection_pageMap_bijective pages.length indices valid
  refine ⟨extractPageSelection_order pages indices kept h, bij.1, ?_⟩
  simpa [extractPageSelection_length pages indices kept h] using bij.2

/-- The selected indices map bijectively onto the complete output range. -/
theorem extractPageSelection_index_map_complete (pages indices kept : List Nat)
    (h : extractPageSelection pages indices = .ok kept) :
    (∀ old new, (old, new) ∈ pageMap indices → 1 ≤ new ∧ new ≤ kept.length) ∧
    (∀ old old' new, (old, new) ∈ pageMap indices →
      (old', new) ∈ pageMap indices → old = old') ∧
    (∀ new, 1 ≤ new → new ≤ kept.length →
      ∃ old, (old, new) ∈ pageMap indices) := by
  refine ⟨?_, pageMap_new_unique indices, ?_⟩
  · intro old new hm
    simpa [extractPageSelection_length pages indices kept h] using
      pageMap_new_range indices old new hm
  · exact (extractPageSelection_index_map pages indices kept h).2.2

/-- Deletion preserves the original page order and rejects an empty keep set. -/
def deletePageSelection (pages indices : List Nat) : Except PdfErr (List Nat) :=
  if validPageSelection pages.length indices then
    let kept := pages.zipIdx.filterMap fun (page, index) =>
      if indices.contains (index + 1) then none else some page
    if kept.isEmpty then .error .usage else .ok kept
  else .error .usage

/-- Deletion preserves the relative order of the original page list. -/
theorem deletePageSelection_sublist (pages indices kept : List Nat)
    (h : deletePageSelection pages indices = .ok kept) : List.Sublist kept pages := by
  unfold deletePageSelection at h
  split at h <;> simp_all only [reduceCtorEq]
  split at h <;> simp_all only [reduceCtorEq, Except.ok.injEq]
  subst kept
  have aux : ∀ xs : List (Nat × Nat),
      List.Sublist (xs.filterMap fun (page, index) =>
        if indices.contains (index + 1) then none else some page) (xs.map Prod.fst) := by
    intro xs
    induction xs with
    | nil => simp
    | cons x xs ih =>
      rcases x with ⟨page, index⟩
      by_cases hc : index + 1 ∈ indices
      · simpa [List.filterMap_cons, hc] using List.Sublist.cons page ih
      · simpa [List.filterMap_cons, hc] using List.Sublist.cons_cons page ih
  simpa using aux pages.zipIdx

/-- Successful deletion cannot introduce a page absent from the input. -/
theorem deletePageSelection_subset (pages indices kept : List Nat)
    (h : deletePageSelection pages indices = .ok kept) :
    ∀ page ∈ kept, page ∈ pages := by
  intro page hp
  exact (deletePageSelection_sublist pages indices kept h).subset hp

/-- Deletion partitions indexed input pages into retained and selected entries. -/
theorem deletePageSelection_partition_length (pages indices kept : List Nat)
    (h : deletePageSelection pages indices = .ok kept) :
    kept.length + (pages.zipIdx.filter (fun entry => indices.contains (entry.2 + 1))).length =
      pages.length := by
  unfold deletePageSelection at h
  split at h <;> simp_all only [reduceCtorEq]
  split at h <;> simp_all only [reduceCtorEq, Except.ok.injEq]
  subst kept
  have aux : ∀ xs : List (Nat × Nat),
      (xs.filterMap fun (page, index) =>
        if indices.contains (index + 1) then none else some page).length +
      (xs.filter fun entry => indices.contains (entry.2 + 1)).length = xs.length := by
    intro xs
    induction xs with
    | nil => simp
    | cons x xs ih =>
      rcases x with ⟨page, index⟩
      simp only [List.contains_eq_mem, decide_eq_true_eq] at ih ⊢
      by_cases hc : index + 1 ∈ indices <;> simp [hc] <;> omega
  simpa using aux pages.zipIdx

/-- Successful deletion subtracts the number of selected indexed entries. -/
theorem deletePageSelection_indexed_length (pages indices kept : List Nat)
    (h : deletePageSelection pages indices = .ok kept) :
    kept.length = pages.length -
      (pages.zipIdx.filter (fun entry => indices.contains (entry.2 + 1))).length := by
  have partition := deletePageSelection_partition_length pages indices kept h
  omega

/-- A successful deletion of unique, ordered pages has a bijective page map
that preserves their original order. -/
theorem deletePageSelection_pageMap (pages indices kept : List Nat)
    (h : deletePageSelection pages indices = .ok kept)
    (hnodup : pages.Nodup) (hordered : pages.Pairwise (· < ·)) :
    (∀ old new new', (old, new) ∈ pageMap kept → (old, new') ∈ pageMap kept →
      new = new') ∧
    (∀ new, 1 ≤ new → new ≤ kept.length → ∃ old, (old, new) ∈ pageMap kept) ∧
    (∀ old old' new new', (old, new) ∈ pageMap kept → (old', new') ∈ pageMap kept →
      old < old' → new < new') := by
  have hs := deletePageSelection_sublist pages indices kept h
  have hm := pageMap_strict_mono_bijective kept (hnodup.sublist hs)
  exact ⟨hm.1, hm.2.1, hm.2.2 (hordered.sublist hs)⟩

/-- A valid deletion that selects every page is rejected when no pages remain. -/
theorem delete_all_pages_rejected (pages indices : List Nat)
    (hvalid : validPageSelection pages.length indices = true)
    (hcover : ∀ page index, (page, index) ∈ pages.zipIdx → index + 1 ∈ indices) :
    deletePageSelection pages indices = .error .usage := by
  simpa [deletePageSelection, hvalid] using hcover

theorem empty_extract_rejected (pages : List Nat) :
    extractPageSelection pages [] = .error .usage := by
  simp [extractPageSelection, validPageSelection]

theorem empty_delete_rejected (pages : List Nat) :
    deletePageSelection pages [] = .error .usage := by
  simp [deletePageSelection, validPageSelection]

/-- Warnings record conservative structure-tree fallback. -/
inductive Warning where
  | structureFallback
  deriving Repr, DecidableEq, BEq

/-- Remove references to unused files and widgets on removed pages. -/
def pruneFilesAndWidgets (d : Doc) (removed : List Nat) : Doc :=
  let widgets := d.nodes.filterMap fun (id, kind) =>
    if kind == .annotWidget && widgetRemoved d removed id then some id else none
  let fields := pruneFieldParents d d.nodes.length widgets
  let edges := d.edges.filter fun (_, label, target) =>
    !((label == .af || label == .fs) && !fileKept d removed target)
  removeReferences { d with edges := edges } fields

/-- Entries in a destination tree carry their name in the node kind and point
to their destination through a `dest` edge. Only catalog Names/Dests and the
legacy catalog Dests are searched; unrelated name trees are excluded. -/
def destinationBindings (d : Doc) (roots : List Nat) : List (String × Destination) :=
  let tree := { d with edges := d.edges.filter fun (_, label, _) =>
    label == .kids || label == .names || label == .dests }
  let members := roots.flatMap (reachable tree)
  d.nodes.filterMap fun (id, kind) =>
    match kind with
    | .destinationName key =>
      if members.contains id then
        (d.edges.find? (fun (u, label, _) => u == id && label == .dest)).map
          fun (_, _, target) => (key, .reference target)
      else none
    | _ => none

/-- Construct the destination lookup from the original catalog. Legacy Dests
bindings take precedence over name-tree bindings, matching insertion order in
the Rust map. A named reference is represented by a destinationName node. -/
def destinationEnv (d : Doc) : DestinationEnv :=
  let legacy := d.edges.filterMap fun (u, label, target) =>
    if u == d.root && label == .dests then some target else none
  let namesDictionaries := d.edges.filterMap fun (u, label, target) =>
    if u == d.root && label == .names then some target else none
  let trees := d.edges.filterMap fun (u, label, target) =>
    if namesDictionaries.contains u && label == .dests then some target else none
  let objects := d.nodes.filterMap fun (id, kind) =>
    match kind with
    | .page => some (id, Destination.page id)
    | .destinationName key => some (id, Destination.name key)
    | .other => (d.edges.find? (fun (u, label, _) => u == id && label == .dest)).map
        fun (_, _, target) => (id, Destination.reference target)
    | _ => none
  ⟨destinationBindings d legacy ++ destinationBindings d trees, objects⟩

/-- Collect names using the effective catalog binding, including legacy
overrides, rather than testing shadowed entries independently. -/
def removedDestinationNames (env : DestinationEnv) (removed : List Nat) : List String :=
  (env.names.map Prod.fst).filter fun key => targetRemoved env removed 129 (.name key)

theorem removedDestinationNames_resolve_removed (env : DestinationEnv) (removed : List Nat)
    (key : String) (h : key ∈ removedDestinationNames env removed) :
    targetRemoved env removed 129 (.name key) = true := by
  exact (List.mem_filter.mp h).2

/-- P9-DIV-PDF-STRUCT-FALLBACK: model fixture for a ParentTree-only
structure element referenced by an outline /SE alias. -/
private def parentTreeAliasFixture : Doc :=
  ⟨[(1, .catalog), (2, .structRoot), (3, .numberNode), (4, .structElem),
    (5, .outlineItem), (6, .page)],
   [(1, .k, 2), (2, .parentTree, 3), (3, .other, 4), (4, .pg, 6),
    (1, .first, 5), (5, .se, 4)], 1⟩

example : (2, .k, 4) ∉ parentTreeAliasFixture.edges ∧
    (3, .other, 4) ∈ parentTreeAliasFixture.edges ∧
    (5, .se, 4) ∈ parentTreeAliasFixture.edges := by
  decide

example : (5, .se, 4) ∉ (dropStructTrees parentTreeAliasFixture).edges := by
  decide

/-- P9-DIV-PDF-STRUCT-INDIRECT: indexed structures take the model's
conservative path. This fixture does not model an indirect array itself. -/
example : pruneStruct
    ⟨[(1, .structRoot), (2, .other)], [(1, .idTree, 2)], 1⟩ [] = none := by
  decide

example : pruneStruct
    ⟨[(1, .structRoot), (2, .other)], [(1, .refIndex, 2)], 1⟩ [] = none := by
  decide

end NokoSpec.Plugins.Pdf
