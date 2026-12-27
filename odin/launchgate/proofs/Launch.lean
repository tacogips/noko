-- Obligations of `noko workflow serve --launch`
-- (docs/migration/noko-graphql-launch.md, "Checked invariant and failure").
--
-- An independent transition relation over the listener state. It does not
-- import or copy production code. The links to production are the exhaustive
-- and vector tests in odin/launchgate/launchgate_test.odin and the Quint replay
-- through lg_*. Owner exclusion, observed equality and persistence are premises
-- of the host facts. No `sorry`, no admits, no added axioms.

namespace LaunchGate

-- Phase codes: 0 new, 1 prepared, 2 published, 3 committed, 4 invalidated,
-- 5 settled, 6 dead. Flags are 0 or 1. Plain Nat codes keep every obligation
-- linear so that omega closes each step.
structure S where
  phase : Nat
  rights : Nat
  published : Nat
  everCommitted : Nat
  everInvalidated : Nat
  claimed : Nat
  starts : Nat
  rival : Nat

def init : S :=
  { phase := 0, rights := 0, published := 0, everCommitted := 0,
    everInvalidated := 0, claimed := 0, starts := 0, rival := 0 }

inductive Step : S → S → Prop where
  | prepare (s : S) : s.phase = 0 →
      Step s { s with phase := 1 }
  | prepareFail (s : S) : s.phase = 0 →
      Step s { s with phase := 5 }
  | publish (s : S) : s.phase = 1 →
      Step s { s with phase := 2, rights := 1, published := 1 }
  | publishFail (s : S) : s.phase = 1 →
      Step s { s with phase := 4, everInvalidated := 1 }
  | commit (s : S) : s.phase = 2 → s.rights = 1 → s.claimed = 0 →
      Step s { s with phase := 3, rights := 0, everCommitted := 1 }
  | invalidate (s : S) : s.phase = 2 →
      Step s { s with phase := 4, rights := 0, everInvalidated := 1 }
  | create (s : S) : s.phase = 3 → s.starts = 0 → s.claimed = 0 →
      Step s { s with claimed := 1, starts := 1 }
  | lose (s : S) : s.phase = 3 → s.claimed = 1 →
      Step s { s with phase := 5 }
  | rival (s : S) : s.claimed = 0 →
      Step s { s with claimed := 1, rival := 1 }
  | settle (s : S) : s.phase = 3 ∨ s.phase = 4 →
      Step s { s with phase := 5 }
  | die (s : S) :
      Step s { s with phase := 6, rights := 0 }

inductive Reach : S → Prop where
  | start : Reach init
  | next (s t : S) : Reach s → Step s t → Reach t

/-- The checked invariant. -/
def Inv (s : S) : Prop :=
  s.rights ≤ 1 ∧
  s.published ≤ 1 ∧ s.everCommitted ≤ 1 ∧ s.everInvalidated ≤ 1 ∧ s.claimed ≤ 1 ∧
  (s.rights = 1 → s.phase = 2 ∧ s.published = 1) ∧
  s.starts + s.rival ≤ 1 ∧
  (s.claimed = 0 → s.starts = 0 ∧ s.rival = 0) ∧
  (s.starts = 1 → s.everCommitted = 1) ∧
  (s.everCommitted = 1 → s.everInvalidated = 0 ∧ s.published = 1) ∧
  (s.phase = 3 → s.everCommitted = 1) ∧
  (s.phase = 4 → s.rights = 0 ∧ s.starts = 0) ∧
  (s.phase ≤ 2 → s.everInvalidated = 0 ∧ s.everCommitted = 0) ∧
  (s.phase = 0 → s.published = 0 ∧ s.rights = 0) ∧
  (s.phase = 1 → s.published = 0 ∧ s.rights = 0) ∧
  (s.everInvalidated = 1 → s.starts = 0)

theorem init_inv : Inv init := by
  simp [Inv, init]

theorem step_inv (s t : S) (h : Step s t) (hs : Inv s) : Inv t := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14, h15, h16⟩ := hs
  cases h <;> unfold Inv <;> try dsimp only
  all_goals
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;>
      intros <;> omega

theorem reach_inv (s : S) (h : Reach s) : Inv s := by
  induction h with
  | start => exact init_inv
  | next s t _ hstep ih => exact step_inv s t hstep ih

/-- A commit implies earlier publication, so a right existed and was never invalidated. -/
theorem commit_implies_published (s : S) (h : Reach s) (hc : s.everCommitted = 1) :
    s.published = 1 ∧ s.everInvalidated = 0 := by
  have := reach_inv s h
  simp only [Inv] at this
  omega

/-- Earlier invalidation excludes commit. -/
theorem invalidated_excludes_commit (s : S) (h : Reach s) (hi : s.everInvalidated = 1) :
    s.everCommitted = 0 := by
  have := reach_inv s h
  simp only [Inv] at this
  omega

/-- A retained claim permits at most one start across both contenders. -/
theorem at_most_one_start (s : S) (h : Reach s) : s.starts + s.rival ≤ 1 := by
  have := reach_inv s h
  simp only [Inv] at this
  omega

/-- A start implies a commit. -/
theorem start_implies_commit (s : S) (h : Reach s) (hs : s.starts = 1) : s.everCommitted = 1 := by
  have := reach_inv s h
  simp only [Inv] at this
  omega

/-- An invalidated listener never starts. -/
theorem invalidated_never_starts (s : S) (h : Reach s) (hi : s.everInvalidated = 1) :
    s.starts = 0 := by
  have := reach_inv s h
  simp only [Inv] at this
  omega

/-- A live right exists only while published. -/
theorem right_only_published (s : S) (h : Reach s) (hr : s.rights = 1) :
    s.phase = 2 := by
  have := reach_inv s h
  simp only [Inv] at this
  omega

/-- The commit decision from measured facts. -/
def commitAllowed (valid stop claimed intent owner unused live : Bool) : Bool :=
  valid && !stop && !claimed && intent && owner && unused && live

theorem commit_needs_every_fact (valid stop claimed i o u l : Bool)
    (h : commitAllowed valid stop claimed i o u l = true) :
    valid = true ∧ stop = false ∧ claimed = false ∧ i = true ∧ o = true ∧ u = true ∧ l = true := by
  cases valid <;> cases stop <;> cases claimed <;> cases i <;> cases o <;> cases u <;> cases l <;>
    simp_all [commitAllowed]

theorem any_missing_fact_refuses (valid stop claimed i o u l : Bool)
    (h : valid = false ∨ stop = true ∨ claimed = true ∨ i = false ∨ o = false ∨ u = false ∨ l = false) :
    commitAllowed valid stop claimed i o u l = false := by
  rcases h with h | h | h | h | h | h | h <;> subst h <;> simp [commitAllowed]

structure CatalogFacts where
  read : Bool
  source : Bool
  launch : Bool
  ownerPair : Bool
  currentKey : Bool
  active : Bool
  revision : Bool
  instanceInputs : Bool
  request : Bool

def CatalogFacts.present (c : CatalogFacts) : Bool :=
  c.read && c.source && c.launch && c.ownerPair && c.currentKey && c.active &&
    c.revision && c.instanceInputs && c.request

def CatalogFacts.All (c : CatalogFacts) : Prop :=
  c.read = true ∧ c.source = true ∧ c.launch = true ∧ c.ownerPair = true ∧
    c.currentKey = true ∧ c.active = true ∧ c.revision = true ∧
    c.instanceInputs = true ∧ c.request = true

theorem catalog_present_iff (c : CatalogFacts) : c.present = true ↔ c.All := by
  simp [CatalogFacts.present, CatalogFacts.All, Bool.and_eq_true, and_assoc]

def catalogAllowed (valid stop claimed i o u l : Bool) (c : CatalogFacts) : Bool :=
  commitAllowed valid stop claimed (i && c.present) o u l

theorem catalog_needs_every_fact (valid stop claimed i o u l : Bool) (c : CatalogFacts)
    (h : catalogAllowed valid stop claimed i o u l c = true) :
    (valid = true ∧ stop = false ∧ claimed = false ∧ i = true ∧
      o = true ∧ u = true ∧ l = true) ∧ c.All := by
  obtain ⟨hv, hs, hc, hi, ho, hu, hl⟩ :=
    commit_needs_every_fact valid stop claimed (i && c.present) o u l h
  have both : i = true ∧ c.present = true := by simpa using hi
  exact ⟨⟨hv, hs, hc, both.1, ho, hu, hl⟩, (catalog_present_iff c).mp both.2⟩

theorem catalog_present_reduces (valid stop claimed i o u l : Bool) (c : CatalogFacts)
    (h : c.All) : catalogAllowed valid stop claimed i o u l c = commitAllowed valid stop claimed i o u l := by
  simp [catalogAllowed, (catalog_present_iff c).mpr h]

theorem catalog_missing_fact_refuses (valid stop claimed i o u l : Bool) (c : CatalogFacts)
    (h : c.read = false ∨ c.source = false ∨ c.launch = false ∨ c.ownerPair = false ∨
      c.currentKey = false ∨ c.active = false ∨ c.revision = false ∨
      c.instanceInputs = false ∨ c.request = false) :
    catalogAllowed valid stop claimed i o u l c = false := by
  have missing : c.present = false := by
    rcases h with h | h | h | h | h | h | h | h | h <;> simp [CatalogFacts.present, h]
  exact any_missing_fact_refuses valid stop claimed (i && c.present) o u l
    (Or.inr (Or.inr (Or.inr (Or.inl (by simp [missing])))))

-- Borrow authentication is a premise. Reach supplies the published state,
-- and the rank of the claim is governed by the existing transition relation.
theorem catalog_commit_reachable (s : S) (r : Reach s)
    (phase : s.phase = 2) (right : s.rights = 1) (free : s.claimed = 0)
    (stop i o u l : Bool) (c : CatalogFacts)
    (h : catalogAllowed true stop false i o u l c = true) :
    let t := { s with phase := 3, rights := 0, everCommitted := 1 }
    c.All ∧ Reach t ∧ t.starts + t.rival ≤ 1 := by
  dsimp only
  have reach := Reach.next _ _ r (Step.commit s phase right free)
  exact ⟨(catalog_needs_every_fact true stop false i o u l c h).2,
    reach, at_most_one_start { s with phase := 3, rights := 0, everCommitted := 1 } reach⟩

theorem catalog_refusal_invalidates (s : S) (r : Reach s) (phase : s.phase = 2)
    (stop claimed i o u l : Bool) (c : CatalogFacts)
    (_ : catalogAllowed true stop claimed i o u l c = false) :
    let t := { s with phase := 4, rights := 0, everInvalidated := 1 }
    Reach t ∧ t.everCommitted = 0 ∧ t.starts = 0 := by
  dsimp only
  have reach := Reach.next _ _ r (Step.invalidate s phase)
  exact ⟨reach, invalidated_excludes_commit { s with phase := 4, rights := 0, everInvalidated := 1 } reach rfl, invalidated_never_starts { s with phase := 4, rights := 0, everInvalidated := 1 } reach rfl⟩

def catalogWitness : CatalogFacts := ⟨true, true, true, true, true, true, true, true, true⟩

example : catalogAllowed true false false true true true true catalogWitness = true := by decide
example :
    Reach { init with phase := 3, published := 1, everCommitted := 1, claimed := 1, starts := 1 } := by
  have p := Reach.next _ _ Reach.start (Step.prepare init rfl)
  have q := Reach.next _ _ p (Step.publish { init with phase := 1 } rfl)
  have c := (catalog_commit_reachable _ q rfl rfl rfl false true true true true catalogWitness (by decide)).2.1
  exact Reach.next _ _ c (Step.create { init with phase := 3, published := 1, everCommitted := 1 } rfl rfl rfl)

-- Executable vectors, shared with the native tests.
example : commitAllowed true false false true true true true = true := by decide
example : commitAllowed true false false false true true true = false := by decide
example : commitAllowed true false false true false true true = false := by decide
example : commitAllowed true false true true true true true = false := by decide
example : commitAllowed true true false true true true true = false := by decide
example : commitAllowed false false false true true true true = false := by decide

/-- The effective step limit of a compiled plan is bounded by both operands. -/
def effective (k maxIssues : Nat) : Nat := min k maxIssues

theorem effective_le_request (k m : Nat) : effective k m ≤ k := Nat.min_le_left k m
theorem effective_le_ceiling (k m : Nat) : effective k m ≤ m := Nat.min_le_right k m

example : effective 5 3 = 3 := by decide
example : effective 2 3 = 2 := by decide

end LaunchGate
