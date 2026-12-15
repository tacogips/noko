-- Formal contract and algorithm proofs for `noko workflow inspect`
-- (`odin/flowgraph/design.md`).
--
-- Scope:
--   1. Directed finite positive-length walks and Floyd-Warshall transitive
--      closure (base seeding without identity, inductive pivot equivalence via
--      first/last pivot splitting and walk concatenation).
--   2. Pivot row/column invariance and exact equivalence between the sequential
--      row-major in-place cell sweep and the pure out-of-place pivot recurrence.
--   3. Report predicates at k = n: cyclic iff positive-length return walk
--      (incoming/outgoing cycle tails are never cyclic; disconnected cycles and
--      self-loops are detected; parallel edges preserve reachability),
--      unreachable iff i != entry and no positive-length walk from entry
--      (isolated entry is reachable and acyclic), sorted/nodup report lists,
--      and exact length bounds (unreachable <= n - 1, cyclic <= n).
--   4. Pure 3-phase analyzer state machine (`empty`, `running`, `done`):
--      guard soundness, out-of-phase refusal preserving state, termination in
--      exactly n pivots, and soundness/completeness of `analyzerReport`.
--   5. CLI route and exit-code partition, ID grammar JSON-safety, and the exact
--      rendered JSON line byte bound (proving worst-case valid output is 33,604
--      bytes, exceeding 32 KiB and fitting strictly within 36 KiB).
--
-- Out of scope: Odin compilation, memory safety, native UTF-8/JSON parsing,
-- and macOS POSIX I/O. No `sorry`, no admits, no `native_decide`, no extra axioms.

namespace Flowgraph

set_option linter.unusedSimpArgs false

/-! ## Bounds and constants -/

def MAX_STEPS : Nat := 128
def MAX_TRANSITIONS : Nat := 1024
def MAX_ID_BYTES : Nat := 128
def MAX_INPUT_BYTES : Nat := 1048576
def MAX_DEPTH : Nat := 64
def MAX_OUTPUT_BYTES : Nat := 36864
def WORST_OUTPUT_BYTES : Nat := 33604

/-! ## Directed graphs and positive-length walks -/

abbrev Edge := Nat × Nat
abbrev Matrix := Nat → Nat → Bool

/-- Decidable edge membership in an authored local transition list. -/
def hasEdge (edges : List Edge) (u v : Nat) : Bool :=
  edges.any (fun e => decide (e.1 = u ∧ e.2 = v))

theorem hasEdge_true_iff (edges : List Edge) (u v : Nat) :
    hasEdge edges u v = true ↔ (u, v) ∈ edges := by
  unfold hasEdge
  rw [List.any_eq_true]
  constructor
  · rintro ⟨⟨a, b⟩, hmem, hdec⟩
    simp only [decide_eq_true_eq] at hdec
    rcases hdec with ⟨rfl, rfl⟩
    exact hmem
  · intro hmem
    exact ⟨(u, v), hmem, by simp⟩

/-- All edge endpoints lie strictly below `n`. -/
def ValidEdges (n : Nat) (edges : List Edge) : Prop :=
  ∀ e ∈ edges, e.1 < n ∧ e.2 < n

/-- A positive-length directed walk from `u` to `v` with internal vertices `mid`.
    When `mid = []`, this is a single edge `(u, v) ∈ edges` (length 1). -/
def WalkEdges (edges : List Edge) : Nat → List Nat → Nat → Prop
  | u, [], v => (u, v) ∈ edges
  | u, w :: ws, v => (u, w) ∈ edges ∧ WalkEdges edges w ws v

/-- Positive-length walk from `u` to `v` whose internal vertices are all `< k`. -/
def HasBoundedWalk (edges : List Edge) (k u v : Nat) : Prop :=
  ∃ mid : List Nat, WalkEdges edges u mid v ∧ ∀ w ∈ mid, w < k

/-- Unrestricted positive-length walk from `u` to `v`. -/
def HasWalk (edges : List Edge) (u v : Nat) : Prop :=
  ∃ mid : List Nat, WalkEdges edges u mid v

theorem walkEdges_concat {edges : List Edge} {u w v : Nat} {p q : List Nat}
    (hp : WalkEdges edges u p w) (hq : WalkEdges edges w q v) :
    WalkEdges edges u (p ++ w :: q) v := by
  induction p generalizing u with
  | nil =>
    exact ⟨hp, hq⟩
  | cons x xs ih =>
    exact ⟨hp.1, ih hp.2⟩

theorem walkEdges_split {edges : List Edge} {u w v : Nat} {p q : List Nat}
    (h : WalkEdges edges u (p ++ w :: q) v) :
    WalkEdges edges u p w ∧ WalkEdges edges w q v := by
  induction p generalizing u with
  | nil =>
    exact h
  | cons x xs ih =>
    have hsplit := ih h.2
    exact ⟨⟨h.1, hsplit.1⟩, hsplit.2⟩

theorem list_split_first {xs : List Nat} {k : Nat} (h : k ∈ xs) :
    ∃ p r, xs = p ++ k :: r ∧ k ∉ p := by
  induction xs with
  | nil => cases h
  | cons x xs ih =>
    by_cases hxk : x = k
    · subst hxk
      exact ⟨[], xs, rfl, by simp⟩
    · have hmem : k ∈ xs := by
        cases h with
        | head => exact absurd rfl hxk
        | tail _ hm => exact hm
      rcases ih hmem with ⟨p, r, rfl, hnp⟩
      refine ⟨x :: p, r, rfl, ?_⟩
      intro hm
      cases hm with
      | head => exact hxk rfl
      | tail _ hp => exact hnp hp

theorem list_split_last {xs : List Nat} {k : Nat} (h : k ∈ xs) :
    ∃ l q, xs = l ++ k :: q ∧ k ∉ q := by
  induction xs with
  | nil => cases h
  | cons x xs ih =>
    by_cases hmem : k ∈ xs
    · rcases ih hmem with ⟨l, q, rfl, hnq⟩
      exact ⟨x :: l, q, rfl, hnq⟩
    · have hxk : x = k := by
        cases h with
        | head => rfl
        | tail _ hm => exact absurd hm hmem
      subst hxk
      exact ⟨[], xs, rfl, hmem⟩

theorem walkEdges_internal_lt {edges : List Edge} {n u v : Nat} {mid : List Nat}
    (hvalid : ValidEdges n edges) (hw : WalkEdges edges u mid v) :
    ∀ w ∈ mid, w < n := by
  induction mid generalizing u with
  | nil =>
    intro w hm
    cases hm
  | cons x xs ih =>
    intro w hm
    cases hm with
    | head => exact (hvalid (u, x) hw.1).2
    | tail _ hxs => exact ih hw.2 w hxs

theorem hasBoundedWalk_zero_iff (edges : List Edge) (u v : Nat) :
    HasBoundedWalk edges 0 u v ↔ (u, v) ∈ edges := by
  constructor
  · rintro ⟨mid, hw, hlt⟩
    cases mid with
    | nil => exact hw
    | cons w _ =>
      have h0 : w < 0 := hlt w (List.Mem.head _)
      exact absurd h0 (Nat.not_lt_zero w)
  · intro he
    exact ⟨[], he, fun _ h => by cases h⟩

theorem hasBoundedWalk_succ_iff (edges : List Edge) (k u v : Nat) :
    HasBoundedWalk edges (k + 1) u v ↔
      HasBoundedWalk edges k u v ∨
        (HasBoundedWalk edges k u k ∧ HasBoundedWalk edges k k v) := by
  constructor
  · rintro ⟨mid, hw, hlt⟩
    by_cases hk : k ∈ mid
    · right
      rcases list_split_first hk with ⟨p, r, hpr, hnp⟩
      rcases list_split_last hk with ⟨l, q, hlq, hnq⟩
      have hw1 : WalkEdges edges u p k := (walkEdges_split (hpr ▸ hw)).1
      have hw2 : WalkEdges edges k q v := (walkEdges_split (hlq ▸ hw)).2
      have hplt : ∀ w ∈ p, w < k := by
        intro w hwp
        have hwmid : w ∈ mid := by
          rw [hpr]
          exact List.mem_append_left _ hwp
        have hle : w ≤ k := Nat.le_of_lt_succ (hlt w hwmid)
        have hne : w ≠ k := fun h => hnp (h ▸ hwp)
        exact Nat.lt_of_le_of_ne hle hne
      have hqlt : ∀ w ∈ q, w < k := by
        intro w hwq
        have hwmid : w ∈ mid := by
          rw [hlq]
          exact List.mem_append_right _ (List.Mem.tail _ hwq)
        have hle : w ≤ k := Nat.le_of_lt_succ (hlt w hwmid)
        have hne : w ≠ k := fun h => hnq (h ▸ hwq)
        exact Nat.lt_of_le_of_ne hle hne
      exact ⟨⟨p, hw1, hplt⟩, ⟨q, hw2, hqlt⟩⟩
    · left
      refine ⟨mid, hw, ?_⟩
      intro w hwm
      have hle : w ≤ k := Nat.le_of_lt_succ (hlt w hwm)
      have hne : w ≠ k := fun h => hk (h ▸ hwm)
      exact Nat.lt_of_le_of_ne hle hne
  · rintro (⟨mid, hw, hlt⟩ | ⟨⟨p, hp, hplt⟩, ⟨q, hq, hqlt⟩⟩)
    · exact ⟨mid, hw, fun w hm => Nat.lt_succ_of_lt (hlt w hm)⟩
    · refine ⟨p ++ k :: q, walkEdges_concat hp hq, ?_⟩
      intro w hm
      cases List.mem_append.mp hm with
      | inl hwp => exact Nat.lt_succ_of_lt (hplt w hwp)
      | inr hwkq =>
        cases hwkq with
        | head => exact Nat.lt_succ_self k
        | tail _ hwq => exact Nat.lt_succ_of_lt (hqlt w hwq)

theorem hasBoundedWalk_n_iff_hasWalk {edges : List Edge} {n u v : Nat}
    (hvalid : ValidEdges n edges) :
    HasBoundedWalk edges n u v ↔ HasWalk edges u v := by
  constructor
  · rintro ⟨mid, hw, _⟩
    exact ⟨mid, hw⟩
  · rintro ⟨mid, hw⟩
    exact ⟨mid, hw, walkEdges_internal_lt hvalid hw⟩

/-! ## Pure Floyd-Warshall recurrence and walk equivalence -/

/-- Seed matrix directly from local edges; never seeds identity. -/
def seedMatrix (edges : List Edge) : Matrix :=
  fun i j => hasEdge edges i j

/-- Pure out-of-place Warshall pivot step at vertex `k`. -/
def warshallStep (R : Matrix) (k : Nat) : Matrix :=
  fun i j => R i j || (R i k && R k j)

/-- Pure Warshall matrix after `k` pivots (`0, 1, ..., k - 1`). -/
def warshall (edges : List Edge) : Nat → Matrix
  | 0 => seedMatrix edges
  | k + 1 => warshallStep (warshall edges k) k

theorem warshall_base_iff (edges : List Edge) (i j : Nat) :
    warshall edges 0 i j = true ↔ (i, j) ∈ edges :=
  hasEdge_true_iff edges i j

theorem warshall_iff_boundedWalk (edges : List Edge) (k : Nat) :
    ∀ i j, warshall edges k i j = true ↔ HasBoundedWalk edges k i j := by
  induction k with
  | zero =>
    intro i j
    rw [warshall_base_iff, hasBoundedWalk_zero_iff]
  | succ k ih =>
    intro i j
    simp only [warshall, warshallStep, Bool.or_eq_true, Bool.and_eq_true]
    rw [ih i j, ih i k, ih k j, ← hasBoundedWalk_succ_iff]

theorem warshall_n_iff_hasWalk {edges : List Edge} {n : Nat}
    (hvalid : ValidEdges n edges) (i j : Nat) :
    warshall edges n i j = true ↔ HasWalk edges i j := by
  rw [warshall_iff_boundedWalk, hasBoundedWalk_n_iff_hasWalk hvalid]

/-- Adding a parallel duplicate of an existing edge preserves reachability. -/
theorem parallel_edge_preserves_warshall (edges : List Edge) (e : Edge) (he : e ∈ edges)
    (k i j : Nat) :
    warshall (e :: edges) k i j = warshall edges k i j := by
  have hseed : ∀ a b, seedMatrix (e :: edges) a b = seedMatrix edges a b := by
    intro a b
    unfold seedMatrix
    apply Bool.eq_iff_iff.mpr
    rw [hasEdge_true_iff, hasEdge_true_iff]
    constructor
    · intro hm
      cases hm with
      | head => exact he
      | tail _ h => exact h
    · intro hm
      exact List.Mem.tail _ hm
  induction k generalizing i j with
  | zero => exact hseed i j
  | succ k ih =>
    simp only [warshall, warshallStep, ih i j, ih i k, ih k j]

/-! ## Pivot row/column invariance and in-place row-major sweep equivalence -/

theorem warshallStep_pivot_row (R : Matrix) (k j : Nat) :
    warshallStep R k k j = R k j := by
  unfold warshallStep
  cases R k j <;> cases R k k <;> rfl

theorem warshallStep_pivot_col (R : Matrix) (k i : Nat) :
    warshallStep R k i k = R i k := by
  unfold warshallStep
  cases R i k <;> cases R k k <;> rfl

/-- Single in-place cell write `R[i, j] = R[i, j] || (R[i, k] && R[k, j])`. -/
def updateCell (R : Matrix) (k i j : Nat) : Matrix :=
  fun a b => if a = i ∧ b = j then R i j || (R i k && R k j) else R a b

theorem updateCell_pivot_row (R : Matrix) (k i j b : Nat) :
    updateCell R k i j k b = R k b := by
  unfold updateCell
  by_cases h : k = i ∧ b = j
  · rcases h with ⟨rfl, rfl⟩
    simp only [and_self, ↓reduceIte]
    cases R k b <;> cases R k k <;> rfl
  · simp [h]

theorem updateCell_pivot_col (R : Matrix) (k i j a : Nat) :
    updateCell R k i j a k = R a k := by
  unfold updateCell
  by_cases h : a = i ∧ k = j
  · rcases h with ⟨rfl, rfl⟩
    simp only [and_self, ↓reduceIte]
    cases R a k <;> cases R k k <;> rfl
  · simp [h]

/-- Sequential in-place update of row `i`, columns `0, 1, ..., m - 1`. -/
def sweepRow (R : Matrix) (k i : Nat) : Nat → Matrix
  | 0 => R
  | m + 1 => updateCell (sweepRow R k i m) k i m

theorem sweepRow_pivot_row (R : Matrix) (k i m b : Nat) :
    sweepRow R k i m k b = R k b := by
  induction m with
  | zero => rfl
  | succ m ih =>
    simp only [sweepRow]
    rw [updateCell_pivot_row, ih]

theorem sweepRow_pivot_col (R : Matrix) (k i m a : Nat) :
    sweepRow R k i m a k = R a k := by
  induction m with
  | zero => rfl
  | succ m ih =>
    simp only [sweepRow]
    rw [updateCell_pivot_col, ih]

theorem sweepRow_spec (R : Matrix) (k i m a b : Nat) :
    sweepRow R k i m a b =
      if a = i ∧ b < m then warshallStep R k a b else R a b := by
  induction m with
  | zero =>
    simp [sweepRow]
  | succ m ih =>
    simp only [sweepRow, updateCell]
    by_cases h : a = i ∧ b = m
    · rcases h with ⟨rfl, rfl⟩
      have hlt : b < b + 1 := Nat.lt_succ_self b
      have hnotlt : ¬ b < b := Nat.lt_irrefl b
      simp only [and_self, ↓reduceIte, hlt]
      rw [ih, sweepRow_pivot_col, sweepRow_pivot_row]
      simp [hnotlt, warshallStep]
    · simp only [h, ↓reduceIte]
      rw [ih]
      by_cases hai : a = i
      · subst hai
        have hne : b ≠ m := fun hb => h ⟨rfl, hb⟩
        by_cases hbm : b < m
        · have hbm' : b < m + 1 := Nat.lt_succ_of_lt hbm
          simp [hbm, hbm']
        · have hbm' : ¬ b < m + 1 := by
            intro hlt
            exact hbm (Nat.lt_of_le_of_ne (Nat.le_of_lt_succ hlt) hne)
          simp [hbm, hbm']
      · simp [hai]

/-- Sequential row-major in-place sweep over rows `0 ..< m`, cols `0 ..< n`. -/
def sweepMatrix (R : Matrix) (k : Nat) : Nat → Nat → Matrix
  | 0, _ => R
  | m + 1, n => sweepRow (sweepMatrix R k m n) k m n

theorem sweepMatrix_pivot_row (R : Matrix) (k m n b : Nat) :
    sweepMatrix R k m n k b = R k b := by
  induction m with
  | zero => rfl
  | succ m ih =>
    simp only [sweepMatrix]
    rw [sweepRow_pivot_row, ih]

theorem sweepMatrix_pivot_col (R : Matrix) (k m n a : Nat) :
    sweepMatrix R k m n a k = R a k := by
  induction m with
  | zero => rfl
  | succ m ih =>
    simp only [sweepMatrix]
    rw [sweepRow_pivot_col, ih]

theorem sweepMatrix_spec (R : Matrix) (k m n a b : Nat) :
    sweepMatrix R k m n a b =
      if a < m ∧ b < n then warshallStep R k a b else R a b := by
  induction m with
  | zero =>
    simp [sweepMatrix]
  | succ m ih =>
    simp only [sweepMatrix]
    rw [sweepRow_spec]
    by_cases h : a = m ∧ b < n
    · rcases h with ⟨rfl, hbn⟩
      have ham : a < a + 1 := Nat.lt_succ_self a
      have hnotlt : ¬ a < a := Nat.lt_irrefl a
      simp only [hbn, and_self, ↓reduceIte, ham]
      unfold warshallStep
      rw [ih, sweepMatrix_pivot_col, sweepMatrix_pivot_row]
      simp [hnotlt]
    · simp only [h, ↓reduceIte]
      rw [ih]
      by_cases hbn : b < n
      · have hne : a ≠ m := fun ha => h ⟨ha, hbn⟩
        by_cases ham : a < m
        · have ham' : a < m + 1 := Nat.lt_succ_of_lt ham
          simp [ham, ham', hbn]
        · have ham' : ¬ a < m + 1 := by
            intro hlt
            exact ham (Nat.lt_of_le_of_ne (Nat.le_of_lt_succ hlt) hne)
          simp [ham, ham', hbn]
      · simp [hbn]

/-- Exact equivalence of the row-major in-place sweep to the pure pivot step
    on the active `n × n` matrix. -/
theorem sweepMatrix_eq_warshallStep (R : Matrix) (k n i j : Nat)
    (hi : i < n) (hj : j < n) :
    sweepMatrix R k n n i j = warshallStep R k i j := by
  rw [sweepMatrix_spec]
  simp [hi, hj]

/-- Production in-place Warshall loop iterating `k` pivots on an `n × n` matrix. -/
def warshallInPlace (edges : List Edge) (n : Nat) : Nat → Matrix
  | 0 => seedMatrix edges
  | k + 1 => sweepMatrix (warshallInPlace edges n k) k n n

theorem warshallInPlace_eq_warshall (edges : List Edge) (n k : Nat) (hkn : k ≤ n) :
    ∀ i j, i < n → j < n → warshallInPlace edges n k i j = warshall edges k i j := by
  induction k with
  | zero =>
    intro i j _ _
    rfl
  | succ k ih =>
    intro i j hi hj
    have hkn' : k ≤ n := Nat.le_of_succ_le hkn
    have hkltn : k < n := hkn
    simp only [warshallInPlace, warshall]
    rw [sweepMatrix_eq_warshallStep _ k n i j hi hj]
    unfold warshallStep
    rw [ih hkn' i j hi hj, ih hkn' i k hi hkltn, ih hkn' k j hkltn hj]

/-! ## Report predicates, cycle tails, isolated entry and list properties -/

def isCyclic (R : Matrix) (i : Nat) : Bool := R i i

def isUnreachable (R : Matrix) (entry i : Nat) : Bool :=
  decide (i ≠ entry) && !(R entry i)

def cyclicList (R : Matrix) (n : Nat) : List Nat :=
  (List.range n).filter (fun i => isCyclic R i)

def unreachableList (R : Matrix) (n entry : Nat) : List Nat :=
  (List.range n).filter (fun i => isUnreachable R entry i)

theorem mem_cyclicList_iff (R : Matrix) (n i : Nat) :
    i ∈ cyclicList R n ↔ i < n ∧ R i i = true := by
  simp [cyclicList, isCyclic, List.mem_filter, List.mem_range]

theorem mem_unreachableList_iff (R : Matrix) (n entry i : Nat) :
    i ∈ unreachableList R n entry ↔ i < n ∧ i ≠ entry ∧ R entry i = false := by
  simp [unreachableList, isUnreachable, List.mem_filter, List.mem_range, and_assoc]

theorem cyclic_iff_walk {edges : List Edge} {n : Nat} (hvalid : ValidEdges n edges) (i : Nat) :
    i ∈ cyclicList (warshall edges n) n ↔ i < n ∧ HasWalk edges i i := by
  rw [mem_cyclicList_iff, warshall_n_iff_hasWalk hvalid]

theorem unreachable_iff_no_walk {edges : List Edge} {n entry : Nat}
    (hvalid : ValidEdges n edges) (i : Nat) :
    i ∈ unreachableList (warshall edges n) n entry ↔
      i < n ∧ i ≠ entry ∧ ¬ HasWalk edges entry i := by
  rw [mem_unreachableList_iff]
  constructor
  · rintro ⟨hi, hne, hf⟩
    refine ⟨hi, hne, fun hw => ?_⟩
    have ht := (warshall_n_iff_hasWalk hvalid entry i).mpr hw
    rw [hf] at ht
    cases ht
  · rintro ⟨hi, hne, hnw⟩
    refine ⟨hi, hne, ?_⟩
    cases h : warshall edges n entry i with
    | false => rfl
    | true => exact absurd ((warshall_n_iff_hasWalk hvalid entry i).mp h) hnw

/-- Entry is never reported as unreachable. -/
theorem entry_not_in_unreachable (R : Matrix) (n entry : Nat) :
    entry ∉ unreachableList R n entry := by
  rw [mem_unreachableList_iff]
  rintro ⟨_, hne, _⟩
  exact hne rfl

/-- An isolated single-step entry has empty unreachable and empty cyclic lists. -/
theorem isolated_entry_report :
    unreachableList (warshall [] 1) 1 0 = [] ∧ cyclicList (warshall [] 1) 1 = [] := by
  have hvalid : ValidEdges 1 [] := by
    intro e hm
    cases hm
  constructor
  · apply List.eq_nil_iff_forall_not_mem.mpr
    intro i hm
    rw [mem_unreachableList_iff] at hm
    rcases hm with ⟨hi, hne, _⟩
    have h0 : i = 0 := Nat.lt_one_iff.mp hi
    exact hne h0
  · apply List.eq_nil_iff_forall_not_mem.mpr
    intro i hm
    rw [cyclic_iff_walk hvalid] at hm
    rcases hm with ⟨_, mid, hw⟩
    cases mid with
    | nil => cases hw
    | cons _ _ => cases hw.1

/-- An outgoing tail (no outgoing edges) cannot be reported cyclic, even when
    reachable from a cycle. -/
theorem outgoing_tail_not_cyclic {edges : List Edge} {n i : Nat}
    (hvalid : ValidEdges n edges) (hnoOut : ∀ v, (i, v) ∉ edges) :
    i ∉ cyclicList (warshall edges n) n := by
  rw [cyclic_iff_walk hvalid]
  rintro ⟨_, mid, hw⟩
  cases mid with
  | nil => exact hnoOut i hw
  | cons w _ => exact hnoOut w hw.1

/-- An incoming tail (no incoming edges) cannot be reported cyclic, even when
    it can reach a cycle. -/
theorem incoming_tail_not_cyclic {edges : List Edge} {n i : Nat}
    (hvalid : ValidEdges n edges) (hnoIn : ∀ u, (u, i) ∉ edges) :
    i ∉ cyclicList (warshall edges n) n := by
  rw [cyclic_iff_walk hvalid]
  rintro ⟨_, mid, hw⟩
  have hlast : ∀ u (xs : List Nat), WalkEdges edges u xs i → ∃ p, (p, i) ∈ edges := by
    intro u xs
    induction xs generalizing u with
    | nil => intro h; exact ⟨u, h⟩
    | cons w ws ih => intro h; exact ih w h.2
  rcases hlast i mid hw with ⟨p, hp⟩
  exact hnoIn p hp

/-- A self-loop is always reported cyclic. -/
theorem self_loop_cyclic {edges : List Edge} {n i : Nat}
    (hvalid : ValidEdges n edges) (hi : i < n) (hself : (i, i) ∈ edges) :
    i ∈ cyclicList (warshall edges n) n := by
  rw [cyclic_iff_walk hvalid]
  exact ⟨hi, [], hself⟩

/-- A cycle in a disconnected component (unreachable from entry) is still cyclic. -/
theorem disconnected_cycle_detected {edges : List Edge} {n entry i : Nat}
    (hvalid : ValidEdges n edges) (hi : i < n) (hcyc : HasWalk edges i i)
    (hne : i ≠ entry) (hunreach : ¬ HasWalk edges entry i) :
    i ∈ cyclicList (warshall edges n) n ∧
      i ∈ unreachableList (warshall edges n) n entry := by
  exact ⟨(cyclic_iff_walk hvalid i).mpr ⟨hi, hcyc⟩,
         (unreachable_iff_no_walk hvalid i).mpr ⟨hi, hne, hunreach⟩⟩

/-- Strictly ascending list (guarantees declaration order and no duplicates). -/
def StrictlySorted : List Nat → Prop
  | [] => True
  | [_] => True
  | x :: y :: rest => x < y ∧ StrictlySorted (y :: rest)

theorem strictlySorted_cons {x : Nat} {xs : List Nat}
    (hlt : ∀ y ∈ xs, x < y) (hs : StrictlySorted xs) :
    StrictlySorted (x :: xs) := by
  cases xs with
  | nil => trivial
  | cons y ys => exact ⟨hlt y (List.Mem.head _), hs⟩

theorem strictlySorted_tail {x : Nat} {xs : List Nat} (h : StrictlySorted (x :: xs)) :
    StrictlySorted xs := by
  cases xs with
  | nil => trivial
  | cons _ _ => exact h.2

theorem strictlySorted_lt_all {x : Nat} {xs : List Nat} (h : StrictlySorted (x :: xs)) :
    ∀ y ∈ xs, x < y := by
  induction xs generalizing x with
  | nil => intro _ hm; cases hm
  | cons y ys ih =>
    intro z hm
    cases hm with
    | head => exact h.1
    | tail _ hys => exact Nat.lt_trans h.1 (ih h.2 z hys)

theorem strictlySorted_filter (p : Nat → Bool) {xs : List Nat} (h : StrictlySorted xs) :
    StrictlySorted (xs.filter p) := by
  induction xs with
  | nil => trivial
  | cons x xs ih =>
    have htail := ih (strictlySorted_tail h)
    have hlt := strictlySorted_lt_all h
    simp only [List.filter]
    cases p x with
    | false => exact htail
    | true =>
      apply strictlySorted_cons _ htail
      intro y hy
      exact hlt y (List.mem_filter.mp hy).1

theorem strictlySorted_nodup {xs : List Nat} (h : StrictlySorted xs) : xs.Nodup := by
  induction xs with
  | nil => exact List.nodup_nil
  | cons x xs ih =>
    refine List.nodup_cons.mpr ⟨?_, ih (strictlySorted_tail h)⟩
    intro hm
    exact Nat.lt_irrefl x (strictlySorted_lt_all h x hm)

theorem strictlySorted_range (n : Nat) : StrictlySorted (List.range n) := by
  induction n with
  | zero => trivial
  | succ n ih =>
    rw [List.range_succ]
    have haux : ∀ (xs : List Nat), StrictlySorted xs → (∀ x ∈ xs, x < n) →
        StrictlySorted (xs ++ [n]) := by
      intro xs hs hlt
      induction xs with
      | nil => trivial
      | cons x xs ihx =>
        simp only [List.cons_append]
        apply strictlySorted_cons
        · intro y hy
          cases List.mem_append.mp hy with
          | inl hyxs => exact strictlySorted_lt_all hs y hyxs
          | inr hyn =>
            simp only [List.mem_singleton] at hyn
            subst hyn
            exact hlt x (List.Mem.head _)
        · exact ihx (strictlySorted_tail hs) (fun z hz => hlt z (List.Mem.tail _ hz))
    exact haux (List.range n) ih (fun x hx => List.mem_range.mp hx)

theorem cyclicList_sorted_nodup (R : Matrix) (n : Nat) :
    StrictlySorted (cyclicList R n) ∧ (cyclicList R n).Nodup := by
  have hs := strictlySorted_filter (fun i => isCyclic R i) (strictlySorted_range n)
  exact ⟨hs, strictlySorted_nodup hs⟩

theorem unreachableList_sorted_nodup (R : Matrix) (n entry : Nat) :
    StrictlySorted (unreachableList R n entry) ∧ (unreachableList R n entry).Nodup := by
  have hs := strictlySorted_filter (fun i => isUnreachable R entry i) (strictlySorted_range n)
  exact ⟨hs, strictlySorted_nodup hs⟩

theorem cyclicList_length_le (R : Matrix) (n : Nat) :
    (cyclicList R n).length ≤ n := by
  unfold cyclicList
  calc
    ((List.range n).filter (fun i => isCyclic R i)).length
      ≤ (List.range n).length := List.length_filter_le _ _
    _ = n := List.length_range

theorem filter_length_lt_of_false {α : Type} (p : α → Bool) {xs : List α} {a : α}
    (ha : a ∈ xs) (hfalse : p a = false) :
    (xs.filter p).length + 1 ≤ xs.length := by
  induction xs with
  | nil => cases ha
  | cons x xs ih =>
    cases ha with
    | head =>
      simp only [List.filter, hfalse, List.length_cons]
      exact Nat.succ_le_succ (List.length_filter_le p xs)
    | tail _ hxs =>
      have hsub := ih hxs
      simp only [List.filter, List.length_cons]
      cases p x with
      | false => exact Nat.le_trans hsub (Nat.le_succ _)
      | true =>
        simp only [List.length_cons]
        exact Nat.succ_le_succ hsub

/-- Because `entry < n` is never unreachable, `unreachableList` has at most `n - 1` entries. -/
theorem unreachableList_length_le (R : Matrix) (n entry : Nat) (he : entry < n) :
    (unreachableList R n entry).length ≤ n - 1 := by
  unfold unreachableList
  have hmem : entry ∈ List.range n := List.mem_range.mpr he
  have hfalse : isUnreachable R entry entry = false := by
    simp [isUnreachable]
  have hlt := filter_length_lt_of_false (fun i => isUnreachable R entry i) hmem hfalse
  rw [List.length_range] at hlt
  omega

/-! ## Pure 3-phase analyzer state machine -/

inductive Phase
  | empty
  | running
  | done
  deriving DecidableEq, Repr

structure Analyzer where
  phase     : Phase
  n         : Nat
  entry     : Nat
  edgeCount : Nat
  k         : Nat
  mat       : Matrix
  edges     : List Edge

def zeroMatrix : Matrix := fun _ _ => false

def analyzerInit : Analyzer :=
  { phase     := .empty
    n         := 0
    entry     := 0
    edgeCount := 0
    k         := 0
    mat       := zeroMatrix
    edges     := [] }

def validLoadInput (n entry : Nat) (edges : List Edge) : Bool :=
  decide (1 ≤ n ∧ n ≤ MAX_STEPS ∧ entry < n ∧ edges.length ≤ MAX_TRANSITIONS) &&
    edges.all (fun e => decide (e.1 < n ∧ e.2 < n))

theorem validLoadInput_iff (n entry : Nat) (edges : List Edge) :
    validLoadInput n entry edges = true ↔
      1 ≤ n ∧ n ≤ MAX_STEPS ∧ entry < n ∧ edges.length ≤ MAX_TRANSITIONS ∧
        ValidEdges n edges := by
  unfold validLoadInput ValidEdges
  simp only [Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true, and_assoc]

def analyzerLoad (s : Analyzer) (n entry : Nat) (edges : List Edge) : Analyzer × Bool :=
  if s.phase = .empty ∧ validLoadInput n entry edges = true then
    ({ phase     := .running
       n         := n
       entry     := entry
       edgeCount := edges.length
       k         := 0
       mat       := seedMatrix edges
       edges     := edges }, true)
  else
    (s, false)

def analyzerPivot (s : Analyzer) : Analyzer × Bool :=
  if s.phase = .running ∧ s.k < s.n then
    let nextMat := sweepMatrix s.mat s.k s.n s.n
    let nextK := s.k + 1
    let nextPhase := if nextK = s.n then Phase.done else Phase.running
    ({ s with phase := nextPhase, k := nextK, mat := nextMat }, true)
  else
    (s, false)

def analyzerReport (s : Analyzer) : List Nat × List Nat :=
  if s.phase = .done then
    (unreachableList s.mat s.n s.entry, cyclicList s.mat s.n)
  else
    ([], [])

/-- Representation invariant of the 3-phase analyzer state machine. -/
def AnalyzerInv (s : Analyzer) : Prop :=
  match s.phase with
  | .empty =>
    s.n = 0 ∧ s.entry = 0 ∧ s.edgeCount = 0 ∧ s.k = 0 ∧
      s.edges = [] ∧ ∀ i j, s.mat i j = false
  | .running =>
    1 ≤ s.n ∧ s.n ≤ MAX_STEPS ∧ s.entry < s.n ∧
      s.edgeCount = s.edges.length ∧ s.edgeCount ≤ MAX_TRANSITIONS ∧
      ValidEdges s.n s.edges ∧ s.k < s.n ∧
      ∀ i j, i < s.n → j < s.n → s.mat i j = warshall s.edges s.k i j
  | .done =>
    1 ≤ s.n ∧ s.n ≤ MAX_STEPS ∧ s.entry < s.n ∧
      s.edgeCount = s.edges.length ∧ s.edgeCount ≤ MAX_TRANSITIONS ∧
      ValidEdges s.n s.edges ∧ s.k = s.n ∧
      ∀ i j, i < s.n → j < s.n → s.mat i j = warshall s.edges s.n i j

theorem analyzerInit_inv : AnalyzerInv analyzerInit := by
  refine ⟨rfl, rfl, rfl, rfl, rfl, fun _ _ => rfl⟩

theorem analyzerLoad_preserves_inv (s : Analyzer) (n entry : Nat) (edges : List Edge)
    (hinv : AnalyzerInv s) :
    AnalyzerInv (analyzerLoad s n entry edges).1 := by
  unfold analyzerLoad
  split
  · rename_i h
    rcases (validLoadInput_iff n entry edges).mp h.2 with ⟨hn1, hnmax, hentry, hemax, hvalid⟩
    refine ⟨hn1, hnmax, hentry, rfl, hemax, hvalid, hn1, fun _ _ _ _ => rfl⟩
  · exact hinv

theorem analyzerLoad_reject_preserves_state (s : Analyzer) (n entry : Nat) (edges : List Edge)
    (hrej : (analyzerLoad s n entry edges).2 = false) :
    (analyzerLoad s n entry edges).1 = s := by
  unfold analyzerLoad at hrej ⊢
  split at hrej
  · cases hrej
  · rename_i h
    simp [h]

theorem analyzerPivot_preserves_inv (s : Analyzer) (hinv : AnalyzerInv s) :
    AnalyzerInv (analyzerPivot s).1 := by
  unfold analyzerPivot
  split
  · rename_i h
    rcases h with ⟨hphase, hklt⟩
    rw [AnalyzerInv, hphase] at hinv
    rcases hinv with ⟨hn1, hnmax, hentry, hec, hemax, hvalid, _, hmat⟩
    have hnextMat : ∀ i j, i < s.n → j < s.n →
        sweepMatrix s.mat s.k s.n s.n i j = warshall s.edges (s.k + 1) i j := by
      intro i j hi hj
      rw [sweepMatrix_eq_warshallStep s.mat s.k s.n i j hi hj]
      simp only [warshall, warshallStep]
      rw [hmat i j hi hj, hmat i s.k hi hklt, hmat s.k j hklt hj]
    by_cases hdone : s.k + 1 = s.n
    · simp only [hdone, ↓reduceIte, AnalyzerInv]
      refine ⟨hn1, hnmax, hentry, hec, hemax, hvalid, trivial, ?_⟩
      intro i j hi hj
      rw [hnextMat i j hi hj, hdone]
    · simp only [hdone, ↓reduceIte, AnalyzerInv]
      have hklt' : s.k + 1 < s.n := Nat.lt_of_le_of_ne hklt hdone
      exact ⟨hn1, hnmax, hentry, hec, hemax, hvalid, hklt', hnextMat⟩
  · exact hinv

theorem analyzerPivot_reject_preserves_state (s : Analyzer)
    (hrej : (analyzerPivot s).2 = false) :
    (analyzerPivot s).1 = s := by
  unfold analyzerPivot at hrej ⊢
  split at hrej
  · cases hrej
  · rename_i h
    simp [h]

/-- Iterate `analyzerPivot` `m` times. -/
def runPivots : Nat → Analyzer → Analyzer
  | 0, s => s
  | m + 1, s => runPivots m (analyzerPivot s).1

theorem runPivots_preserves_inv (m : Nat) (s : Analyzer) (hinv : AnalyzerInv s) :
    AnalyzerInv (runPivots m s) := by
  induction m generalizing s with
  | zero => exact hinv
  | succ m ih => exact ih _ (analyzerPivot_preserves_inv s hinv)

/-- Starting from a valid `running` state at step `k`, exactly `n - k` pivots
    reach `done` with `k = n` and the invariant preserved. -/
theorem runPivots_reaches_done (m : Nat) (s : Analyzer) (hinv : AnalyzerInv s)
    (hrun : s.phase = .running) (hm : s.k + m = s.n) :
    (runPivots m s).phase = .done ∧
      (runPivots m s).k = s.n ∧
      (runPivots m s).n = s.n ∧
      (runPivots m s).entry = s.entry ∧
      (runPivots m s).edges = s.edges := by
  induction m generalizing s with
  | zero =>
    rw [AnalyzerInv, hrun] at hinv
    omega
  | succ m ih =>
    have hklt : s.k < s.n := by omega
    have hstep : (analyzerPivot s).1 =
        { s with
          phase := if s.k + 1 = s.n then Phase.done else Phase.running
          k := s.k + 1
          mat := sweepMatrix s.mat s.k s.n s.n } := by
      simp [analyzerPivot, hrun, hklt]
    cases m with
    | zero =>
      have hdone : s.k + 1 = s.n := by omega
      simp [runPivots, hstep, hdone]
    | succ m' =>
      have hnotdone : s.k + 1 ≠ s.n := by omega
      have hinv' := analyzerPivot_preserves_inv s hinv
      have hrun' : (analyzerPivot s).1.phase = .running := by
        simp [hstep, hnotdone]
      have hm' : (analyzerPivot s).1.k + (m' + 1) = (analyzerPivot s).1.n := by
        simp [hstep]
        omega
      have hrec := ih (analyzerPivot s).1 hinv' hrun' hm'
      change (runPivots (m' + 1) (analyzerPivot s).1).phase = .done ∧
        (runPivots (m' + 1) (analyzerPivot s).1).k = s.n ∧
        (runPivots (m' + 1) (analyzerPivot s).1).n = s.n ∧
        (runPivots (m' + 1) (analyzerPivot s).1).entry = s.entry ∧
        (runPivots (m' + 1) (analyzerPivot s).1).edges = s.edges
      simpa [hstep] using hrec

/-- Before `done`, `analyzerReport` returns empty lists. -/
theorem analyzerReport_empty_before_done (s : Analyzer) (h : s.phase ≠ .done) :
    analyzerReport s = ([], []) := by
  simp [analyzerReport, h]

/-- At `done`, `analyzerReport` agrees exactly with positive-length walk
    reachability and cyclicity on the loaded graph. -/
theorem analyzerReport_sound_complete (s : Analyzer) (hinv : AnalyzerInv s)
    (hdone : s.phase = .done) :
    (∀ i, i ∈ (analyzerReport s).1 ↔ i < s.n ∧ i ≠ s.entry ∧ ¬ HasWalk s.edges s.entry i) ∧
    (∀ i, i ∈ (analyzerReport s).2 ↔ i < s.n ∧ HasWalk s.edges i i) := by
  rw [AnalyzerInv, hdone] at hinv
  rcases hinv with ⟨_, _, hentry, _, _, hvalid, _, hmat⟩
  have hUnreachEq : unreachableList s.mat s.n s.entry =
      unreachableList (warshall s.edges s.n) s.n s.entry := by
    unfold unreachableList
    apply List.filter_congr
    intro i hi
    have hilt : i < s.n := List.mem_range.mp hi
    simp only [isUnreachable, hmat s.entry i hentry hilt]
  have hCycEq : cyclicList s.mat s.n = cyclicList (warshall s.edges s.n) s.n := by
    unfold cyclicList
    apply List.filter_congr
    intro i hi
    have hilt : i < s.n := List.mem_range.mp hi
    simp only [isCyclic, hmat i i hilt hilt]
  simp only [analyzerReport, hdone, ↓reduceIte, hUnreachEq, hCycEq]
  exact ⟨fun i => unreachable_iff_no_walk hvalid i, fun i => cyclic_iff_walk hvalid i⟩

/-! ## CLI routing and exit-code partition -/

inductive ErrCode
  | usage
  | out_of_memory
  | io
  | limit
  | invalid_json
  | duplicate_key
  | unsupported
  | schema
  | invalid_id
  | duplicate_node
  | duplicate_step
  | missing_node
  | missing_source
  | missing_target
  | invalid_entry
  | write_failed
  deriving DecidableEq, Repr

def exitCode : Option ErrCode → Nat
  | none => 0
  | some .usage => 2
  | some _ => 1

theorem exitCode_zero_iff (r : Option ErrCode) : exitCode r = 0 ↔ r = none := by
  cases r with
  | none => simp [exitCode]
  | some c => cases c <;> simp [exitCode]

theorem exitCode_two_iff (r : Option ErrCode) : exitCode r = 2 ↔ r = some .usage := by
  cases r with
  | none => simp [exitCode]
  | some c => cases c <;> simp [exitCode]

theorem exitCode_one_iff (r : Option ErrCode) :
    exitCode r = 1 ↔ ∃ c, r = some c ∧ c ≠ .usage := by
  cases r with
  | none => simp [exitCode]
  | some c => cases c <;> simp [exitCode]

theorem exitCode_le_two (r : Option ErrCode) : exitCode r ≤ 2 := by
  cases r with
  | none => decide
  | some c => cases c <;> decide

abbrev Bytes := List Nat

def HELP_ARG : Bytes := [45, 45, 104, 101, 108, 112]           -- "--help"
def INSPECT_ARG : Bytes := [105, 110, 115, 112, 101, 99, 116]  -- "inspect"

def validFileArg (p : Bytes) : Bool :=
  match p with
  | [] => false
  | b :: _ => decide (b ≠ 45) && !(p.any (fun c => decide (c = 0)))

inductive Route
  | help
  | inspect (path : Bytes)
  | usage
  deriving DecidableEq, Repr

def routeTail : List Bytes → Route
  | [a] => if a = HELP_ARG then .help else .usage
  | [a, p] => if a = INSPECT_ARG ∧ validFileArg p = true then .inspect p else .usage
  | _ => .usage

def routeOpensFile : Route → Bool
  | .inspect _ => true
  | .help | .usage => false

theorem routeTail_help : routeTail [HELP_ARG] = .help := by
  simp [routeTail]

theorem routeTail_inspect_valid {tail : List Bytes} {p : Bytes}
    (h : routeTail tail = .inspect p) :
    tail = [INSPECT_ARG, p] ∧ p ≠ [] ∧ p.head? ≠ some 45 ∧ 0 ∉ p := by
  cases tail with
  | nil => simp [routeTail] at h
  | cons a rest =>
    cases rest with
    | nil =>
      simp only [routeTail] at h
      split at h <;> cases h
    | cons b rest2 =>
      cases rest2 with
      | nil =>
        simp only [routeTail] at h
        split at h
        · rename_i hc
          cases h
          rcases hc with ⟨rfl, hvf⟩
          cases p with
          | nil => simp [validFileArg] at hvf
          | cons c cs =>
            simp only [validFileArg, Bool.and_eq_true, decide_eq_true_eq,
              Bool.not_eq_true', List.any_eq_false] at hvf
            refine ⟨rfl, List.cons_ne_nil c cs, ?_, ?_⟩
            · intro hh
              simp only [List.head?_cons, Option.some.injEq] at hh
              exact hvf.1 hh
            · intro h0
              have := hvf.2 0 h0
              simp at this
        · cases h
      | cons _ _ => simp [routeTail] at h

theorem routeTail_non_inspect_no_open {tail : List Bytes}
    (h : routeTail tail = .help ∨ routeTail tail = .usage) :
    routeOpensFile (routeTail tail) = false := by
  rcases h with h | h <;> simp [h, routeOpensFile]

/-! ## ID grammar and JSON-safety -/

def isAlnum (b : Nat) : Bool :=
  (48 ≤ b && b ≤ 57) || (65 ≤ b && b ≤ 90) || (97 ≤ b && b ≤ 122)

def isIdRest (b : Nat) : Bool :=
  isAlnum b || b == 46 || b == 95 || b == 45

def hasDoubleDot : Bytes → Bool
  | [] => false
  | [_] => false
  | a :: b :: rest => (a == 46 && b == 46) || hasDoubleDot (b :: rest)

def validId (bs : Bytes) : Bool :=
  match bs with
  | [] => false
  | b :: rest =>
    decide (bs.length ≤ MAX_ID_BYTES) &&
      isAlnum b &&
      rest.all isIdRest &&
      !(hasDoubleDot (b :: rest))

theorem isAlnum_json_safe {b : Nat} (h : isAlnum b = true) :
    32 ≤ b ∧ b < 127 ∧ b ≠ 34 ∧ b ≠ 92 := by
  unfold isAlnum at h
  simp only [Bool.or_eq_true, Bool.and_eq_true, decide_eq_true_eq] at h
  omega

theorem isIdRest_json_safe {b : Nat} (h : isIdRest b = true) :
    32 ≤ b ∧ b < 127 ∧ b ≠ 34 ∧ b ≠ 92 := by
  unfold isIdRest at h
  simp only [Bool.or_eq_true, beq_iff_eq] at h
  rcases h with ((ha | h46) | h95) | h45
  · exact isAlnum_json_safe ha
  · omega
  · omega
  · omega

theorem validId_len {bs : Bytes} (h : validId bs = true) :
    1 ≤ bs.length ∧ bs.length ≤ MAX_ID_BYTES := by
  cases bs with
  | nil => simp [validId] at h
  | cons b rest =>
    simp only [validId, Bool.and_eq_true, decide_eq_true_eq] at h
    exact ⟨Nat.succ_le_succ (Nat.zero_le _), h.1.1.1⟩

/-- Every valid ID consists solely of printable ASCII `[A-Za-z0-9._-]`,
    never containing control bytes `< 32`, `"` (34), or `\` (92). -/
theorem validId_json_safe {bs : Bytes} (h : validId bs = true) :
    ∀ b ∈ bs, 32 ≤ b ∧ b < 127 ∧ b ≠ 34 ∧ b ≠ 92 := by
  cases bs with
  | nil => simp [validId] at h
  | cons c rest =>
    simp only [validId, Bool.and_eq_true, List.all_eq_true] at h
    intro b hm
    cases hm with
    | head => exact isAlnum_json_safe h.1.1.2
    | tail _ hrest => exact isIdRest_json_safe (h.1.2 b hrest)

/-! ## Exact rendered JSON line byte bound (proves 32 KiB overflow and 36 KiB sufficiency) -/

/-- Exact decimal digit count for values within the workflow caps (`0..=1024`). -/
def decDigits (n : Nat) : Nat :=
  if n < 10 then 1
  else if n < 100 then 2
  else if n < 1000 then 3
  else 4

theorem decDigits_steps_le {n : Nat} (h : n ≤ MAX_STEPS) : decDigits n ≤ 3 := by
  unfold decDigits MAX_STEPS at *
  split <;> try omega
  split <;> try omega
  split <;> omega

theorem decDigits_trans_le (m : Nat) : decDigits m ≤ 4 := by
  unfold decDigits
  split <;> try omega
  split <;> try omega
  split <;> omega

/-- Exact byte length of the elements inside a JSON string array
    (each element `l` contributes `l + 2` for quotes, plus `len - 1` commas). -/
def jsonListBytes : List Nat → Nat
  | [] => 0
  | [l] => l + 2
  | l :: rest => l + 2 + 1 + jsonListBytes rest

theorem jsonListBytes_le (lens : List Nat) (h : ∀ l ∈ lens, l ≤ MAX_ID_BYTES) :
    jsonListBytes lens ≤
      if lens.length = 0 then 0 else lens.length * (MAX_ID_BYTES + 2) + (lens.length - 1) := by
  induction lens with
  | nil =>
    simp [jsonListBytes]
  | cons l rest ih =>
    have hl : l ≤ MAX_ID_BYTES := h l (List.Mem.head _)
    have hrest : ∀ x ∈ rest, x ≤ MAX_ID_BYTES := fun x hx => h x (List.Mem.tail _ hx)
    cases rest with
    | nil =>
      simp [jsonListBytes]
      omega
    | cons r rs =>
      have ih' := ih hrest
      simp only [List.length_cons, Nat.succ_ne_zero, ↓reduceIte, Nat.add_sub_cancel] at ih' ⊢
      simp only [jsonListBytes]
      have hmul : (rs.length + 1 + 1) * (MAX_ID_BYTES + 2) =
          (rs.length + 1) * (MAX_ID_BYTES + 2) + (MAX_ID_BYTES + 2) := Nat.succ_mul _ _
      omega

theorem jsonListBytes_replicate (k l : Nat) :
    jsonListBytes (List.replicate k l) =
      if k = 0 then 0 else k * (l + 2) + (k - 1) := by
  induction k with
  | zero => rfl
  | succ k ih =>
    cases k with
    | zero => simp [List.replicate, jsonListBytes]
    | succ k' =>
      simp only [List.replicate, jsonListBytes] at ih ⊢
      simp only [Nat.succ_ne_zero, ↓reduceIte, Nat.add_sub_cancel] at ih ⊢
      have hmul : (k' + 1 + 1) * (l + 2) = (k' + 1) * (l + 2) + (l + 2) := Nat.succ_mul _ _
      omega

/-- Exact rendered JSON output line byte length:
    `{"entry":"<E>","steps":<S>,"transitions":<T>,"unreachable":[<U>],"cyclic":[<C>]}\n`
    The fixed framing literals total 66 bytes. -/
def FIXED_JSON_BYTES : Nat := 66

def renderedLineBytes (entryLen stepsCount transCount : Nat)
    (unreachLens cyclicLens : List Nat) : Nat :=
  FIXED_JSON_BYTES + entryLen + decDigits stepsCount + decDigits transCount +
    jsonListBytes unreachLens + jsonListBytes cyclicLens

/-- Every valid workflow report line is at most 33,604 bytes and strictly under
    `MAX_OUTPUT_BYTES` (36 KiB = 36,864 bytes). -/
theorem renderedLineBytes_bound
    {entryLen stepsCount transCount : Nat} {unreachLens cyclicLens : List Nat}
    (hEntry : entryLen ≤ MAX_ID_BYTES)
    (hSteps : stepsCount ≤ MAX_STEPS)
    (hTrans : transCount ≤ MAX_TRANSITIONS)
    (hULen : unreachLens.length ≤ MAX_STEPS - 1)
    (hCLen : cyclicLens.length ≤ MAX_STEPS)
    (hUIds : ∀ l ∈ unreachLens, l ≤ MAX_ID_BYTES)
    (hCIds : ∀ l ∈ cyclicLens, l ≤ MAX_ID_BYTES) :
    renderedLineBytes entryLen stepsCount transCount unreachLens cyclicLens ≤ WORST_OUTPUT_BYTES ∧
      renderedLineBytes entryLen stepsCount transCount unreachLens cyclicLens < MAX_OUTPUT_BYTES := by
  have hdS := decDigits_steps_le hSteps
  have hdT := decDigits_trans_le transCount
  have _ := hTrans
  have hUB := jsonListBytes_le unreachLens hUIds
  have hCB := jsonListBytes_le cyclicLens hCIds
  unfold renderedLineBytes FIXED_JSON_BYTES WORST_OUTPUT_BYTES MAX_OUTPUT_BYTES
    MAX_STEPS MAX_ID_BYTES at *
  split at hUB <;> split at hCB <;> omega

/-- Constructive worst-case witness (128 steps, 1024 transitions, 128-byte IDs,
    127 unreachable, 128 cyclic) attains exactly 33,604 bytes, exceeding 32 KiB
    (32,768 bytes) by 836 bytes. -/
theorem worst_case_exceeds_32kib :
    renderedLineBytes 128 128 1024 (List.replicate 127 128) (List.replicate 128 128) =
      WORST_OUTPUT_BYTES ∧
    WORST_OUTPUT_BYTES > 32 * 1024 := by
  unfold renderedLineBytes FIXED_JSON_BYTES WORST_OUTPUT_BYTES
  rw [jsonListBytes_replicate, jsonListBytes_replicate]
  decide

end Flowgraph
