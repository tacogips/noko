import NokoSpec.Plugins.Pdf.WritePrunePipeline
import NokoSpec.Plugins.Pdf.WriteTrees

/-! Bridge between the PDF object graph (`Doc`) and the outline tree model
(`OutlineTree`), and the page-pruning pipeline composed in the order of
`crates/plugins/pdf/write/src/page_prune.rs` (D-P9-PDFW-BRIDGE). -/
namespace NokoSpec.Plugins.Pdf

/-! ## Inductive reachability avoiding a forbidden set -/

/-- `ReachAvoid d forbidden x y`: `y` is reachable from `x` in `d` along edges
without visiting a forbidden node (the start included). -/
inductive ReachAvoid (d : Doc) (forbidden : List Nat) : Nat → Nat → Prop where
  | refl (x : Nat) : x ∉ forbidden → ReachAvoid d forbidden x x
  | step {x y z : Nat} (l : Label) : ReachAvoid d forbidden x y → (y, l, z) ∈ d.edges →
      z ∉ forbidden → ReachAvoid d forbidden x z

theorem ReachAvoid.target_not_forbidden {d : Doc} {forbidden : List Nat} {x y : Nat}
    (h : ReachAvoid d forbidden x y) : y ∉ forbidden := by
  cases h with
  | refl hx => exact hx
  | step _ _ _ hz => exact hz

theorem ReachAvoid.mono_edges {d d' : Doc} {forbidden : List Nat} {x y : Nat}
    (sub : ∀ e, e ∈ d.edges → e ∈ d'.edges) (h : ReachAvoid d forbidden x y) :
    ReachAvoid d' forbidden x y := by
  induction h with
  | refl hx => exact .refl _ hx
  | step l _ he hz ih => exact .step l ih (sub _ he) hz

/-! ## Well-formedness -/

/-- Premise for the composed privacy theorem. lopdf object ids are unique and
the removed ids are the page objects selected from the page map. -/
structure WellFormed (d : Doc) (removed : List Nat) : Prop where
  ids_unique : (d.nodes.map Prod.fst).Nodup
  removed_pages : ∀ r, r ∈ removed → (r, NodeKind.page) ∈ d.nodes
  root_kept : d.root ∉ removed

theorem kind_unique : ∀ (ns : List (Nat × NodeKind)) (x : Nat) (k₁ k₂ : NodeKind),
    (ns.map Prod.fst).Nodup → (x, k₁) ∈ ns → (x, k₂) ∈ ns → k₁ = k₂
  | [], _, _, _, _, h₁, _ => by simp at h₁
  | (y, k) :: ns, x, k₁, k₂, hnd, h₁, h₂ => by
    simp only [List.map_cons, List.nodup_cons, List.mem_map] at hnd
    simp only [List.mem_cons, Prod.mk.injEq] at h₁ h₂
    rcases h₁ with ⟨rfl, rfl⟩ | h₁ <;> rcases h₂ with ⟨hx, rfl⟩ | h₂
    · rfl
    · exact absurd ⟨(x, k₂), h₂, rfl⟩ hnd.1
    · exact absurd ⟨(x, k₁), h₁, hx⟩ hnd.1
    · exact kind_unique ns x k₁ k₂ hnd.2 h₁ h₂

/-- A node of any non-page kind is not a removed page. -/
theorem not_removed_of_kind (d : Doc) (removed : List Nat) (hwf : WellFormed d removed)
    (x : Nat) (k : NodeKind) (hk : k ≠ .page) (hx : (x, k) ∈ d.nodes) : x ∉ removed := by
  intro hr
  exact hk (kind_unique d.nodes x k .page hwf.ids_unique hx (hwf.removed_pages x hr))

/-! ## The snapshot after the filtering passes -/

/-- The graph Rust clones as `snapshot` (page_prune.rs:182), after XFA, file and
widget, and structure pruning. -/
def prunedSnapshot (d : Doc) (removed : List Nat) : Doc :=
  (applyStructPruning (pruneFilesAndWidgets (stripXfa d removed) removed) removed).1

theorem prunedSnapshot_sub (d : Doc) (removed : List Nat) :
    (∀ e, e ∈ (prunedSnapshot d removed).edges → e ∈ d.edges) ∧
      (prunedSnapshot d removed).nodes = d.nodes ∧ (prunedSnapshot d removed).root = d.root := by
  have hx : (∀ e, e ∈ (stripXfa d removed).edges → e ∈ d.edges) ∧
      (stripXfa d removed).nodes = d.nodes ∧ (stripXfa d removed).root = d.root := by
    unfold stripXfa
    split
    · exact ⟨fun e he => (List.mem_filter.mp he).1, rfl, rfl⟩
    · exact ⟨fun _ he => he, rfl, rfl⟩
  have hf : ∀ c : Doc, (∀ e, e ∈ (pruneFilesAndWidgets c removed).edges → e ∈ c.edges) ∧
      (pruneFilesAndWidgets c removed).nodes = c.nodes ∧
      (pruneFilesAndWidgets c removed).root = c.root := by
    intro c
    refine ⟨fun e he => ?_, rfl, rfl⟩
    simp only [pruneFilesAndWidgets, removeReferences, List.mem_filter] at he
    exact he.1.1
  have hs : ∀ c : Doc, (∀ e, e ∈ (applyStructPruning c removed).1.edges → e ∈ c.edges) ∧
      (applyStructPruning c removed).1.nodes = c.nodes ∧
      (applyStructPruning c removed).1.root = c.root := by
    intro c
    simp only [applyStructPruning]
    split
    next result hr =>
      unfold pruneStruct at hr
      split at hr
      · simp at hr
      · simp only [Option.some.injEq] at hr
        subst result
        exact ⟨fun e he => (List.mem_filter.mp he).1, rfl, rfl⟩
    next =>
      exact ⟨fun e he => (List.mem_filter.mp he).1, rfl, rfl⟩
  obtain ⟨xe, xn, xr⟩ := hx
  obtain ⟨fe, fn, fr⟩ := hf (stripXfa d removed)
  obtain ⟨se, sn, sr⟩ := hs (pruneFilesAndWidgets (stripXfa d removed) removed)
  refine ⟨fun e he => xe e (fe e (se e he)), ?_, ?_⟩
  · simp only [prunedSnapshot]; rw [sn, fn, xn]
  · simp only [prunedSnapshot]; rw [sr, fr, xr]

/-! ## Outline extraction (graph to tree) -/

/-- Target of the first outgoing edge with the given label. -/
def edgeTarget (c : Doc) (u : Nat) (l : Label) : Option Nat :=
  (c.edges.find? fun (s, lab, _) => s == u && lab == l).map (·.2.2)

theorem edgeTarget_mem (c : Doc) (u : Nat) (l : Label) (v : Nat)
    (h : edgeTarget c u l = some v) : (u, l, v) ∈ c.edges := by
  simp only [edgeTarget, Option.map_eq_some_iff] at h
  obtain ⟨⟨s, lab, t⟩, hf, rfl⟩ := h
  have hm := List.mem_of_find?_eq_some hf
  have hp := List.find?_some hf
  simp only [Bool.and_eq_true, beq_iff_eq] at hp
  obtain ⟨rfl, rfl⟩ := hp
  exact hm

/-- An outline item's destination: its /Dest, else the /D of its GoTo action. -/
def outlineDest (c : Doc) (item : Nat) : Option Nat :=
  match edgeTarget c item .dest with
  | some v => some v
  | none => (edgeTarget c item .a).bind fun action => edgeTarget c action .dest

/-- Maximum outline nesting depth, as in page_prune.rs `outline_children`. -/
def outlineMaxDepth : Nat := 128

/-- Walk a sibling chain from `start` like Rust's `outline_children`: one global
visited set threaded through children and then siblings, stop a chain at a
revisited or non-item node, and stop descending at depth 128. Fuel only
guarantees termination; each productive call visits a new item. -/
-- oracle-recursion: fuel; caller-supplied steps; outlineChain_zero
def outlineWalk (c : Doc) : Nat → Nat → Option Nat → List Nat → List OutlineTree × List Nat
  | 0, _, _, vis => ([], vis)
  | _ + 1, _, none, vis => ([], vis)
  | fuel + 1, depth, some x, vis =>
    if outlineMaxDepth ≤ depth || vis.contains x || !c.nodes.contains (x, .outlineItem) then
      ([], vis)
    else
      let kids := outlineWalk c fuel (depth + 1) (edgeTarget c x .first) (x :: vis)
      let rest := outlineWalk c fuel depth (edgeTarget c x .next) kids.2
      (.item x (outlineDest c x) false kids.1 :: rest.1, rest.2)

/-- The outline forest under a chain start, with an empty visited set. -/
def outlineChain (c : Doc) (fuel : Nat) (start : Option Nat) : List OutlineTree :=
  (outlineWalk c fuel 0 start []).1

theorem outlineChain_zero (c : Doc) (start : Option Nat) : outlineChain c 0 start = [] := by
  cases start <;> rfl

/-- The outline root: the first catalog child of kind outlineRoot. -/
def outlineRootOf (c : Doc) : Option Nat :=
  (c.edges.find? fun (u, _, v) => u == c.root && c.nodes.contains (v, .outlineRoot)).map (·.2.2)

theorem outlineRootOf_spec (c : Doc) (o : Nat) (h : outlineRootOf c = some o) :
    (∃ l, (c.root, l, o) ∈ c.edges) ∧ (o, NodeKind.outlineRoot) ∈ c.nodes := by
  simp only [outlineRootOf, Option.map_eq_some_iff] at h
  obtain ⟨⟨s, lab, t⟩, hf, rfl⟩ := h
  have hm := List.mem_of_find?_eq_some hf
  have hp := List.find?_some hf
  simp only [Bool.and_eq_true, beq_iff_eq, List.contains_iff_mem] at hp
  obtain ⟨rfl, hk⟩ := hp
  exact ⟨⟨lab, hm⟩, hk⟩


/-- Every walked outline item is an outline-item node reachable from any node
`r` that reaches the chain start, provided outline items are never forbidden. -/
theorem outlineWalk_reach (c d : Doc) (forbidden : List Nat) (r : Nat)
    (sub : ∀ e, e ∈ c.edges → e ∈ d.edges)
    (items_ok : ∀ x, (x, NodeKind.outlineItem) ∈ c.nodes → x ∉ forbidden) :
    ∀ (fuel depth : Nat) (start : Option Nat) (vis : List Nat),
      (∀ x, start = some x → (x, NodeKind.outlineItem) ∈ c.nodes → ReachAvoid d forbidden r x) →
      ∀ id, id ∈ flattenOutlines (outlineWalk c fuel depth start vis).1 →
        ReachAvoid d forbidden r id ∧ (id, NodeKind.outlineItem) ∈ c.nodes
  | 0, _, _, _, _, id, h => by simp [outlineWalk, flattenOutlines] at h
  | _ + 1, _, none, _, _, id, h => by simp [outlineWalk, flattenOutlines] at h
  | fuel + 1, depth, some x, vis, hstart, id, h => by
    simp only [outlineWalk] at h
    split at h
    next => simp [flattenOutlines] at h
    next hcond =>
      have hk' : (x, NodeKind.outlineItem) ∈ c.nodes := by
        simp only [Bool.or_eq_true, decide_eq_true_eq, Bool.not_eq_true', not_or,
          Bool.not_eq_false] at hcond
        simpa using hcond.2
      have hx := hstart x rfl hk'
      simp only [flattenOutlines, flattenOutline, List.mem_append, List.mem_cons] at h
      rcases h with (rfl | hc) | hn
      · exact ⟨hx, hk'⟩
      · refine outlineWalk_reach c d forbidden r sub items_ok fuel (depth + 1) _ _ ?_ id hc
        intro y hy hyk
        exact .step .first hx (sub _ (edgeTarget_mem c x .first y hy)) (items_ok y hyk)
      · refine outlineWalk_reach c d forbidden r sub items_ok fuel depth _ _ ?_ id hn
        intro y hy hyk
        exact .step .next hx (sub _ (edgeTarget_mem c x .next y hy)) (items_ok y hyk)

theorem outlineChain_reach (c d : Doc) (forbidden : List Nat) (r : Nat)
    (sub : ∀ e, e ∈ c.edges → e ∈ d.edges)
    (items_ok : ∀ x, (x, NodeKind.outlineItem) ∈ c.nodes → x ∉ forbidden)
    (fuel : Nat) (start : Option Nat)
    (hstart : ∀ x, start = some x → (x, NodeKind.outlineItem) ∈ c.nodes →
      ReachAvoid d forbidden r x) :
    ∀ id, id ∈ flattenOutlines (outlineChain c fuel start) →
      ReachAvoid d forbidden r id ∧ (id, NodeKind.outlineItem) ∈ c.nodes :=
  outlineWalk_reach c d forbidden r sub items_ok fuel 0 start [] hstart

/-! ## Relinked outline records only point inside the promoted forest -/

theorem outlineId_mem : ∀ (cs : List OutlineTree) (c : OutlineTree),
    c ∈ cs → outlineId c ∈ flattenOutlines cs
  | [], _, h => by simp at h
  | .item i dst cl ch :: cs, c, h => by
    simp only [List.mem_cons] at h
    rcases h with rfl | h
    · simp [outlineId, flattenOutlines, flattenOutline]
    · simp only [flattenOutlines, List.mem_append]
      exact Or.inr (outlineId_mem cs c h)

/-- Every field value of an outline record satisfies `Q`. -/
def fieldsIn (k : OutlineLinks) (Q : Nat → Prop) : Prop :=
  ∀ v, (k.parent = some v ∨ k.first = some v ∨ k.last = some v ∨ k.prev = some v ∨
    k.next = some v) → Q v

mutual
theorem relinkItem_ok : ∀ (parent prev next : Option Nat) (t : OutlineTree),
    ∀ k ∈ relinkItem parent prev next t, k.id ∈ flattenOutline t ∧
      fieldsIn k (fun v => v ∈ flattenOutline t ∨ parent = some v ∨ prev = some v ∨
        next = some v)
  | parent, prev, next, .item id dst closed children => by
    intro k hk
    simp only [relinkItem, List.mem_cons] at hk
    rcases hk with rfl | hk
    · refine ⟨by simp [flattenOutline], ?_⟩
      intro v hv
      simp only at hv
      rcases hv with hv | hv | hv | hv | hv
      · exact Or.inr (Or.inl hv)
      · left
        simp only [flattenOutline, List.mem_cons]
        right
        obtain ⟨c, hc, rfl⟩ := List.mem_map.mp (List.mem_of_head? hv)
        exact outlineId_mem children c hc
      · left
        simp only [flattenOutline, List.mem_cons]
        right
        obtain ⟨c, hc, rfl⟩ := List.mem_map.mp (List.mem_of_getLast? hv)
        exact outlineId_mem children c hc
      · exact Or.inr (Or.inr (Or.inl hv))
      · exact Or.inr (Or.inr (Or.inr hv))
    · obtain ⟨hid, hf⟩ := relinkChildren_ok (some id) none children k hk
      refine ⟨by simp [flattenOutline, hid], ?_⟩
      intro v hv
      rcases hf v hv with h | h | h
      · exact Or.inl (by simp [flattenOutline, h])
      · simp only [Option.some.injEq] at h
        exact Or.inl (by simp [flattenOutline, h])
      · simp at h
theorem relinkChildren_ok : ∀ (parent prev : Option Nat) (ts : List OutlineTree),
    ∀ k ∈ relinkChildren parent prev ts, k.id ∈ flattenOutlines ts ∧
      fieldsIn k (fun v => v ∈ flattenOutlines ts ∨ parent = some v ∨ prev = some v)
  | _, _, [] => by simp [relinkChildren]
  | parent, prev, t :: ts => by
    intro k hk
    simp only [relinkChildren, List.mem_append] at hk
    rcases hk with hk | hk
    · obtain ⟨hid, hf⟩ := relinkItem_ok parent prev (ts.head?.map outlineId) t k hk
      refine ⟨by simp [flattenOutlines, hid], ?_⟩
      intro v hv
      rcases hf v hv with h | h | h | h
      · exact Or.inl (by simp [flattenOutlines, h])
      · exact Or.inr (Or.inl h)
      · exact Or.inr (Or.inr h)
      · left
        simp only [flattenOutlines, List.mem_append]
        right
        obtain ⟨c, hc, hcv⟩ := Option.map_eq_some_iff.mp h
        rw [← hcv]
        exact outlineId_mem ts c (List.mem_of_head? hc)
    · obtain ⟨hid, hf⟩ := relinkChildren_ok parent (some (outlineId t)) ts k hk
      refine ⟨by simp [flattenOutlines, hid], ?_⟩
      intro v hv
      rcases hf v hv with h | h | h
      · exact Or.inl (by simp [flattenOutlines, h])
      · exact Or.inr (Or.inl h)
      · simp only [Option.some.injEq] at h
        subst h
        left
        simp only [flattenOutlines, List.mem_append]
        left
        cases t with
        | item i _ _ _ => simp [outlineId, flattenOutline]
end

mutual
theorem outlineEntries_fst : ∀ (t : OutlineTree) (x : Nat) (dst : Option Nat),
    (x, dst) ∈ outlineEntries t → x ∈ flattenOutline t
  | .item id _ _ children, x, dst, h => by
    simp only [outlineEntries, List.mem_cons, Prod.mk.injEq] at h
    rcases h with ⟨rfl, _⟩ | h
    · simp [flattenOutline]
    · simp [flattenOutline, outlinesEntries_fst children x dst h]
theorem outlinesEntries_fst : ∀ (ts : List OutlineTree) (x : Nat) (dst : Option Nat),
    (x, dst) ∈ outlinesEntries ts → x ∈ flattenOutlines ts
  | [], _, _, h => by simp [outlinesEntries] at h
  | t :: ts, x, dst, h => by
    simp only [outlinesEntries, List.mem_append] at h
    simp only [flattenOutlines, List.mem_append]
    rcases h with h | h
    · exact Or.inl (outlineEntries_fst t x dst h)
    · exact Or.inr (outlinesEntries_fst ts x dst h)
end

/-- Promotion keeps a subset of the extracted outline ids. -/
theorem promoted_ids_subset (rd : List Nat) (ts : List OutlineTree) (x : Nat)
    (h : x ∈ flattenOutlines (promoteOutlines rd ts)) : x ∈ flattenOutlines ts := by
  rw [promote_list] at h
  simp only [keptIds, List.mem_map, List.mem_filter] at h
  obtain ⟨⟨y, dst⟩, ⟨hm, _⟩, rfl⟩ := h
  exact outlinesEntries_fst ts y dst hm

/-! ## Outline promotion as a graph rewrite (page_prune.rs prune_outlines) -/

def optEdge (id : Nat) (l : Label) : Option Nat → List (Nat × Label × Nat)
  | none => []
  | some v => [(id, l, v)]

theorem optEdge_mem (id : Nat) (l : Label) (o : Option Nat) (e : Nat × Label × Nat)
    (h : e ∈ optEdge id l o) : e.1 = id ∧ o = some e.2.2 := by
  cases o with
  | none => simp [optEdge] at h
  | some v =>
    simp only [optEdge, List.mem_singleton] at h
    subst h
    exact ⟨rfl, rfl⟩

def linkEdges (k : OutlineLinks) : List (Nat × Label × Nat) :=
  optEdge k.id .parent k.parent ++ optEdge k.id .first k.first ++ optEdge k.id .last k.last ++
    optEdge k.id .prev k.prev ++ optEdge k.id .next k.next

theorem linkEdges_target (k : OutlineLinks) (e : Nat × Label × Nat) (h : e ∈ linkEdges k) :
    k.parent = some e.2.2 ∨ k.first = some e.2.2 ∨ k.last = some e.2.2 ∨
      k.prev = some e.2.2 ∨ k.next = some e.2.2 := by
  simp only [linkEdges, List.mem_append] at h
  rcases h with (((h | h) | h) | h) | h
  · exact Or.inl (optEdge_mem _ _ _ e h).2
  · exact Or.inr (Or.inl (optEdge_mem _ _ _ e h).2)
  · exact Or.inr (Or.inr (Or.inl (optEdge_mem _ _ _ e h).2))
  · exact Or.inr (Or.inr (Or.inr (Or.inl (optEdge_mem _ _ _ e h).2)))
  · exact Or.inr (Or.inr (Or.inr (Or.inr (optEdge_mem _ _ _ e h).2)))

/-- The outline root's rewritten /First and /Last. -/
def rootLinkEdges (o : Nat) (promoted : List OutlineTree) : List (Nat × Label × Nat) :=
  optEdge o .first (promoted.head?.map outlineId) ++ optEdge o .last (promoted.getLast?.map outlineId)

def outlineLabels : List Label := [.first, .last, .next, .prev, .parent]

/-- Destination ids judged removed (named destinations resolve through `env`). -/
def removedDestIds (c : Doc) (env : DestinationEnv) (removed : List Nat) : List Nat :=
  c.edges.filterMap fun (_, l, v) =>
    if l == .dest && targetRemoved env removed 129 (.reference v) then some v else none

/-- Remove outline items whose destination is removed, promote their children,
and rewrite every outline link from the promoted forest. -/
def promoteOutlineGraph (c : Doc) (env : DestinationEnv) (removed : List Nat) : Doc :=
  match outlineRootOf c with
  | none => c
  | some o =>
    let trees := outlineChain c c.nodes.length (edgeTarget c o .first)
    let rd := removedDestIds c env removed
    let promoted := promoteOutlines rd trees
    let removedItems := (outlinesEntries trees).filterMap fun (id, dst) =>
      if dst.any rd.contains then some id else none
    { c with edges := c.edges.filter (fun (u, l, v) =>
        !(outlineLabels.contains l && (c.nodes.contains (u, .outlineItem) || u == o)) &&
          !removedItems.contains u && !removedItems.contains v) ++
        rootLinkEdges o promoted ++ (relink (some o) promoted).flatMap linkEdges }

theorem promoteOutlineGraph_nodes_root (c : Doc) (env : DestinationEnv) (removed : List Nat) :
    (promoteOutlineGraph c env removed).nodes = c.nodes ∧
      (promoteOutlineGraph c env removed).root = c.root := by
  unfold promoteOutlineGraph
  split <;> exact ⟨rfl, rfl⟩

/-- Every edge after promotion is an original edge or a rewritten outline link
whose target is the outline root or an extracted outline item. -/
theorem promoteOutlineGraph_edges (c : Doc) (env : DestinationEnv) (removed : List Nat)
    (e : Nat × Label × Nat) (h : e ∈ (promoteOutlineGraph c env removed).edges) :
    e ∈ c.edges ∨ ∃ o, outlineRootOf c = some o ∧
      (e.2.2 = o ∨ e.2.2 ∈ flattenOutlines (outlineChain c c.nodes.length (edgeTarget c o .first))) := by
  unfold promoteOutlineGraph at h
  split at h
  next => exact Or.inl h
  next o ho =>
    simp only [List.mem_append, List.mem_flatMap] at h
    rcases h with (h | h) | ⟨k, hk, he⟩
    · exact Or.inl (List.mem_filter.mp h).1
    · right
      refine ⟨o, ho, ?_⟩
      simp only [rootLinkEdges, List.mem_append] at h
      right
      rcases h with h | h
      · obtain ⟨_, hv⟩ := optEdge_mem _ _ _ e h
        obtain ⟨c', hc, hcv⟩ := Option.map_eq_some_iff.mp hv
        rw [← hcv]
        exact promoted_ids_subset _ _ _ (outlineId_mem _ c' (List.mem_of_head? hc))
      · obtain ⟨_, hv⟩ := optEdge_mem _ _ _ e h
        obtain ⟨c', hc, hcv⟩ := Option.map_eq_some_iff.mp hv
        rw [← hcv]
        exact promoted_ids_subset _ _ _ (outlineId_mem _ c' (List.mem_of_getLast? hc))
    · right
      refine ⟨o, ho, ?_⟩
      obtain ⟨_, hf⟩ := relinkChildren_ok (some o) none _ k hk
      rcases hf e.2.2 (linkEdges_target k e he) with h | h | h
      · exact Or.inr (promoted_ids_subset _ _ _ h)
      · simp only [Option.some.injEq] at h
        exact Or.inl h.symm
      · simp at h

/-! ## Removed named destinations (page_prune.rs:148-171, 186-212) -/

/-- Catalog destination names whose target resolves to a removed page. -/
def removedNames (d : Doc) (removed : List Nat) : List String :=
  ((destinationEnv d).names.filter fun (_, dst) =>
    targetRemoved (destinationEnv d) removed 129 dst).map Prod.fst

/-- Whether `v` is the node of a removed destination name. -/
def namedRemoved (c : Doc) (names : List String) (v : Nat) : Bool :=
  c.nodes.any fun (id, kind) => id == v &&
    match kind with
    | .destinationName key => names.contains key
    | _ => false

/-- Drop every reference to a removed name's node (legacy Dests entries and
Names array pairs). -/
def pruneRemovedNames (c : Doc) (names : List String) : Doc :=
  { c with edges := c.edges.filter fun (_, _, v) => !namedRemoved c names v }

theorem pruneRemovedNames_no_edge (c : Doc) (names : List String) (key : String) (v : Nat)
    (hk : key ∈ names) (hv : (v, NodeKind.destinationName key) ∈ c.nodes) (u : Nat) (l : Label) :
    (u, l, v) ∉ (pruneRemovedNames c names).edges := by
  intro he
  simp only [pruneRemovedNames, List.mem_filter, Bool.not_eq_eq_eq_not, Bool.not_true] at he
  have : namedRemoved c names v = true := by
    simp only [namedRemoved, List.any_eq_true]
    exact ⟨(v, .destinationName key), hv, by simp [hk]⟩
  rw [this] at he
  exact Bool.noConfusion he.2

/-! ## The pipeline in Rust order -/

/-- page_prune.rs `prune` composed in order:
| Lean step | Rust |
| directFileOnRemovedPage | direct /AF and /FS on removed pages fail closed |
| stripXfa | XFA and NeedsRendering removal |
| pruneFilesAndWidgets | file specs, widgets and field parents (to line 147) |
| removedNames | removed-name collection, lines 148-171 (from the original catalog) |
| applyStructPruning | structure_prune::prune or fallback, lines 173-180 |
| prunedSnapshot | `let snapshot = doc.clone()`, line 182 |
| promoteOutlineGraph | prune_outlines, line 183 |
| pruneRemovedNames | legacy Dests and Names arrays, lines 184-212 |
| pruneLinksFromSnapshot, removeReferences | clean over every object, lines 213-215 |
Name-tree /Limits recomputation (line 216) changes no references and is modeled in WriteTrees. -/
def prunePages (d : Doc) (removed : List Nat) : Except PdfErr (Doc × List Warning) :=
  match directFileOnRemovedPage d removed with
  | .error e => .error e
  | .ok _ =>
    let env := destinationEnv d
    let names := removedNames d removed
    let result := applyStructPruning (pruneFilesAndWidgets (stripXfa d removed) removed) removed
    let snapshot := result.1
    let outlined := promoteOutlineGraph snapshot env removed
    let named := pruneRemovedNames outlined names
    let cleaned := removeReferences (pruneLinksFromSnapshot named snapshot env removed) removed
    .ok (cleaned, if result.2 then [.structureFallback] else [])

/-- Shape of a successful run, for the theorems below. -/
theorem prunePages_ok (d p : Doc) (removed : List Nat) (w : List Warning)
    (h : prunePages d removed = .ok (p, w)) :
    p = removeReferences (pruneLinksFromSnapshot
      (pruneRemovedNames (promoteOutlineGraph (prunedSnapshot d removed) (destinationEnv d) removed)
        (removedNames d removed))
      (prunedSnapshot d removed) (destinationEnv d) removed) removed := by
  unfold prunePages at h
  split at h
  · simp at h
  · simp only [Except.ok.injEq, Prod.mk.injEq] at h
    rw [← h.1]
    rfl

theorem prunePages_nodes_root (d p : Doc) (removed : List Nat) (w : List Warning)
    (h : prunePages d removed = .ok (p, w)) : p.nodes = d.nodes ∧ p.root = d.root := by
  rw [prunePages_ok d p removed w h]
  obtain ⟨_, sn, sr⟩ := prunedSnapshot_sub d removed
  obtain ⟨pn, pr⟩ := promoteOutlineGraph_nodes_root (prunedSnapshot d removed) (destinationEnv d) removed
  exact ⟨by simp only [removeReferences, pruneLinksFromSnapshot, pruneRemovedNames]; rw [pn, sn],
    by simp only [removeReferences, pruneLinksFromSnapshot, pruneRemovedNames]; rw [pr, sr]⟩

theorem prunePages_no_edge_into_removed (d p : Doc) (removed : List Nat) (w : List Warning)
    (h : prunePages d removed = .ok (p, w)) (u v : Nat) (l : Label)
    (he : (u, l, v) ∈ p.edges) : v ∉ removed := by
  rw [prunePages_ok d p removed w h] at he
  exact no_edge_into_forbidden _ removed u v l he

/-- Every output edge is an original edge, or a rewritten outline link whose
target is the outline root or an extracted outline item of the snapshot. -/
theorem prunePages_edges (d p : Doc) (removed : List Nat) (w : List Warning)
    (h : prunePages d removed = .ok (p, w)) (e : Nat × Label × Nat) (he : e ∈ p.edges) :
    e ∈ d.edges ∨ ∃ o, outlineRootOf (prunedSnapshot d removed) = some o ∧
      (e.2.2 = o ∨ e.2.2 ∈ flattenOutlines (outlineChain (prunedSnapshot d removed)
        (prunedSnapshot d removed).nodes.length (edgeTarget (prunedSnapshot d removed) o .first))) := by
  rw [prunePages_ok d p removed w h] at he
  simp only [removeReferences, pruneLinksFromSnapshot, pruneRemovedNames, List.mem_filter] at he
  rcases promoteOutlineGraph_edges _ _ _ e he.1.1.1 with hs | hn
  · exact Or.inl ((prunedSnapshot_sub d removed).1 e hs)
  · exact Or.inr hn

/-! ## Privacy over the full pipeline -/

theorem reachFuelSteps_invariant (p : Doc) (Q : Nat → Prop)
    (step : ∀ u l v, (u, l, v) ∈ p.edges → Q u → Q v) :
    ∀ (fuel : Nat) (seen : List Nat), (∀ x ∈ seen, Q x) →
      ∀ x ∈ reachFuelSteps p [] fuel seen, Q x
  | 0, _, h => h
  | fuel + 1, seen, h => by
    apply reachFuelSteps_invariant p Q step fuel
    intro x hx
    simp only [expand, List.mem_append, List.mem_filterMap] at hx
    rcases hx with hx | ⟨⟨u, l, v⟩, he, hv⟩
    · exact h x hx
    · simp only at hv
      split at hv
      next cond =>
        simp only [Option.some.injEq] at hv
        subst hv
        exact step u l _ he (h u cond.1)
      next => contradiction

/-- Every object retained after garbage collection was reachable in the
ORIGINAL document from the catalog without passing through a removed page,
even though outline promotion adds edges that were not in the original. -/
theorem privacy_retained_reachable_avoiding_removed (d p : Doc) (removed : List Nat)
    (w : List Warning) (hwf : WellFormed d removed) (h : prunePages d removed = .ok (p, w))
    (id : Nat) (kind : NodeKind) (member : (id, kind) ∈ (gc p).nodes) :
    ReachAvoid d removed d.root id := by
  obtain ⟨pn, pr⟩ := prunePages_nodes_root d p removed w h
  obtain ⟨se, sn, sr⟩ := prunedSnapshot_sub d removed
  have rootReach : ReachAvoid d removed d.root d.root := .refl _ hwf.root_kept
  -- Targets of rewritten outline links are reachable in d avoiding removed pages.
  have outlineReach : ∀ o, outlineRootOf (prunedSnapshot d removed) = some o →
      ReachAvoid d removed d.root o ∧
      ∀ x, x ∈ flattenOutlines (outlineChain (prunedSnapshot d removed)
        (prunedSnapshot d removed).nodes.length (edgeTarget (prunedSnapshot d removed) o .first)) →
        ReachAvoid d removed d.root x := by
    intro o ho
    obtain ⟨⟨lab, hro⟩, hok⟩ := outlineRootOf_spec _ o ho
    rw [sr] at hro
    rw [sn] at hok
    have oNot := not_removed_of_kind d removed hwf o .outlineRoot (by decide) hok
    have reachO : ReachAvoid d removed d.root o := .step lab rootReach (se _ hro) oNot
    refine ⟨reachO, fun x hx => ?_⟩
    have items_ok : ∀ y, (y, NodeKind.outlineItem) ∈ (prunedSnapshot d removed).nodes →
        y ∉ removed := by
      intro y hy
      rw [sn] at hy
      exact not_removed_of_kind d removed hwf y .outlineItem (by decide) hy
    refine (outlineChain_reach (prunedSnapshot d removed) d removed d.root se items_ok _ _ ?_ x hx).1
    intro y hy hyk
    exact .step .first reachO (se _ (edgeTarget_mem _ o .first y hy)) (items_ok y hyk)
  have step : ∀ u l v, (u, l, v) ∈ p.edges →
      ReachAvoid d removed d.root u → ReachAvoid d removed d.root v := by
    intro u l v he hu
    have hv := prunePages_no_edge_into_removed d p removed w h u v l he
    rcases prunePages_edges d p removed w h (u, l, v) he with hd | ⟨o, ho, ht⟩
    · exact .step l hu hd hv
    · obtain ⟨ro, rx⟩ := outlineReach o ho
      rcases ht with ht | ht
      · simp only at ht
        rw [ht]
        exact ro
      · exact rx v ht
  have reach : id ∈ reachable p p.root := by
    simpa [gc, subgraph] using (List.mem_filter.mp member).2
  simp only [reachable, reachAvoiding, List.not_mem_nil, ↓reduceIte, reachFuel,
    Oracle.Fuel.clamp, Nat.min_self] at reach
  refine reachFuelSteps_invariant p (ReachAvoid d removed d.root) step _ [p.root] ?_ id reach
  intro x hx
  simp only [List.mem_singleton] at hx
  rw [hx, pr]
  exact rootReach

/-- A removed page never survives garbage collection of the full pipeline. -/
theorem removed_pages_not_retained (d p : Doc) (removed : List Nat) (w : List Warning)
    (hwf : WellFormed d removed) (h : prunePages d removed = .ok (p, w))
    (id : Nat) (kind : NodeKind) (member : (id, kind) ∈ (gc p).nodes) : id ∉ removed :=
  (privacy_retained_reachable_avoiding_removed d p removed w hwf h id kind member).target_not_forbidden

/-! ## Destinations over the full pipeline -/

/-- No retained edge targets the node of a destination name that resolves to a
removed page. -/
theorem prunePages_removed_name_unreferenced (d p : Doc) (removed : List Nat)
    (w : List Warning) (h : prunePages d removed = .ok (p, w)) (key : String) (v : Nat)
    (hk : key ∈ removedNames d removed) (hv : (v, NodeKind.destinationName key) ∈ d.nodes)
    (u : Nat) (l : Label) : (u, l, v) ∉ p.edges := by
  intro he
  rw [prunePages_ok d p removed w h] at he
  simp only [removeReferences, pruneLinksFromSnapshot, List.mem_filter] at he
  have hv' : (v, NodeKind.destinationName key) ∈
      (promoteOutlineGraph (prunedSnapshot d removed) (destinationEnv d) removed).nodes := by
    rw [(promoteOutlineGraph_nodes_root _ _ _).1, (prunedSnapshot_sub d removed).2.1]
    exact hv
  exact pruneRemovedNames_no_edge _ _ key v hk hv' u l he.1.1

/-- A Dest or OpenAction edge whose target resolves (directly or by name) to a
removed page is absent from the output. -/
theorem prunePages_removed_destination (d p : Doc) (removed : List Nat) (w : List Warning)
    (h : prunePages d removed = .ok (p, w)) (source target : Nat) (label : Label)
    (hl : label = .dest ∨ label = .openAction)
    (hd : targetRemoved (destinationEnv d) removed 129 (.reference target) = true) :
    (source, label, target) ∉ p.edges := by
  intro he
  rw [prunePages_ok d p removed w h] at he
  simp only [removeReferences, pruneLinksFromSnapshot, List.mem_filter] at he
  have hf := he.1.2
  rcases hl with rfl | rfl <;> simp [hd] at hf

/-- A GoTo link is unlinked when, in the snapshot Rust cleans against, its
action's destination resolves to a removed page. -/
theorem prunePages_removed_goto (d p : Doc) (removed : List Nat) (w : List Warning)
    (h : prunePages d removed = .ok (p, w)) (source action dest : Nat)
    (ha : (action, NodeKind.gotoAction) ∈ d.nodes)
    (he : (action, Label.dest, dest) ∈ (prunedSnapshot d removed).edges)
    (hd : targetRemoved (destinationEnv d) removed 129 (.reference dest) = true) :
    (source, Label.a, action) ∉ p.edges := by
  intro hm
  rw [prunePages_ok d p removed w h] at hm
  simp only [removeReferences, pruneLinksFromSnapshot, List.mem_filter] at hm
  have hf := hm.1.2
  have ha' : (action, NodeKind.gotoAction) ∈ (prunedSnapshot d removed).nodes := by
    rw [(prunedSnapshot_sub d removed).2.1]; exact ha
  have hany : (prunedSnapshot d removed).edges.any (fun (s, kind, dst) =>
      s == action && kind == .dest &&
        targetRemoved (destinationEnv d) removed 129 (.reference dst)) = true :=
    List.any_eq_true.mpr ⟨_, he, by simp [hd]⟩
  simp [ha', hany] at hf

end NokoSpec.Plugins.Pdf
