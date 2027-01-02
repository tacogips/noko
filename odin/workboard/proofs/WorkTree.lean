-- Proof for the readiness decision of `odin/workboard/dependency.odin`.
-- A task is ready when every prerequisite reachable by one or more explicit
-- edges is Done. Done prerequisites are traversed, not skipped.
--   1. The bounded frontier walk (every walk of length 1 to n) agrees with
--      plain reachability once n covers the longest path. For a finite graph
--      with a strictly decreasing rank below V this holds for n = V, which is
--      the vertex bound used by the production walk. Every path of length k
--      costs k rank steps, so no simple path is longer than the rank.
--   2. A visited set that is closed under the edges and holds only Done
--      vertices besides the start decides readiness exactly. This is the
--      invariant of the seen table of the production walk.
--   3. Executable examples run a visited-set walk on the empty graph and on a
--      Done bridge.
-- Out of scope: the existence of a rank for every acyclic graph (production
-- rejects cycles in `deps_ok`), Odin compilation, storage, authorization and
-- signatures. Those are checked separately. No holes, no new axioms.

namespace WorkTree

abbrev Edges := List (Nat × Nat)

/-- A walk of exactly `k` edges from `a` to `b`. -/
inductive Walk (E : Edges) : Nat → Nat → Nat → Prop
  | nil (a : Nat) : Walk E 0 a a
  | cons {a b c k : Nat} : (a, b) ∈ E → Walk E k b c → Walk E (k + 1) a c

/-- `b` is a prerequisite of `a` through one or more edges. -/
abbrev Reach (E : Edges) (a b : Nat) : Prop := ∃ k, 1 ≤ k ∧ Walk E k a b

/-- Ready: every reachable prerequisite is Done. -/
abbrev Ready (E : Edges) (done : Nat → Bool) (x : Nat) : Prop :=
  ∀ b, Reach E x b → done b = true

/-- The frontier walk: every vertex at walk length 1 to `n` is Done. -/
abbrev ReadyN (E : Edges) (done : Nat → Bool) (n x : Nat) : Prop :=
  ∀ k, 1 ≤ k → k ≤ n → ∀ b, Walk E k x b → done b = true

/-! ## 1. The vertex bound -/

theorem walk_rank (E : Edges) (rank : Nat → Nat)
    (hr : ∀ a b, (a, b) ∈ E → rank b < rank a) {k a b : Nat} (hw : Walk E k a b) :
    rank b + k ≤ rank a := by
  induction hw with
  | nil => omega
  | cons hm _ ih =>
    have h := hr _ _ hm
    omega

theorem ready_of_readyN (E : Edges) (done : Nat → Bool) (n x : Nat) (h : Ready E done x) :
    ReadyN E done n x := by
  intro k hk _ b hw
  exact h b ⟨k, hk, hw⟩

theorem readyN_iff (E : Edges) (rank : Nat → Nat)
    (hr : ∀ a b, (a, b) ∈ E → rank b < rank a) (done : Nat → Bool) (x n : Nat)
    (hn : rank x ≤ n) : ReadyN E done n x ↔ Ready E done x := by
  constructor
  · intro h b hb
    obtain ⟨k, hk, hw⟩ := hb
    have hbound := walk_rank E rank hr hw
    have hkn : k ≤ n := by omega
    exact h k hk hkn b hw
  · intro h
    exact ready_of_readyN E done n x h

/-- With every rank below the vertex count `V`, the walk bound `V` is enough. -/
theorem vertex_bound (E : Edges) (rank : Nat → Nat)
    (hr : ∀ a b, (a, b) ∈ E → rank b < rank a) (done : Nat → Bool) (x V : Nat)
    (hx : rank x < V) : ReadyN E done V x ↔ Ready E done x :=
  readyN_iff E rank hr done x V (Nat.le_of_lt hx)

/-- An open prerequisite anywhere on a path blocks, also behind a Done bridge. -/
theorem open_blocks (E : Edges) (done : Nat → Bool) (x b : Nat) (hb : Reach E x b)
    (hd : done b = false) : ¬ Ready E done x := by
  intro h
  have := h b hb
  rw [hd] at this
  simp at this

/-! ## 2. The visited set -/

abbrev Closed (E : Edges) (V : Nat → Prop) : Prop :=
  ∀ a b, V a → (a, b) ∈ E → V b

theorem walk_closed (E : Edges) (V : Nat → Prop) (hc : Closed E V) {k a b : Nat}
    (hw : Walk E k a b) : V a → V b := by
  induction hw with
  | nil => intro h; exact h
  | cons hm _ ih =>
    intro h
    exact ih (hc _ _ h hm)

/-- A closed visited set holding the start and only Done vertices besides it
decides readiness, when the start does not reach itself. -/
theorem closed_sound (E : Edges) (done : Nat → Bool) (V : Nat → Prop) (x : Nat)
    (hc : Closed E V) (hx : V x) (hd : ∀ b, V b → b ≠ x → done b = true)
    (hacyclic : ¬ Reach E x x) : Ready E done x := by
  intro b hb
  obtain ⟨k, hk, hw⟩ := hb
  have hv : V b := walk_closed E V hc hw hx
  by_cases hbx : b = x
  · subst hbx
    exact absurd ⟨k, hk, hw⟩ hacyclic
  · exact hd b hv hbx

theorem walk_snoc (E : Edges) {k a b : Nat} (hw : Walk E k a b) :
    ∀ c, (b, c) ∈ E → Walk E (k + 1) a c := by
  induction hw with
  | nil =>
    intro c hm
    exact Walk.cons hm (Walk.nil c)
  | cons hm' _ ih =>
    intro c hc
    exact Walk.cons hm' (ih c hc)

/-- The start together with everything it reaches is closed. -/
theorem reach_closed (E : Edges) (x : Nat) :
    Closed E (fun b => b = x ∨ Reach E x b) := by
  intro a b ha hm
  have ha' : a = x ∨ Reach E x a := ha
  show b = x ∨ Reach E x b
  rcases ha' with hax | ⟨k, hk, hw⟩
  · subst hax
    exact Or.inr ⟨1, Nat.le_refl 1, Walk.cons hm (Walk.nil b)⟩
  · exact Or.inr ⟨k + 1, Nat.le_add_left 1 k, walk_snoc E hw b hm⟩

/-- When ready, that closure holds only Done vertices besides the start. -/
theorem closed_complete (E : Edges) (done : Nat → Bool) (x : Nat) (h : Ready E done x) :
    ∀ b, (b = x ∨ Reach E x b) → b ≠ x → done b = true := by
  intro b hb hne
  rcases hb with hbx | hr
  · exact absurd hbx hne
  · exact h b hr

/-! ## 3. Executable examples of a visited-set walk -/

def layerL : List Nat → Edges → List Nat
  | _, [] => []
  | xs, (a, b) :: rest => if xs.contains a then b :: layerL xs rest else layerL xs rest

def walkL (done : Nat → Bool) : Nat → Edges → List Nat → List Nat → Bool
  | 0, _, _, _ => true
  | n + 1, E, fr, vis =>
    let nx := (layerL fr E).filter (fun y => !(vis.contains y))
    nx.all done && walkL done n E nx (vis ++ nx)

-- No prerequisites: ready for any status table.
example : walkL (fun _ => false) 3 [] [1] [1] = true := by decide
-- Done bridge 1 -> 2 -> 3 with 2 Done and 3 open: blocked through the bridge.
example : walkL (fun x => x == 2) 4 [(1, 2), (2, 3)] [1] [1] = false := by decide
-- The same chain with everything Done is ready.
example : walkL (fun _ => true) 4 [(1, 2), (2, 3)] [1] [1] = true := by decide
-- A shared prerequisite reached by two paths is visited once.
example : walkL (fun x => x != 4) 4 [(1, 2), (1, 3), (2, 4), (3, 4)] [1] [1] = false := by decide

-- The same cases as statements about reachability.
example (done : Nat → Bool) (x : Nat) : Ready [] done x := by
  intro b hb
  obtain ⟨k, hk, hw⟩ := hb
  cases hw with
  | nil => omega
  | cons hm _ => simp at hm

example : ¬ Ready [(1, 2), (2, 3)] (fun x => decide (x = 2)) 1 := by
  intro h
  have e12 : ((1 : Nat), (2 : Nat)) ∈ ([(1, 2), (2, 3)] : List (Nat × Nat)) := by decide
  have e23 : ((2 : Nat), (3 : Nat)) ∈ ([(1, 2), (2, 3)] : List (Nat × Nat)) := by decide
  have w1 : Walk ([(1, 2), (2, 3)] : List (Nat × Nat)) (0 + 1) (2 : Nat) (3 : Nat) :=
    Walk.cons (a := 2) (b := 3) (c := 3) (k := 0) e23 (Walk.nil (3 : Nat))
  have w2 : Walk ([(1, 2), (2, 3)] : List (Nat × Nat)) ((0 + 1) + 1) (1 : Nat) (3 : Nat) :=
    Walk.cons (a := 1) (b := 2) (c := 3) (k := 0 + 1) e12 w1
  have := h 3 ⟨(0 + 1) + 1, by decide, w2⟩
  simp at this

example : Ready [(1, 2), (2, 3)] (fun _ => true) 1 := by
  intro b _
  rfl

end WorkTree
