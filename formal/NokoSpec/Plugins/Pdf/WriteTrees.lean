import NokoSpec.Plugins.Pdf.WriteGraph

namespace NokoSpec.Plugins.Pdf

/-- An outline item's destination is an object id; none denotes an item without a target. -/
inductive OutlineTree where
  | item (id : Nat) (dest : Option Nat) (closed : Bool) (children : List OutlineTree)
  deriving Repr

mutual
  def flattenOutline : OutlineTree → List Nat
    | .item id _ _ children => id :: flattenOutlines children
  def flattenOutlines : List OutlineTree → List Nat
    | [] => []
    | t :: ts => flattenOutline t ++ flattenOutlines ts
end

mutual
  /-- Removed items are replaced by their surviving children in their original order. -/
  def promoteOutline (removed : List Nat) : OutlineTree → List OutlineTree
    | .item id dest closed children =>
      let children' := promoteOutlines removed children
      if dest.any removed.contains then children' else [.item id dest closed children']
  def promoteOutlines (removed : List Nat) : List OutlineTree → List OutlineTree
    | [] => []
    | t :: ts => promoteOutline removed t ++ promoteOutlines removed ts
end

/-- Links written into an outline item after promotion. Counts are signed:
closed items record the negated number of descendants visible when opened. -/
structure OutlineLinks where
  id : Nat
  parent : Option Nat
  first : Option Nat
  last : Option Nat
  prev : Option Nat
  next : Option Nat
  count : Int
  deriving Repr, BEq

def outlineId : OutlineTree → Nat
  | .item id _ _ _ => id

def visibleChildren : List OutlineTree → Nat
  | [] => 0
  | .item _ _ closed children :: rest =>
    1 + (if closed then 0 else visibleChildren children) + visibleChildren rest

mutual
  def relinkItem (parent prev next : Option Nat) : OutlineTree → List OutlineLinks
    | .item id _ closed children =>
      let ids := children.map outlineId
      let n : Int := Int.ofNat (visibleChildren children)
      { id := id, parent := parent, first := ids.head?, last := ids.getLast?,
        prev := prev, next := next, count := if closed then -n else n } ::
        relinkChildren (some id) none children
  def relinkChildren (parent prev : Option Nat) : List OutlineTree → List OutlineLinks
    | [] => []
    | t :: ts =>
      relinkItem parent prev (ts.head?.map outlineId) t ++
        relinkChildren parent (some (outlineId t)) ts
end

/-- Rebuild outline pointers from the promoted tree, preserving sibling order. -/
def relink (parent : Option Nat) (trees : List OutlineTree) : List OutlineLinks :=
  relinkChildren parent none trees

/-- The first relinked record carries the item's parent and child endpoints. -/
theorem relink_item_endpoints (parent prev next : Option Nat) (id : Nat)
    (dest : Option Nat) (closed : Bool) (children : List OutlineTree) :
    ∃ links, relinkItem parent prev next (.item id dest closed children) = links ∧
      (links.head?).map (·.parent) = some parent ∧
      (links.head?).map (·.first) = some ((children.map outlineId).head?) ∧
      (links.head?).map (·.last) = some ((children.map outlineId).getLast?) := by
  simp [relinkItem]

/-- A tree leaf stores key/value pairs; branches contain child nodes. -/
inductive KeyTree (Key : Type) where
  | leaf (pairs : List (Key × Nat))
  | branch (children : List (KeyTree Key))
  deriving Repr

abbrev NameTree := KeyTree (List UInt8)
abbrev NumberTree := KeyTree Nat

mutual
  /-- Drop nodes that become empty through pruning; preserve already empty nodes. -/
  def pruneTree (removed : List Nat) : KeyTree Key → Option (KeyTree Key)
    | .leaf pairs =>
      let retained := pairs.filter fun (_, value) => !removed.contains value
      if !pairs.isEmpty && retained.isEmpty then none else some (.leaf retained)
    | .branch children =>
      let retained := pruneTrees removed children
      if !children.isEmpty && retained.isEmpty then none else some (.branch retained)
  def pruneTrees (removed : List Nat) : List (KeyTree Key) → List (KeyTree Key)
    | [] => []
    | t :: ts => (pruneTree removed t).toList ++ pruneTrees removed ts
end

def pruneNameTree (removed : List Nat) (t : NameTree) : Option NameTree := pruneTree removed t
def pruneNumberTree (removed : List Nat) (t : NumberTree) : Option NumberTree := pruneTree removed t

/-- Apply name-tree pruning to every entry in the catalog Names dictionary. -/
def applyToAllNameTrees (removed : List Nat) (trees : List (String × NameTree)) :
    List (String × NameTree) :=
  trees.filterMap fun (name, tree) => (pruneNameTree removed tree).map (name, ·)

/-- P9-DIV-PDF-NAMETREES: the model applies pruning to both destination
and embedded-file trees, including a non-destination tree left empty. -/
example : applyToAllNameTrees [2]
    [("Dests", .leaf [([65], 1)]), ("EmbeddedFiles", .leaf [([66], 2)])] =
    [("Dests", .leaf [([65], 1)])] := by
  rfl

/-- Every catalog name tree is independently pruned, including trees whose
names are not among the commonly recognized PDF name-tree categories. -/
theorem applyToAllNameTrees_spec (removed : List Nat) (trees : List (String × NameTree))
    (name : String) (result : NameTree) :
    (name, result) ∈ applyToAllNameTrees removed trees ↔
      ∃ tree, (name, tree) ∈ trees ∧ pruneNameTree removed tree = some result := by
  simp only [applyToAllNameTrees, List.mem_filterMap]
  constructor
  · rintro ⟨⟨originalName, tree⟩, hmem, hresult⟩
    cases hprune : pruneNameTree removed tree with
    | none => simp [hprune] at hresult
    | some pruned =>
      simp only [hprune, Option.map_some, Option.some.injEq, Prod.mk.injEq] at hresult
      rcases hresult with ⟨rfl, rfl⟩
      exact ⟨tree, hmem, hprune⟩
  · rintro ⟨tree, hmem, hprune⟩
    exact ⟨(name, tree), hmem, by simp [hprune]⟩

mutual
  def treeKeys : KeyTree Key → List Key
    | .leaf pairs => pairs.map Prod.fst
    | .branch children => treesKeys children
  def treesKeys : List (KeyTree Key) → List Key
    | [] => []
    | t :: ts => treeKeys t ++ treesKeys ts
end

/-- Recompute limits from all descendants, using the key type's ordering. -/
def keyBounds [Ord Key] (keys : List Key) : Option (Key × Key) :=
  match keys with
  | [] => none
  | key :: rest => some <| rest.foldl (fun (lo, hi) key =>
      (if compare key lo == .lt then key else lo,
       if compare key hi == .gt then key else hi)) (key, key)

/-- Both bounds selected by the fold are input keys, independently of order laws. -/
theorem keyBounds_members [Ord Key] (keys : List Key) (lo hi : Key)
    (h : keyBounds keys = some (lo, hi)) : lo ∈ keys ∧ hi ∈ keys := by
  have fold_members (xs : List Key) (a b : Key) :
      let result := xs.foldl (fun (l, u) k =>
        (if compare k l == .lt then k else l,
         if compare k u == .gt then k else u)) (a, b)
      (result.1 = a ∨ result.1 ∈ xs) ∧ (result.2 = b ∨ result.2 ∈ xs) := by
    induction xs generalizing a b with
    | nil => simp
    | cons x xs ih =>
      simp only [List.foldl_cons]
      specialize ih (if compare x a == .lt then x else a)
        (if compare x b == .gt then x else b)
      simp only [List.mem_cons]
      constructor
      · rcases ih.1 with h | h
        · rw [h]; split <;> simp_all
        · exact Or.inr (Or.inr h)
      · rcases ih.2 with h | h
        · rw [h]; split <;> simp_all
        · exact Or.inr (Or.inr h)
  cases keys with
  | nil => simp [keyBounds] at h
  | cons x xs =>
    simp only [keyBounds, Option.some.injEq] at h
    have hm := fold_members xs x x
    rw [h] at hm
    simp only [List.mem_cons]
    exact ⟨hm.1, hm.2⟩

theorem keyBounds_none_iff [Ord Key] (keys : List Key) :
    keyBounds keys = none ↔ keys = [] := by
  cases keys <;> simp [keyBounds]

inductive LimitedTree (Key : Type) where
  | leaf (limits : Option (Key × Key)) (pairs : List (Key × Nat))
  | branch (limits : Option (Key × Key)) (children : List (LimitedTree Key))
  deriving Repr

mutual
  def recomputeLimits [Ord Key] (root : Bool) (tree : KeyTree Key) : LimitedTree Key :=
    let bounds := if root then none else keyBounds (treeKeys tree)
    match tree with
    | .leaf pairs => .leaf bounds pairs
    | .branch children => .branch bounds (recomputeChildLimits children)
  def recomputeChildLimits [Ord Key] : List (KeyTree Key) → List (LimitedTree Key)
    | [] => []
    | t :: ts => recomputeLimits false t :: recomputeChildLimits ts
end

def recomputeNameLimits (tree : NameTree) := recomputeLimits true tree
def recomputeNumberLimits (tree : NumberTree) := recomputeLimits true tree

/-- Root Limits are omitted for both leaf and branch trees. -/
theorem name_root_limits_absent (tree : NameTree) :
    match recomputeNameLimits tree with
    | .leaf limits _ => limits = none
    | .branch limits _ => limits = none := by
  cases tree <;> simp [recomputeNameLimits, recomputeLimits]

theorem number_root_limits_absent (tree : NumberTree) :
    match recomputeNumberLimits tree with
    | .leaf limits _ => limits = none
    | .branch limits _ => limits = none := by
  cases tree <;> simp [recomputeNumberLimits, recomputeLimits]

/-- Non-root nodes have limits exactly when their subtree has keys. -/
theorem nonroot_limits_present_iff [Ord Key] (tree : KeyTree Key) :
    (match recomputeLimits false tree with
     | .leaf limits _ => limits ≠ none
     | .branch limits _ => limits ≠ none) ↔ treeKeys tree ≠ [] := by
  cases tree <;> simp [recomputeLimits, treeKeys, keyBounds_none_iff]

/-- A nonempty root is a counterexample to requiring root limits. -/
theorem number_root_nonempty_limits_counterexample :
    treeKeys (KeyTree.leaf [(1, 0)] : NumberTree) ≠ [] ∧
    (match recomputeNumberLimits (.leaf [(1, 0)]) with
     | .leaf limits _ => limits = none
     | .branch limits _ => limits = none) := by
  simp [treeKeys, recomputeNumberLimits, recomputeLimits]

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf
mutual
 def outlineEntries : OutlineTree → List (Nat × Option Nat)
 | .item id dest _ children => (id, dest) :: outlinesEntries children
 def outlinesEntries : List OutlineTree → List (Nat × Option Nat)
 | [] => []
 | t :: ts => outlineEntries t ++ outlinesEntries ts
end

def keptIds (removed : List Nat) (entries : List (Nat × Option Nat)) : List Nat :=
  (entries.filter fun (_, dest) => !(dest.any removed.contains)).map Prod.fst

theorem flattenOutlines_append (xs ys : List OutlineTree) :
    flattenOutlines (xs ++ ys) = flattenOutlines xs ++ flattenOutlines ys := by
  induction xs with
  | nil => rfl
  | cons x xs ih => simp [flattenOutlines, ih, List.append_assoc]

mutual
 theorem promote_preserves_preorder_of_kept (removed : List Nat) (t : OutlineTree) :
    flattenOutlines (promoteOutline removed t) = keptIds removed (outlineEntries t) := by
  cases t with
  | item id dest closed children =>
    simp only [promoteOutline, outlineEntries]
    split <;> simp_all [flattenOutlines, flattenOutline, keptIds, promote_list]
 theorem promote_list (removed : List Nat) (ts : List OutlineTree) :
    flattenOutlines (promoteOutlines removed ts) = keptIds removed (outlinesEntries ts) := by
  cases ts with
  | nil => rfl
  | cons t ts =>
    simp [promoteOutlines, outlinesEntries, keptIds, flattenOutlines_append, promote_preserves_preorder_of_kept, promote_list]
end
end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

theorem outlinesEntries_append (xs ys : List OutlineTree) :
    outlinesEntries (xs ++ ys) = outlinesEntries xs ++ outlinesEntries ys := by
  induction xs with
  | nil => rfl
  | cons x xs ih => simp [outlinesEntries, ih, List.append_assoc]

mutual
 theorem promote_entries_one (removed : List Nat) (t : OutlineTree) :
    outlinesEntries (promoteOutline removed t) =
      (outlineEntries t).filter (fun e => !(e.2.any removed.contains)) := by
  cases t with
  | item id dest closed children =>
    simp only [promoteOutline, outlineEntries]
    split <;> simp_all [outlinesEntries, outlineEntries, promote_entries_list]
 theorem promote_entries_list (removed : List Nat) (ts : List OutlineTree) :
    outlinesEntries (promoteOutlines removed ts) =
      (outlinesEntries ts).filter (fun e => !(e.2.any removed.contains)) := by
  cases ts with
  | nil => rfl
  | cons t ts =>
    simp [promoteOutlines, outlinesEntries, outlinesEntries_append,
      promote_entries_one, promote_entries_list]
end

theorem promote_no_removed_item (removed : List Nat) (t : OutlineTree) (id : Nat)
    (dest : Option Nat) (h : (id, dest) ∈ outlinesEntries (promoteOutline removed t)) :
    dest.any removed.contains = false := by
  rw [promote_entries_one] at h
  have h' := (List.mem_filter.mp h).2
  simpa using h'

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

theorem relink_sibling_endpoints (parent prev : Option Nat) (t : OutlineTree)
    (ts : List OutlineTree) :
    (relinkChildren parent prev (t :: ts)).head?.map (·.next) =
      some (ts.head?.map outlineId) ∧
    (relinkChildren parent prev (t :: ts)).head?.map (·.prev) = some prev := by
  cases t with
  | item id dest closed children => simp [relinkChildren, relinkItem]

theorem relink_count (parent prev next : Option Nat) (id : Nat)
    (dest : Option Nat) (closed : Bool) (children : List OutlineTree) :
    (relinkItem parent prev next (.item id dest closed children)).head?.map (·.count) =
      some (if closed then -(Int.ofNat (visibleChildren children))
        else Int.ofNat (visibleChildren children)) := by
  simp [relinkItem]

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

-- Relate each output node to its source subtree and expected limits.
mutual
  def LimitsCorrect [Ord Key] (root : Bool) : KeyTree Key → LimitedTree Key → Prop
    | .leaf pairs, .leaf limits pairs' =>
      pairs' = pairs ∧ limits = (if root then none else keyBounds (pairs.map Prod.fst))
    | .branch children, .branch limits children' =>
      limits = (if root then none else keyBounds (treesKeys children)) ∧
        ChildLimitsCorrect children children'
    | _, _ => False
  def ChildLimitsCorrect [Ord Key] : List (KeyTree Key) → List (LimitedTree Key) → Prop
    | [], [] => True
    | t :: ts, u :: us => LimitsCorrect false t u ∧ ChildLimitsCorrect ts us
    | _, _ => False
end

mutual
  theorem recompute_limits_correct [Ord Key] (root : Bool) (t : KeyTree Key) :
      LimitsCorrect root t (recomputeLimits root t) := by
    cases t with
    | leaf pairs => simp [LimitsCorrect, recomputeLimits, treeKeys]
    | branch children =>
      simp only [LimitsCorrect, recomputeLimits, treeKeys, true_and]
      exact recompute_children_correct children
  theorem recompute_children_correct [Ord Key] (ts : List (KeyTree Key)) :
      ChildLimitsCorrect ts (recomputeChildLimits ts) := by
    cases ts with
    | nil => trivial
    | cons t ts =>
      simp only [recomputeChildLimits, ChildLimitsCorrect]
      exact ⟨recompute_limits_correct false t, recompute_children_correct ts⟩
end

/-- Limits on every name-tree node are computed from all descendant keys. -/
theorem name_limits_correct (tree : NameTree) :
    LimitsCorrect true tree (recomputeNameLimits tree) :=
  recompute_limits_correct true tree

/-- Limits on every number-tree node are computed from all descendant keys. -/
theorem number_limits_correct (tree : NumberTree) :
    LimitsCorrect true tree (recomputeNumberLimits tree) :=
  recompute_limits_correct true tree

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

/-- A nonempty leaf whose entries were all removed cannot survive pruning. -/
theorem no_empty_leaf (removed : List Nat) (pairs : List (Key × Nat))
    (nonempty : pairs ≠ [])
    (emptied : pairs.filter (fun (_, value) => !removed.contains value) = []) :
    pruneTree removed (.leaf pairs) = none := by
  cases pairs with
  | nil => contradiction
  | cons pair rest => simp only [pruneTree, List.isEmpty_cons, Bool.not_false, Bool.true_and, emptied, List.isEmpty_nil, ↓reduceIte]

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

/-- Adjacent siblings have reciprocal links, and their records share the
    requested parent. This is independent of the number of descendants. -/
theorem relink_first_two_siblings_consistent (parent prev : Option Nat) (left right : OutlineTree)
    (rest : List OutlineTree) :
    ∃ a b, a ∈ relinkChildren parent prev (left :: right :: rest) ∧
      b ∈ relinkChildren parent prev (left :: right :: rest) ∧
      a.parent = parent ∧ b.parent = parent ∧
      a.next = some (outlineId right) ∧ b.prev = some (outlineId left) := by
  cases left with
  | item leftId leftDest leftClosed leftChildren =>
    cases right with
    | item rightId rightDest rightClosed rightChildren =>
      simp only [relinkChildren, relinkItem, outlineId, List.head?_cons,
        Option.map_some, List.mem_cons, List.mem_append]
      exact ⟨_, _, Or.inl (Or.inl rfl), Or.inr (Or.inl (Or.inl rfl)), rfl, rfl, rfl, rfl⟩

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

/-- Every adjacent pair in a sibling list receives reciprocal links and the
same parent, even when earlier siblings have descendants of their own. -/
theorem relink_adjacent_siblings_consistent (parent prev : Option Nat)
    (before : List OutlineTree) (left right : OutlineTree) (after : List OutlineTree) :
    ∃ a b, a ∈ relinkChildren parent prev (before ++ left :: right :: after) ∧
      b ∈ relinkChildren parent prev (before ++ left :: right :: after) ∧
      a.id = outlineId left ∧ b.id = outlineId right ∧
      a.parent = parent ∧ b.parent = parent ∧
      a.next = some (outlineId right) ∧ b.prev = some (outlineId left) := by
  induction before generalizing prev with
  | nil =>
    cases left with
    | item lid ld lc ls =>
      cases right with
      | item rid rd rc rs =>
        simp only [List.nil_append, relinkChildren, relinkItem, outlineId,
          List.head?_cons, Option.map_some, List.mem_cons, List.mem_append]
        exact ⟨_, _, Or.inl (Or.inl rfl), Or.inr (Or.inl (Or.inl rfl)),
          rfl, rfl, rfl, rfl, rfl, rfl⟩
  | cons first before ih =>
    obtain ⟨a, b, ha, hb, hia, hib, hpa, hpb, hn, hp⟩ :=
      ih (some (outlineId first))
    refine ⟨a, b, ?_, ?_, hia, hib, hpa, hpb, hn, hp⟩
    all_goals
      simp only [List.cons_append, relinkChildren, List.mem_append]
      exact Or.inr (by simpa only [List.cons_append] using ‹_›)

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

/-- The first sibling has no predecessor. -/
theorem relink_first_sibling_no_prev (parent : Option Nat) (t : OutlineTree)
    (ts : List OutlineTree) :
    (relink parent (t :: ts)).head?.map (·.prev) = some none := by
  simpa [relink] using (relink_sibling_endpoints parent none t ts).2

/-- The last sibling has no successor, regardless of its descendants. -/
theorem relink_last_sibling_no_next (parent prev : Option Nat)
    (before : List OutlineTree) (last : OutlineTree) :
    ∃ a, a ∈ relinkChildren parent prev (before ++ [last]) ∧
      a.id = outlineId last ∧ a.parent = parent ∧ a.next = none := by
  induction before generalizing prev with
  | nil =>
    cases last with
    | item id dest closed children =>
      simp only [List.nil_append, relinkChildren, relinkItem, List.head?_nil,
        Option.map_none, outlineId, List.mem_append, List.mem_cons]
      exact ⟨_, Or.inl (Or.inl rfl), rfl, rfl, rfl⟩
  | cons first before ih =>
    obtain ⟨a, ha, hi, hp, hn⟩ := ih (some (outlineId first))
    refine ⟨a, ?_, hi, hp, hn⟩
    simp only [List.cons_append, relinkChildren, List.mem_append]
    exact Or.inr (by simpa only [List.cons_append] using ha)

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

mutual
  /-- Entries in a key tree, in lookup order. -/
  def treeEntries : KeyTree Key → List (Key × Nat)
    | .leaf pairs => pairs
    | .branch children => treesEntries children
  def treesEntries : List (KeyTree Key) → List (Key × Nat)
    | [] => []
    | tree :: rest => treeEntries tree ++ treesEntries rest
end

mutual
  theorem prune_tree_entries (removed : List Nat) (tree : KeyTree Key) :
      (pruneTree removed tree).toList.flatMap treeEntries =
        (treeEntries tree).filter (fun entry => !removed.contains entry.2) := by
    cases tree with
    | leaf pairs =>
      simp only [pruneTree, treeEntries]
      split <;> simp_all [treeEntries] <;> grind
    | branch children =>
      simp only [pruneTree, treeEntries]
      split
      · rename_i h
        have he := prune_trees_entries removed children
        simp_all [treesEntries] <;> assumption
      · simp [treeEntries, prune_trees_entries]
  theorem prune_trees_entries (removed : List Nat) (trees : List (KeyTree Key)) :
      treesEntries (pruneTrees removed trees) =
        (treesEntries trees).filter (fun entry => !removed.contains entry.2) := by
    cases trees with
    | nil => rfl
    | cons tree rest =>
      simp only [pruneTrees, treesEntries, List.filter_append]
      cases h : pruneTree removed tree with
      | none =>
        have ht := prune_tree_entries removed tree
        simp [h] at ht
        simp [prune_trees_entries] <;> assumption
      | some result =>
        have ht := prune_tree_entries removed tree
        simp [h] at ht
        simp [treesEntries, ht, prune_trees_entries]
end

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

/-- Lookup in the same left-to-right order as the tree's entries. -/
def treeLookup [BEq Key] (key : Key) (tree : KeyTree Key) : Option Nat :=
  ((treeEntries tree).find? (fun entry => entry.1 == key)).map Prod.snd

def optionalTreeLookup [BEq Key] (key : Key) (tree : Option (KeyTree Key)) : Option Nat :=
  tree.bind (treeLookup key)

private theorem lookup_filter [BEq Key] (entries : List (Key × Nat)) (removed : List Nat)
    (key : Key) (keep : Bool)
    (uniform : ∀ entry ∈ entries, (entry.1 == key) = true →
      (!removed.contains entry.2) = keep) :
    ((entries.filter (fun entry => !removed.contains entry.2)).find?
      (fun entry => entry.1 == key)).map Prod.snd =
      if keep then (entries.find? (fun entry => entry.1 == key)).map Prod.snd else none := by
  induction entries with
  | nil => simp
  | cons entry rest ih =>
    have tail : ∀ e ∈ rest, (e.1 == key) = true → (!removed.contains e.2) = keep := by
      intro e he hk
      exact uniform e (by simp [he]) hk
    have hr := ih tail
    by_cases hk : (entry.1 == key) = true
    · have hv := uniform entry (by simp) hk
      cases keep <;> simp_all [List.filter, List.find?] <;> assumption
    · have hk' : (entry.1 == key) = false := by cases h : (entry.1 == key) <;> simp_all
      cases hv : (!removed.contains entry.2) <;> simp_all [List.filter, List.find?]

/-- When matching entries have a uniform removal status, pruning preserves lookup
for kept values and removes it for deleted values. This includes unique-key trees. -/
theorem tree_lookup_sound [BEq Key] (removed : List Nat) (tree : KeyTree Key)
    (key : Key) (keep : Bool)
    (uniform : ∀ entry ∈ treeEntries tree, (entry.1 == key) = true →
      (!removed.contains entry.2) = keep) :
    optionalTreeLookup key (pruneTree removed tree) =
      if keep then treeLookup key tree else none := by
  have h := lookup_filter (treeEntries tree) removed key keep uniform
  rw [← prune_tree_entries removed tree] at h
  cases hp : pruneTree removed tree <;>
    simpa [optionalTreeLookup, treeLookup, hp] using h

theorem name_lookup_sound (removed : List Nat) (tree : NameTree) (key : List UInt8)
    (keep : Bool)
    (uniform : ∀ entry ∈ treeEntries tree, (entry.1 == key) = true →
      (!removed.contains entry.2) = keep) :
    optionalTreeLookup key (pruneNameTree removed tree) =
      if keep then treeLookup key tree else none :=
  tree_lookup_sound removed tree key keep uniform

theorem number_lookup_sound (removed : List Nat) (tree : NumberTree) (key : Nat)
    (keep : Bool)
    (uniform : ∀ entry ∈ treeEntries tree, (entry.1 == key) = true →
      (!removed.contains entry.2) = keep) :
    optionalTreeLookup key (pruneNumberTree removed tree) =
      if keep then treeLookup key tree else none :=
  tree_lookup_sound removed tree key keep uniform

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

/-- Unique keys imply the uniform removal condition used by lookup soundness. -/
theorem tree_lookup_sound_of_unique [BEq Key] (removed : List Nat) (tree : KeyTree Key)
    (key : Key)
    (unique : ∀ a ∈ treeEntries tree, ∀ b ∈ treeEntries tree,
      (a.1 == key) = true → (b.1 == key) = true → a.2 = b.2) :
    ∃ keep : Bool, optionalTreeLookup key (pruneTree removed tree) =
      if keep then treeLookup key tree else none := by
  classical
  by_cases h : ∃ entry ∈ treeEntries tree, (entry.1 == key) = true
  · obtain ⟨entry, he, hk⟩ := h
    refine ⟨!removed.contains entry.2, tree_lookup_sound removed tree key _ ?_⟩
    intro other ho hother
    rw [unique other ho entry he hother hk]
  · refine ⟨false, tree_lookup_sound removed tree key false ?_⟩
    intro entry he hk
    exact False.elim (h ⟨entry, he, hk⟩)

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

/-- For unique matching keys, pruning removes precisely the value found by lookup. -/
theorem tree_lookup_pruned_of_unique [BEq Key] (removed : List Nat) (tree : KeyTree Key)
    (key : Key)
    (unique : ∀ a ∈ treeEntries tree, ∀ b ∈ treeEntries tree,
      (a.1 == key) = true → (b.1 == key) = true → a.2 = b.2) :
    optionalTreeLookup key (pruneTree removed tree) =
      (treeLookup key tree).filter (fun value => !removed.contains value) := by
  cases hf : (treeEntries tree).find? (fun entry => entry.1 == key) with
  | none =>
    obtain ⟨keep, h⟩ := tree_lookup_sound_of_unique removed tree key unique
    simpa [treeLookup, hf] using h
  | some entry =>
    have he := List.mem_of_find?_eq_some hf
    have hk := List.find?_some hf
    have uniform : ∀ other ∈ treeEntries tree, (other.1 == key) = true →
        (!removed.contains other.2) = (!removed.contains entry.2) := by
      intro other ho hother
      rw [unique other ho entry he hother hk]
    have h := tree_lookup_sound removed tree key (!removed.contains entry.2) uniform
    simpa [treeLookup, hf, Option.filter] using h

theorem name_lookup_pruned_of_unique (removed : List Nat) (tree : NameTree)
    (key : List UInt8)
    (unique : ∀ a ∈ treeEntries tree, ∀ b ∈ treeEntries tree,
      (a.1 == key) = true → (b.1 == key) = true → a.2 = b.2) :
    optionalTreeLookup key (pruneNameTree removed tree) =
      (treeLookup key tree).filter (fun value => !removed.contains value) :=
  tree_lookup_pruned_of_unique removed tree key unique

theorem number_lookup_pruned_of_unique (removed : List Nat) (tree : NumberTree)
    (key : Nat)
    (unique : ∀ a ∈ treeEntries tree, ∀ b ∈ treeEntries tree,
      (a.1 == key) = true → (b.1 == key) = true → a.2 = b.2) :
    optionalTreeLookup key (pruneNumberTree removed tree) =
      (treeLookup key tree).filter (fun value => !removed.contains value) :=
  tree_lookup_pruned_of_unique removed tree key unique

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

-- The recursive output shape records the expected fields at every node.
mutual
  def RelinkItemConsistent (parent prev next : Option Nat) :
      OutlineTree → List OutlineLinks → Prop
    | .item id _ closed children, links =>
      ∃ tail, links =
        { id := id, parent := parent, first := (children.map outlineId).head?,
          last := (children.map outlineId).getLast?, prev := prev, next := next,
          count := if closed then -(Int.ofNat (visibleChildren children))
            else Int.ofNat (visibleChildren children) } :: tail ∧
        RelinkChildrenConsistent (some id) none children tail
  def RelinkChildrenConsistent (parent prev : Option Nat) :
      List OutlineTree → List OutlineLinks → Prop
    | [], links => links = []
    | t :: ts, links =>
      ∃ first rest, links = first ++ rest ∧
        RelinkItemConsistent parent prev (ts.head?.map outlineId) t first ∧
        RelinkChildrenConsistent parent (some (outlineId t)) ts rest
end

mutual
  theorem relink_item_consistent (parent prev next : Option Nat) (t : OutlineTree) :
      RelinkItemConsistent parent prev next t (relinkItem parent prev next t) := by
    cases t with
    | item id dest closed children =>
      simp only [RelinkItemConsistent, relinkItem]
      exact ⟨_, rfl, relink_children_consistent (some id) none children⟩
  theorem relink_children_consistent (parent prev : Option Nat) (ts : List OutlineTree) :
      RelinkChildrenConsistent parent prev ts (relinkChildren parent prev ts) := by
    cases ts with
    | nil => rfl
    | cons t ts =>
      exact ⟨_, _, rfl, relink_item_consistent parent prev _ t,
        relink_children_consistent parent (some (outlineId t)) ts⟩
end

theorem relink_consistent (parent : Option Nat) (ts : List OutlineTree) :
    RelinkChildrenConsistent parent none ts (relink parent ts) :=
  relink_children_consistent parent none ts

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

/-- Each generated link records endpoints and a signed visible-child count. -/
def RelinkRecordFields (k : OutlineLinks) : Prop :=
  ∃ (children : List OutlineTree) (closed : Bool),
    k.first = (children.map outlineId).head? ∧
    k.last = (children.map outlineId).getLast? ∧
    k.count = (if closed then -(Int.ofNat (visibleChildren children))
      else Int.ofNat (visibleChildren children))

mutual
  theorem relink_item_record_fields (parent prev next : Option Nat) (t : OutlineTree)
      (k : OutlineLinks) (h : k ∈ relinkItem parent prev next t) :
      RelinkRecordFields k := by
    cases t with
    | item id dest closed children =>
      simp only [relinkItem, List.mem_cons] at h
      rcases h with rfl | h
      · exact ⟨children, closed, rfl, rfl, rfl⟩
      · exact relink_children_record_fields (some id) none children k h
  theorem relink_children_record_fields (parent prev : Option Nat) (ts : List OutlineTree)
      (k : OutlineLinks) (h : k ∈ relinkChildren parent prev ts) :
      RelinkRecordFields k := by
    cases ts with
    | nil => simp [relinkChildren] at h
    | cons t ts =>
      simp only [relinkChildren, List.mem_append] at h
      rcases h with h | h
      · exact relink_item_record_fields parent prev _ t k h
      · exact relink_children_record_fields parent (some (outlineId t)) ts k h
end

theorem relink_record_fields (parent : Option Nat) (ts : List OutlineTree)
    (k : OutlineLinks) (h : k ∈ relink parent ts) : RelinkRecordFields k :=
  relink_children_record_fields parent none ts k h

/-- Every relinked record has endpoints and the appropriate signed magnitude. -/
theorem relink_record_signed_count (parent : Option Nat) (ts : List OutlineTree)
    (k : OutlineLinks) (h : k ∈ relink parent ts) :
    ∃ (children : List OutlineTree) (closed : Bool),
      k.first = (children.map outlineId).head? ∧
      k.last = (children.map outlineId).getLast? ∧
      (closed = true → k.count ≤ 0) ∧ (closed = false → 0 ≤ k.count) ∧
      k.count.natAbs = visibleChildren children := by
  obtain ⟨children, closed, hf, hl, hc⟩ := relink_record_fields parent ts k h
  refine ⟨children, closed, hf, hl, ?_, ?_, ?_⟩
  all_goals cases closed <;> simp_all

/-- A source item together with the parent it has in the original forest. -/
inductive OutlineOccurrence : Option Nat → List OutlineTree → Option Nat → OutlineTree → Prop where
  | here {parent t ts} : OutlineOccurrence parent (t :: ts) parent t
  | child {parent id dest closed cs ts enclosing t} :
      OutlineOccurrence (some id) cs enclosing t →
      OutlineOccurrence parent (.item id dest closed cs :: ts) enclosing t
  | later {parent head tail enclosing t} :
      OutlineOccurrence parent tail enclosing t →
      OutlineOccurrence parent (head :: tail) enclosing t

mutual
  theorem relink_item_source (parent prev next : Option Nat) (t : OutlineTree)
      (k : OutlineLinks) (h : k ∈ relinkItem parent prev next t) :
      ∃ enclosing dest closed cs,
        OutlineOccurrence parent [t] enclosing (.item k.id dest closed cs) ∧
        k.parent = enclosing ∧ k.first = (cs.map outlineId).head? ∧
        k.last = (cs.map outlineId).getLast? ∧
        k.count = (if closed then -(Int.ofNat (visibleChildren cs))
          else Int.ofNat (visibleChildren cs)) := by
    cases t with
    | item id dest closed cs =>
      simp only [relinkItem, List.mem_cons] at h
      rcases h with rfl | h
      · exact ⟨parent, dest, closed, cs, .here, rfl, rfl, rfl, rfl⟩
      · obtain ⟨enclosing, dest', closed', cs', ho, hp, hf, hl, hc⟩ :=
          relink_children_source (some id) none cs k h
        exact ⟨enclosing, dest', closed', cs', .child ho, hp, hf, hl, hc⟩
  theorem relink_children_source (parent prev : Option Nat) (ts : List OutlineTree)
      (k : OutlineLinks) (h : k ∈ relinkChildren parent prev ts) :
      ∃ enclosing dest closed cs,
        OutlineOccurrence parent ts enclosing (.item k.id dest closed cs) ∧
        k.parent = enclosing ∧ k.first = (cs.map outlineId).head? ∧
        k.last = (cs.map outlineId).getLast? ∧
        k.count = (if closed then -(Int.ofNat (visibleChildren cs))
          else Int.ofNat (visibleChildren cs)) := by
    cases ts with
    | nil => simp [relinkChildren] at h
    | cons t ts =>
      simp only [relinkChildren, List.mem_append] at h
      rcases h with h | h
      · obtain ⟨enclosing, dest, closed, cs, ho, hp, hf, hl, hc⟩ :=
          relink_item_source parent prev _ t k h
        cases ho with
        | here => exact ⟨_, dest, closed, cs, .here, hp, hf, hl, hc⟩
        | child ho => exact ⟨enclosing, dest, closed, cs, .child ho, hp, hf, hl, hc⟩
        | later ho => cases ho
      · obtain ⟨enclosing, dest, closed, cs, ho, hp, hf, hl, hc⟩ :=
          relink_children_source parent (some (outlineId t)) ts k h
        exact ⟨enclosing, dest, closed, cs, .later ho, hp, hf, hl, hc⟩
end

/-- Every record is indexed by its actual source item and enclosing parent. -/
theorem relink_record_source (parent : Option Nat) (ts : List OutlineTree)
    (k : OutlineLinks) (h : k ∈ relink parent ts) :
    ∃ enclosing dest closed cs,
      OutlineOccurrence parent ts enclosing (.item k.id dest closed cs) ∧
      k.parent = enclosing ∧ k.first = (cs.map outlineId).head? ∧
      k.last = (cs.map outlineId).getLast? ∧
      (closed = true → k.count ≤ 0) ∧ (closed = false → 0 ≤ k.count) ∧
      k.count.natAbs = visibleChildren cs := by
  obtain ⟨enclosing, dest, closed, cs, ho, hp, hf, hl, hc⟩ :=
    relink_children_source parent none ts k h
  refine ⟨enclosing, dest, closed, cs, ho, hp, hf, hl, ?_, ?_, ?_⟩
  all_goals cases closed <;> simp_all

/-- Each output record has the first and last child of its source item. -/
theorem relink_first_last (parent : Option Nat) (ts : List OutlineTree)
    (k : OutlineLinks) (h : k ∈ relink parent ts) :
    ∃ enclosing dest closed cs,
      OutlineOccurrence parent ts enclosing (.item k.id dest closed cs) ∧
      k.first = (cs.map outlineId).head? ∧
      k.last = (cs.map outlineId).getLast? := by
  obtain ⟨enclosing, dest, closed, cs, occurrence, _, first, last, _⟩ :=
    relink_children_source parent none ts k h
  exact ⟨enclosing, dest, closed, cs, occurrence, first, last⟩

/-- Each output record has the signed visible-child count of its source item. -/
theorem relink_count_sign (parent : Option Nat) (ts : List OutlineTree)
    (k : OutlineLinks) (h : k ∈ relink parent ts) :
    ∃ enclosing dest closed cs,
      OutlineOccurrence parent ts enclosing (.item k.id dest closed cs) ∧
      k.count = (if closed then -(Int.ofNat (visibleChildren cs))
        else Int.ofNat (visibleChildren cs)) := by
  obtain ⟨enclosing, dest, closed, cs, occurrence, _, _, _, count⟩ :=
    relink_children_source parent none ts k h
  exact ⟨enclosing, dest, closed, cs, occurrence, count⟩

/- Relinking preserves the preorder of source identifiers. -/
mutual
  theorem relink_item_ids (parent prev next : Option Nat) (t : OutlineTree) :
      (relinkItem parent prev next t).map OutlineLinks.id = flattenOutline t := by
    cases t with
    | item id dest closed children =>
      simp [relinkItem, flattenOutline, relink_children_ids]
  theorem relink_children_ids (parent prev : Option Nat) (ts : List OutlineTree) :
      (relinkChildren parent prev ts).map OutlineLinks.id = flattenOutlines ts := by
    cases ts with
    | nil => simp [relinkChildren, flattenOutlines]
    | cons t ts =>
      simp [relinkChildren, flattenOutlines, relink_item_ids, relink_children_ids]
end

theorem relink_ids (parent : Option Nat) (ts : List OutlineTree) :
    (relink parent ts).map OutlineLinks.id = flattenOutlines ts := by
  exact relink_children_ids parent none ts

theorem relink_ids_nodup (parent : Option Nat) (ts : List OutlineTree)
    (h : (flattenOutlines ts).Nodup) :
    ((relink parent ts).map OutlineLinks.id).Nodup := by
  simpa [relink_ids] using h

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

/-- Each source occurrence produces its corresponding record. -/
theorem relink_occurrence_record (parent prev enclosing : Option Nat)
    (ts : List OutlineTree) (t : OutlineTree)
    (h : OutlineOccurrence parent ts enclosing t) :
    ∃ k ∈ relinkChildren parent prev ts,
      k.id = outlineId t ∧ k.parent = enclosing ∧
      match t with
      | .item _ _ closed cs =>
        k.first = (cs.map outlineId).head? ∧
        k.last = (cs.map outlineId).getLast? ∧
        k.count = (if closed then -(Int.ofNat (visibleChildren cs))
          else Int.ofNat (visibleChildren cs)) := by
  induction h generalizing prev with
  | @here parent t ts =>
    cases t with
    | item id dest closed cs =>
      simp only [relinkChildren, relinkItem, List.mem_append, List.mem_cons, outlineId]
      exact ⟨_, Or.inl (Or.inl rfl), rfl, rfl, rfl, rfl, rfl⟩
  | @child parent pid pd pc pcs pts enclosing t h ih =>
    obtain ⟨k, hk, hi, hp, fields⟩ := ih none
    cases t
    refine ⟨k, ?_, hi, hp, fields⟩
    simp only [relinkChildren, relinkItem, List.mem_append, List.mem_cons]
    exact Or.inl (Or.inr hk)
  | @later parent head tail enclosing t h ih =>
    obtain ⟨k, hk, hi, hp, fields⟩ := ih (some (outlineId head))
    cases t
    exact ⟨k, List.mem_append.mpr (Or.inr hk), hi, hp, fields⟩

/-- The source item's own record contains its endpoints and signed count. -/
theorem relink_source_fields (parent enclosing : Option Nat) (ts : List OutlineTree)
    (id : Nat) (dest : Option Nat) (closed : Bool) (cs : List OutlineTree)
    (h : OutlineOccurrence parent ts enclosing (.item id dest closed cs)) :
    ∃ k ∈ relink parent ts, k.id = id ∧ k.parent = enclosing ∧
      k.first = (cs.map outlineId).head? ∧ k.last = (cs.map outlineId).getLast? ∧
      k.count = (if closed then -(Int.ofNat (visibleChildren cs))
        else Int.ofNat (visibleChildren cs)) := by
  simpa [relink, outlineId] using relink_occurrence_record parent none enclosing ts
    (.item id dest closed cs) h

end NokoSpec.Plugins.Pdf

namespace NokoSpec.Plugins.Pdf

/-- Distinct source identifiers identify at most one relinked record. -/
theorem relink_record_unique (parent : Option Nat) (ts : List OutlineTree)
    (hnd : (flattenOutlines ts).Nodup) (a b : OutlineLinks)
    (ha : a ∈ relink parent ts) (hb : b ∈ relink parent ts)
    (hid : a.id = b.id) : a = b := by
  have hn := relink_ids_nodup parent ts hnd
  have unique : ∀ (records : List OutlineLinks),
      (records.map OutlineLinks.id).Nodup → ∀ a, a ∈ records → ∀ b, b ∈ records → a.id = b.id → a = b := by
   intro records
   induction records with
   | nil => simp
   | cons x xs ih =>
    intro hn a ha b hb hid
    simp only [List.map_cons, List.nodup_cons] at hn
    simp only [List.mem_cons] at ha hb
    rcases ha with rfl | ha <;> rcases hb with rfl | hb
    · rfl
    · exfalso
      apply hn.1
      apply List.mem_map.mpr
      exact ⟨b, hb, hid.symm⟩
    · exfalso
      apply hn.1
      apply List.mem_map.mpr
      exact ⟨a, ha, hid⟩
    · exact ih hn.2 a ha b hb hid
  exact unique _ hn a ha b hb hid

end NokoSpec.Plugins.Pdf
namespace NokoSpec.Plugins.Pdf
private theorem nat_fold_bounds (xs : List Nat) (a b : Nat) (hab : a ≤ b) :
    let r := xs.foldl (fun (l,u) k =>
      (if compare k l == .lt then k else l, if compare k u == .gt then k else u)) (a,b)
    r.1 ≤ a ∧ b ≤ r.2 ∧ ∀ k ∈ xs, r.1 ≤ k ∧ k ≤ r.2 := by
  induction xs generalizing a b with
  | nil => simp
  | cons x xs ih =>
    simp only [List.foldl_cons]
    have ha : (if compare x a == .lt then x else a) = min x a := by
      simp only [beq_iff_eq, Nat.compare_eq_lt]
      split <;> omega
    have hb : (if compare x b == .gt then x else b) = max x b := by
      simp only [beq_iff_eq, Nat.compare_eq_gt]
      split <;> omega
    rw [ha, hb]
    have h := ih (min x a) (max x b) (by omega)
    simp only [List.mem_cons]
    refine ⟨?_, ?_, ?_⟩
    · exact Nat.le_trans h.1 (Nat.min_le_right _ _)
    · exact Nat.le_trans (Nat.le_max_right _ _) h.2.1
    · intro k hk
      rcases hk with rfl | hk
      · exact ⟨Nat.le_trans h.1 (Nat.min_le_left _ _), Nat.le_trans (Nat.le_max_left _ _) h.2.1⟩
      · exact h.2.2 k hk

theorem number_limits_ordered (keys : List Nat) (lo hi : Nat)
    (h : keyBounds keys = some (lo, hi)) :
    lo ∈ keys ∧ hi ∈ keys ∧ ∀ k ∈ keys, lo ≤ k ∧ k ≤ hi := by
  have hm := keyBounds_members keys lo hi h
  refine ⟨hm.1, hm.2, ?_⟩
  cases keys with
  | nil => simp [keyBounds] at h
  | cons x xs =>
    simp only [keyBounds, Option.some.injEq] at h
    have hb := nat_fold_bounds xs x x (Nat.le_refl x)
    rw [h] at hb
    intro k hk
    simp only [List.mem_cons] at hk
    rcases hk with rfl | hk
    · exact ⟨hb.1, hb.2.1⟩
    · exact hb.2.2 k hk
end NokoSpec.Plugins.Pdf
namespace NokoSpec.Plugins.Pdf
theorem number_node_limits_ordered (tree : NumberTree) (lo hi : Nat)
    (h : (match recomputeLimits false tree with
      | .leaf limits _ => limits
      | .branch limits _ => limits) = some (lo, hi)) :
    lo ∈ treeKeys tree ∧ hi ∈ treeKeys tree ∧
      ∀ k ∈ treeKeys tree, lo ≤ k ∧ k ≤ hi := by
  apply number_limits_ordered
  cases tree <;> simpa [recomputeLimits] using h
end NokoSpec.Plugins.Pdf
