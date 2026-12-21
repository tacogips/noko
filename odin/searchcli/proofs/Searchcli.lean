-- Proofs for the pure decisions of `odin/searchcli` (see decide.odin):
--   1. A published union is complete, current and authorized: the verdict is
--      `ok` only when cancellation did not win and every requested source is
--      complete, active and unchanged in path, image, version and grant.
--   2. A refusal of either half refuses the whole union (partial union).
--   3. Unauthorized decoys never change the projected rows, hence no
--      ranking statistic or key.
--   4. Ranks of any returned prefix of at most 50 rows are exactly 1..n,
--      distinct and ordered.
--   5. Topic filters: nil never matches a named topic and a board topic is
--      never topicless.
-- Concrete witnesses decide each refusal and the success, so the theorems are
-- not vacuous. Out of scope: Odin compilation, Hako ranking, SQLite, file I/O.
-- No holes, no new axioms.

namespace Searchcli

/-! ## 1. Publication verdict -/

structure Check where
  complete : Bool
  active : Bool
  pathSame : Bool
  imageSame : Bool
  versionSame : Bool
  grantSame : Bool

inductive Verdict where
  | ok | interrupted | denied | source | stale
  deriving DecidableEq

def changed (c : Check) : Bool :=
  !(c.pathSame && c.imageSame && c.versionSame && c.grantSame)

def good (c : Check) : Bool :=
  c.complete && c.active && !changed c

-- Per requested source: denied (readable but inactive), lost (unreadable), moved.
def den (r : Bool) (c : Check) : Bool := r && c.complete && !c.active
def lost (r : Bool) (c : Check) : Bool := r && !c.complete
def moved (r : Bool) (c : Check) : Bool := r && changed c

def verdict (r0 r1 : Bool) (c0 c1 : Check) (cancelled : Bool) : Verdict :=
  if cancelled then Verdict.interrupted
  else if den r0 c0 || den r1 c1 then Verdict.denied
  else if lost r0 c0 || lost r1 c1 then Verdict.source
  else if moved r0 c0 || moved r1 c1 then Verdict.stale
  else Verdict.ok

-- The verdict as a function of seven summary booleans only.
def summary (k d0 d1 s0 s1 x0 x1 : Bool) : Verdict :=
  if k then Verdict.interrupted
  else if d0 || d1 then Verdict.denied
  else if s0 || s1 then Verdict.source
  else if x0 || x1 then Verdict.stale
  else Verdict.ok

theorem verdict_is_summary (r0 r1 : Bool) (c0 c1 : Check) (k : Bool) :
    verdict r0 r1 c0 c1 k = summary k (den r0 c0) (den r1 c1) (lost r0 c0) (lost r1 c1) (moved r0 c0) (moved r1 c1) := by
  rfl

theorem summary_ok_iff : ∀ k d0 d1 s0 s1 x0 x1 : Bool,
    summary k d0 d1 s0 s1 x0 x1 = Verdict.ok ↔
      (k = false ∧ d0 = false ∧ d1 = false ∧ s0 = false ∧ s1 = false ∧ x0 = false ∧ x1 = false) := by
  intro k d0 d1 s0 s1 x0 x1
  cases k <;> cases d0 <;> cases d1 <;> cases s0 <;> cases s1 <;> cases x0 <;> cases x1 <;> decide

-- A requested source passes all three guards exactly when it is good.
theorem source_clear : ∀ (r a b c d e f : Bool),
    (den r (Check.mk a b c d e f) = false ∧ lost r (Check.mk a b c d e f) = false ∧ moved r (Check.mk a b c d e f) = false) ↔
      (r = true → good (Check.mk a b c d e f) = true) := by
  intro r a b c d e f
  cases r <;> cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> cases f <;> decide

/-- Publication implies: not cancelled and every requested source is good. -/
theorem publish_sound (r0 r1 : Bool) (c0 c1 : Check) (k : Bool)
    (h : verdict r0 r1 c0 c1 k = Verdict.ok) :
    k = false ∧ (r0 = true → good c0 = true) ∧ (r1 = true → good c1 = true) := by
  rw [verdict_is_summary, summary_ok_iff] at h
  obtain ⟨hk, hd0, hd1, hs0, hs1, hx0, hx1⟩ := h
  obtain ⟨a0, b0, p0, i0, v0, g0⟩ := c0
  obtain ⟨a1, b1, p1, i1, v1, g1⟩ := c1
  refine ⟨hk, ?_, ?_⟩
  · exact (source_clear r0 a0 b0 p0 i0 v0 g0).mp ⟨hd0, hs0, hx0⟩
  · exact (source_clear r1 a1 b1 p1 i1 v1 g1).mp ⟨hd1, hs1, hx1⟩

/-- Every good (or unrequested) pair with no cancellation publishes. -/
theorem publish_complete (r0 r1 : Bool) (c0 c1 : Check)
    (h0 : r0 = true → good c0 = true) (h1 : r1 = true → good c1 = true) :
    verdict r0 r1 c0 c1 false = Verdict.ok := by
  obtain ⟨a0, b0, p0, i0, v0, g0⟩ := c0
  obtain ⟨a1, b1, p1, i1, v1, g1⟩ := c1
  obtain ⟨e0, e1, e2⟩ := (source_clear r0 a0 b0 p0 i0 v0 g0).mpr h0
  obtain ⟨f0, f1, f2⟩ := (source_clear r1 a1 b1 p1 i1 v1 g1).mpr h1
  rw [verdict_is_summary, summary_ok_iff]
  exact ⟨rfl, e0, f0, e1, f1, e2, f2⟩

/-- Cancellation always wins. -/
theorem cancel_refuses (r0 r1 : Bool) (c0 c1 : Check) :
    verdict r0 r1 c0 c1 true = Verdict.interrupted := by
  rfl

/-- Partial union: one unreadable requested half refuses the union. -/
theorem lost_half_refuses (r0 r1 : Bool) (c0 c1 : Check) (k : Bool)
    (h : lost r0 c0 = true) : verdict r0 r1 c0 c1 k ≠ Verdict.ok := by
  intro hv
  have := (publish_sound r0 r1 c0 c1 k hv).2.1
  obtain ⟨a0, b0, p0, i0, v0, g0⟩ := c0
  revert h this
  cases r0 <;> cases a0 <;> simp [lost, good]

/-- A moved half (stale version, image, path or grant) refuses the union. -/
theorem moved_half_refuses (r0 r1 : Bool) (c0 c1 : Check) (k : Bool)
    (h : moved r0 c0 = true) : verdict r0 r1 c0 c1 k ≠ Verdict.ok := by
  intro hv
  have := (publish_sound r0 r1 c0 c1 k hv).2.1
  obtain ⟨a0, b0, p0, i0, v0, g0⟩ := c0
  revert h this
  cases r0 <;> cases a0 <;> cases b0 <;> cases p0 <;> cases i0 <;> cases v0 <;> cases g0 <;> simp [moved, good, changed]

/-! ## 2. Decoys change nothing -/

structure Row where
  key : Nat
  granted : Bool
  deriving DecidableEq

def project (rows : List Row) : List Row := rows.filter (fun r => r.granted)

theorem decoys_change_nothing (rs ds : List Row)
    (h : ∀ d ∈ ds, d.granted = false) : project (rs ++ ds) = project rs := by
  unfold project
  rw [List.filter_append]
  have : ds.filter (fun r => r.granted) = [] := by
    apply List.filter_eq_nil_iff.mpr
    intro d hd
    simp [h d hd]
  simp [this]

theorem project_granted_only (rs : List Row) (x : Row) (h : x ∈ project rs) : x.granted = true := by
  unfold project at h
  exact (List.mem_filter.mp h).2

/-! ## 3. Ranks -/

def ranks (n : Nat) : List Nat := (List.range n).map (fun i => i + 1)

set_option maxRecDepth 100000 in
theorem ranks_prefix : ∀ n : Fin 51,
    (ranks n.val).length = n.val ∧ (ranks n.val).Nodup ∧
      (ranks n.val).Pairwise (fun a b => a < b) ∧
      (ranks n.val).head? = (if n.val = 0 then none else some 1) := by
  decide

/-! ## 4. Topic filters -/

def admits (filterNamed : Option String) (topicless : Bool) (bound : Option String) : Bool :=
  match filterNamed, topicless, bound with
  | none, false, _ => true
  | _, true, none => true
  | _, true, some _ => false
  | some _, false, none => false
  | some f, false, some b => f == b

theorem nil_never_matches_named (f : String) : admits (some f) false none = false := by
  rfl

theorem named_is_not_topicless (b : String) : admits none true (some b) = false := by
  rfl

theorem topicless_matches_nil : admits none true none = true := by
  rfl

/-! ## Witnesses -/

def fine : Check := { complete := true, active := true, pathSame := true, imageSame := true, versionSame := true, grantSame := true }

example : verdict true true fine fine false = Verdict.ok := by decide
example : verdict true false fine { fine with versionSame := false } false = Verdict.ok := by decide
example : verdict true true fine { fine with versionSame := false } false = Verdict.stale := by decide
example : verdict true true fine { fine with imageSame := false } false = Verdict.stale := by decide
example : verdict true true { fine with pathSame := false } fine false = Verdict.stale := by decide
example : verdict true true fine { fine with grantSame := false } false = Verdict.stale := by decide
example : verdict true true fine { fine with active := false } false = Verdict.denied := by decide
example : verdict true true fine { fine with complete := false } false = Verdict.source := by decide
example : verdict true true { fine with complete := false } fine false = Verdict.source := by decide
example : verdict true true fine fine true = Verdict.interrupted := by decide
example : verdict false true { fine with complete := false } fine false = Verdict.ok := by decide
example : verdict true true { fine with complete := false, active := false } fine false = Verdict.source := by decide
-- Revoke then restore advances the epoch, so the grant comparison fails.
example : verdict true true fine { fine with grantSame := false, active := true } false = Verdict.stale := by decide
-- Denied outranks stale and source; cancellation outranks all.
example : verdict true true { fine with active := false, versionSame := false } fine false = Verdict.denied := by decide
example : verdict true true { fine with active := false } fine true = Verdict.interrupted := by decide

example : ranks 3 = [1, 2, 3] := by decide
example : (ranks 50).length = 50 := by decide
example : project [⟨1, true⟩, ⟨2, false⟩, ⟨3, true⟩] = [⟨1, true⟩, ⟨3, true⟩] := by decide

end Searchcli
