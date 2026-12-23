-- The runtime choice projection of `odin/modelcatalog` (runtime.odin), see
-- docs/migration/noko-graphql-runtime-catalog.md.
--
-- Rows are the ordered instances of one checked snapshot. A key stands for the
-- vendor string. Snapshot integrity, the string encoding of keys, transport and
-- durability are assumed here and tested natively.

namespace RuntimeCatalog

structure Row where
  key : Nat
  models : List Nat
  eligible : Bool
  deriving DecidableEq, Repr

/-- Every eligible pair in view order. -/
def projection (rows : List Row) : List (Nat × Nat) :=
  (rows.filter (fun r => r.eligible)).flatMap (fun r => r.models.map (fun m => (r.key, m)))

def serves (k m : Nat) (r : Row) : Bool :=
  r.eligible && decide (r.key = k) && decide (m ∈ r.models)

def lookup (rows : List Row) (k m : Nat) : Option Row :=
  rows.find? (serves k m)

/-- Well-formed rows never share a key. -/
def WellKeyed (rows : List Row) : Prop :=
  ∀ a ∈ rows, ∀ b ∈ rows, a.key = b.key → a = b

theorem serves_iff (k m : Nat) (r : Row) :
    serves k m r = true ↔ r.eligible = true ∧ r.key = k ∧ m ∈ r.models := by
  unfold serves
  simp only [Bool.and_eq_true, decide_eq_true_eq, and_assoc]

theorem mem_projection (rows : List Row) (k m : Nat) :
    (k, m) ∈ projection rows ↔ ∃ r ∈ rows, serves k m r = true := by
  unfold projection
  simp only [List.mem_flatMap, List.mem_filter, List.mem_map, Prod.mk.injEq]
  constructor
  · intro h
    obtain ⟨r, ⟨hr, he⟩, x, hx, hk, hm⟩ := h
    subst hm
    exact ⟨r, hr, (serves_iff k x r).2 ⟨he, hk, hx⟩⟩
  · intro h
    obtain ⟨r, hr, hs⟩ := h
    have parts := (serves_iff k m r).1 hs
    exact ⟨r, ⟨hr, parts.1⟩, m, parts.2.2, parts.2.1, rfl⟩

/-- Projection membership is exactly eligible lookup. -/
theorem lookup_iff_projected (rows : List Row) (k m : Nat) :
    (lookup rows k m).isSome = true ↔ (k, m) ∈ projection rows := by
  rw [mem_projection]
  unfold lookup
  exact List.find?_isSome

/-- A key names one row, whichever model is asked for. -/
theorem key_names_one_row (rows : List Row) (wf : WellKeyed rows) (k m n : Nat) (a b : Row)
    (ha : a ∈ rows) (hb : b ∈ rows) (hsa : serves k m a = true) (hsb : serves k n b = true) :
    a = b := by
  have ka := ((serves_iff k m a).1 hsa).2.1
  have kb := ((serves_iff k n b).1 hsb).2.1
  exact wf a ha b hb (ka.trans kb.symm)

theorem lookup_is_the_row (rows : List Row) (wf : WellKeyed rows) (k m : Nat) (r : Row)
    (hr : r ∈ rows) (hs : serves k m r = true) : lookup rows k m = some r := by
  have present : (lookup rows k m).isSome = true := by
    unfold lookup
    exact List.find?_isSome.2 ⟨r, hr, hs⟩
  cases found : lookup rows k m with
  | none =>
    rw [found] at present
    cases present
  | some other =>
    have served : serves k m other = true := List.find?_some found
    have inside : other ∈ rows := List.mem_of_find?_eq_some found
    exact congrArg some (key_names_one_row rows wf k m m other r inside hr served hs)

/-- The assistant patch. A pair outside the projection keeps the saved pair. -/
def patch (rows : List Row) (saved request : Nat × Nat) : (Nat × Nat) × Bool :=
  if request ∈ projection rows then (request, true) else (saved, false)

theorem accepted_patch_selects_row (rows : List Row) (wf : WellKeyed rows) (saved request : Nat × Nat)
    (h : (patch rows saved request).2 = true) :
    (patch rows saved request).1 = request ∧
      ∃ r ∈ rows, serves request.1 request.2 r = true ∧ lookup rows request.1 request.2 = some r := by
  by_cases hm : request ∈ projection rows
  · have witness := (mem_projection rows request.1 request.2).1 hm
    obtain ⟨r, hr, hs⟩ := witness
    refine ⟨?_, r, hr, hs, lookup_is_the_row rows wf _ _ r hr hs⟩
    simp [patch, hm]
  · simp [patch, hm] at h

theorem refused_patch_preserves (rows : List Row) (saved request : Nat × Nat)
    (h : (patch rows saved request).2 = false) : (patch rows saved request).1 = saved := by
  by_cases hm : request ∈ projection rows
  · simp [patch, hm] at h
  · simp [patch, hm]

-- A sibling's model is not served under another key.
example : lookup [⟨3, [1, 3], true⟩, ⟨4, [2, 3, 4], true⟩] 3 4 = none := by decide
example : lookup [⟨3, [1, 3], true⟩, ⟨4, [2, 3, 4], true⟩] 4 4 = some ⟨4, [2, 3, 4], true⟩ := by decide
example : projection [⟨3, [1, 3], false⟩, ⟨4, [2], true⟩] = [(4, 2)] := by decide

end RuntimeCatalog
