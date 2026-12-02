import NokoSpec

namespace Oracle.Groups.ServicesPlatform
open NokoSpec.Services.TaskKnowledgeModel

def succs (edges : List Edge) (s : List Nat) : List Nat :=
  edges.filterMap (fun e => if s.contains e.parent then some e.child else none)

def grow (edges : List Edge) (s : List Nat) : List Nat :=
  s ++ (succs edges s).filter (fun x => !s.contains x)

def frontier (edges : List Edge) : Nat → List Nat → List Nat
  | 0, s => s
  | n + 1, s => frontier edges n (grow edges s)

/-- Every productive iteration adds a previously unseen source or edge child;
    consequently at most edges.length + 1 iterations can be productive. -/
def frontierFast (edges : List Edge) : Nat → List Nat → List Nat
  | 0, s => s
  | n + 1, s =>
    let t := grow edges s
    if t.all (s.contains ·) then s else frontierFast edges n t

theorem reachable_refl (edges : List Edge) (n s : Nat) :
    reachable edges n s s = true := by
  cases n <;> simp [reachable]

theorem reachable_mono (edges : List Edge) (n s d : Nat)
    (h : reachable edges n s d = true) : reachable edges (n + 1) s d = true := by
  induction n generalizing s with
  | zero =>
    simp [reachable] at h
    subst d
    simp [reachable]
  | succ n ih =>
    simp only [reachable] at h ⊢
    split at h
    · rename_i he
      simp only [beq_iff_eq] at he
      subst d
      simp
    · rename_i he
      simp only [he, Bool.false_eq_true, ↓reduceIte]
      simp only [List.any_eq_true, Bool.and_eq_true, beq_iff_eq] at h ⊢
      obtain ⟨e, he_mem, he_parent, he_reach⟩ := h
      exact ⟨e, he_mem, he_parent, (by simpa [reachable] using ih e.child he_reach)⟩

theorem mem_grow (edges : List Edge) (s : List Nat) (x : Nat) :
    x ∈ grow edges s ↔ x ∈ s ∨ ∃ e ∈ edges, e.parent ∈ s ∧ e.child = x := by
  simp only [grow, List.mem_append, List.mem_filter, succs, List.mem_filterMap]
  by_cases hx : x ∈ s
  · simp [hx]
  · simp only [hx, false_or]
    constructor
    · rintro ⟨⟨e, he, h⟩, _⟩
      split at h
      · rename_i hp
        simp only [Option.some.injEq] at h
        exact ⟨e, he, by simpa using hp, h⟩
      · simp at h
    · rintro ⟨e, he, hp, hc⟩
      refine ⟨⟨e, he, ?_⟩, ?_⟩
      · simp [hp, hc]
      · simp [hx]

theorem mem_frontier (edges : List Edge) (n : Nat) (s : List Nat) (x : Nat) :
    x ∈ frontier edges n s ↔ ∃ y ∈ s, reachable edges n y x = true := by
  induction n generalizing s with
  | zero =>
    simp only [frontier, reachable, beq_iff_eq]
    constructor
    · intro h; exact ⟨x, h, rfl⟩
    · rintro ⟨y, hy, he⟩; subst y; exact hy
  | succ n ih =>
    simp only [frontier, ih, mem_grow]
    constructor
    · rintro ⟨y, hy | ⟨e, he, hp, hc⟩, hr⟩
      · exact ⟨y, hy, reachable_mono edges n y x hr⟩
      · subst y
        refine ⟨e.parent, hp, ?_⟩
        simp only [reachable]
        split
        · rfl
        · simp only [List.any_eq_true, Bool.and_eq_true, beq_iff_eq]
          exact ⟨e, he, rfl, hr⟩
    · rintro ⟨y, hy, hr⟩
      simp only [reachable] at hr
      split at hr
      · rename_i h
        simp only [beq_iff_eq] at h
        subst x
        exact ⟨y, Or.inl hy, reachable_refl edges n y⟩
      · simp only [List.any_eq_true, Bool.and_eq_true, beq_iff_eq] at hr
        obtain ⟨e, he, hp, hr⟩ := hr
        subst y
        exact ⟨e.child, Or.inr ⟨e, he, hy, rfl⟩, hr⟩

theorem grow_congr (edges : List Edge) (s t : List Nat)
    (h : ∀ x, x ∈ s ↔ x ∈ t) : ∀ x, x ∈ grow edges s ↔ x ∈ grow edges t := by
  intro x
  simp only [mem_grow]
  constructor <;> rintro (hx | ⟨e, he, hp, hc⟩)
  · exact Or.inl ((h x).mp hx)
  · exact Or.inr ⟨e, he, (h e.parent).mp hp, hc⟩
  · exact Or.inl ((h x).mpr hx)
  · exact Or.inr ⟨e, he, (h e.parent).mpr hp, hc⟩

theorem frontier_fixed (edges : List Edge) (s : List Nat)
    (h : ∀ x, x ∈ grow edges s → x ∈ s) :
    ∀ n x, x ∈ frontier edges n s ↔ x ∈ s := by
  intro n
  induction n generalizing s with
  | zero => intro x; rfl
  | succ n ih =>
    have hs : ∀ x, x ∈ grow edges s ↔ x ∈ s := by
      intro x
      exact ⟨h x, fun hx => (mem_grow edges s x).2 (Or.inl hx)⟩
    intro x
    simp only [frontier]
    have ht : ∀ x, x ∈ grow edges (grow edges s) → x ∈ grow edges s := by
      intro y hy
      exact (hs y).2 (h y ((grow_congr edges (grow edges s) s hs y).1 hy))
    exact (ih (grow edges s) ht x).trans (hs x)

theorem mem_frontierFast (edges : List Edge) (n : Nat) (s : List Nat) (x : Nat) :
    x ∈ frontierFast edges n s ↔ x ∈ frontier edges n s := by
  induction n generalizing s with
  | zero => rfl
  | succ n ih =>
    simp only [frontierFast, frontier]
    split
    · rename_i h
      have hf : ∀ y, y ∈ grow edges s → y ∈ s := by
        intro y hy
        have := (List.all_eq_true.mp h) y hy
        simpa using this
      exact (frontier_fixed edges s hf (n + 1) x).symm
    · exact ih (grow edges s)

def evalReachable (edges : List Edge) (fuel src dst : Nat) : Bool :=
  (frontierFast edges fuel [src]).contains dst

theorem evalReachable_eq (edges : List Edge) (fuel src dst : Nat) :
    evalReachable edges fuel src dst = reachable edges fuel src dst := by
  apply Bool.eq_iff_iff.mpr
  simp only [evalReachable, List.contains_iff_mem, mem_frontierFast, mem_frontier,
    List.mem_singleton]
  constructor
  · rintro ⟨y, rfl, h⟩; exact h
  · intro h; exact ⟨src, rfl, h⟩

/-- Insertion parameterized by a reachability evaluator, so its agreement
    proof can be reused once that evaluator has been proved correct. -/
def evalAddWorkEdge (reach : List Edge → Nat → Nat → Nat → Bool)
    (edges : List Edge) (parent child : Nat) : Option (List Edge) :=
  if parent == child then none
  else if edges.contains { parent := parent, child := child } then some edges
  else if reach edges edges.length child parent then none
  else if parentCount edges child ≥ maxLocations then none
  else some ({ parent := parent, child := child } :: edges)

theorem evalAddWorkEdge_eq (reach : List Edge → Nat → Nat → Nat → Bool)
    (h : ∀ edges fuel src dst, reach edges fuel src dst = reachable edges fuel src dst)
    (edges : List Edge) (parent child : Nat) :
    evalAddWorkEdge reach edges parent child = addWorkEdge edges parent child := by
  simp [evalAddWorkEdge, addWorkEdge, h]

theorem evalAddWorkEdge_fast_eq (edges : List Edge) (parent child : Nat) :
    evalAddWorkEdge evalReachable edges parent child = addWorkEdge edges parent child :=
  evalAddWorkEdge_eq evalReachable evalReachable_eq edges parent child

end Oracle.Groups.ServicesPlatform
