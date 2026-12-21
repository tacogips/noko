-- Proofs for the pure decisions of `odin/retrieval` (see contract.md):
--   1. Eligibility is sound and complete: exactly the tasks that are in a
--      granted topic, selected and individually granted are projected, and
--      adding ineligible decoys changes nothing. A revoked grant projects
--      nothing.
--   2. A successful guarded publication implies exact freshness of the built
--      generation (authority incarnation, u64 version, principal, epoch,
--      exact permissions and view), the current uninterrupted complete
--      attempt, and it sets the watermark and the live handle together.
--   3. A failed publication leaves watermark and live handle unchanged.
--   4. A successful return implies the fresh generation equals the published
--      watermark exactly.
-- Success witnesses and independent mismatches (epoch, permissions,
-- incarnation, a version that agrees in its low 32 bits, interruption,
-- supersession) are decided concretely at the end, so the theorems are not
-- vacuous. Out of scope: Odin compilation, Hako ranking, SQLite, file I/O.
-- No holes, no new axioms.

namespace Retrieval

/-! ## 1. Eligibility -/

structure Task where
  id : Nat
  topic : Nat
  isTask : Bool

structure Grant where
  active : Bool
  topics : List Nat
  tasks : List Nat

def eligible (g : Grant) (sel : Option Nat) (t : Task) : Bool :=
  g.active && t.isTask && g.topics.contains t.topic && g.tasks.contains t.id &&
    (match sel with
     | none => true
     | some s => s == t.topic)

def project (g : Grant) (sel : Option Nat) (ts : List Task) : List Task :=
  ts.filter (eligible g sel)

theorem project_sound (g : Grant) (sel : Option Nat) (ts : List Task) (x : Task)
    (h : x ∈ project g sel ts) : x ∈ ts ∧ eligible g sel x = true := by
  unfold project at h
  exact ⟨(List.mem_filter.mp h).1, (List.mem_filter.mp h).2⟩

theorem project_complete (g : Grant) (sel : Option Nat) (ts : List Task) (x : Task)
    (hx : x ∈ ts) (he : eligible g sel x = true) : x ∈ project g sel ts := by
  unfold project
  exact List.mem_filter.mpr ⟨hx, he⟩

theorem decoys_change_nothing (g : Grant) (sel : Option Nat) (ts ds : List Task)
    (h : ∀ d ∈ ds, eligible g sel d = false) :
    project g sel (ts ++ ds) = project g sel ts := by
  unfold project
  rw [List.filter_append]
  have : ds.filter (eligible g sel) = [] := by
    apply List.filter_eq_nil_iff.mpr
    intro d hd
    simp [h d hd]
  simp [this]

theorem revoked_projects_nothing (g : Grant) (sel : Option Nat) (ts : List Task)
    (h : g.active = false) : project g sel ts = [] := by
  unfold project
  apply List.filter_eq_nil_iff.mpr
  intro x _
  simp [eligible, h]

/-- A comment is indexed only when its parent is readable and it is itself granted. -/
def commentEligible (parentReadable : Bool) (granted : List Nat) (c : Nat) : Bool :=
  parentReadable && granted.contains c

theorem comment_needs_parent (granted : List Nat) (c : Nat) :
    commentEligible false granted c = false := by
  simp [commentEligible]

theorem comment_needs_grant (granted : List Nat) (c : Nat) (h : granted.contains c = false) :
    commentEligible true granted c = false := by
  unfold commentEligible
  rw [h]
  try rfl

/-! ## 2-4. Publication and return -/

structure Gen where
  inc : Nat
  ver : Nat
  epoch : Nat
  principal : Nat
  perms : List Nat
  view : Nat
  deriving DecidableEq

structure Machine where
  attempt : Nat
  interrupted : Bool
  mark : Option Gen
  handle : Option Gen

def verdict (m : Machine) (attempt : Nat) (complete : Bool) (built fresh : Gen)
    (cancelled : Bool) : Bool :=
  !m.interrupted && !cancelled && complete && attempt == m.attempt && decide (built = fresh)

def publish (m : Machine) (attempt : Nat) (complete : Bool) (built fresh : Gen)
    (cancelled : Bool) : Machine × Bool :=
  if verdict m attempt complete built fresh cancelled then
    ({ m with mark := some built, handle := some built }, true)
  else (m, false)

def returnOk (m : Machine) (fresh : Gen) : Bool :=
  match m.mark with
  | some w => decide (w = fresh)
  | none => false

theorem publish_success_is_fresh (m : Machine) (a : Nat) (c : Bool) (b f : Gen) (x : Bool)
    (h : (publish m a c b f x).2 = true) :
    b = f ∧ a = m.attempt ∧ m.interrupted = false ∧ x = false ∧ c = true := by
  by_cases hv : verdict m a c b f x = true
  · simp [verdict] at hv
    rcases hv with ⟨⟨⟨⟨h1, h2⟩, h3⟩, h4⟩, h5⟩
    exact ⟨h5, h4, h1, h2, h3⟩
  · simp [publish, hv] at h

theorem publish_success_sets_both (m : Machine) (a : Nat) (c : Bool) (b f : Gen) (x : Bool)
    (h : (publish m a c b f x).2 = true) :
    (publish m a c b f x).1.mark = some b ∧ (publish m a c b f x).1.handle = some b := by
  by_cases hv : verdict m a c b f x = true
  · simp [publish, hv]
  · simp [publish, hv] at h

theorem publish_failure_preserves (m : Machine) (a : Nat) (c : Bool) (b f : Gen) (x : Bool)
    (h : (publish m a c b f x).2 = false) : (publish m a c b f x).1 = m := by
  by_cases hv : verdict m a c b f x = true
  · simp [publish, hv] at h
  · simp [publish, hv]

/-- The watermark and the live handle never diverge. -/
theorem publish_keeps_mark_eq_handle (m : Machine) (a : Nat) (c : Bool) (b f : Gen) (x : Bool)
    (inv : m.mark = m.handle) : (publish m a c b f x).1.mark = (publish m a c b f x).1.handle := by
  by_cases hv : verdict m a c b f x = true
  · simp [publish, hv]
  · simp [publish, hv, inv]

theorem return_implies_exact (m : Machine) (f : Gen) (h : returnOk m f = true) :
    m.mark = some f := by
  cases hm : m.mark with
  | none => simp [returnOk, hm] at h
  | some w =>
    simp [returnOk, hm] at h
    simp [h]

/-- A mismatch in any single component refuses the return. -/
theorem return_refuses_mismatch (m : Machine) (w f : Gen) (hm : m.mark = some w) (hne : w ≠ f) :
    returnOk m f = false := by
  simp [returnOk, hm, hne]

/-! ## Witnesses: successes and independent mismatches are decided -/

def base : Gen := { inc := 1, ver := 5, epoch := 1, principal := 7, perms := [1, 2], view := 0 }
def fresh0 : Machine := { attempt := 1, interrupted := false, mark := none, handle := none }

example : (publish fresh0 1 true base base false).2 = true := by decide
example : (publish fresh0 1 true base base false).1.mark = some base := by decide
example : (publish fresh0 1 true base base false).1.handle = some base := by decide
-- grant changes, each component on its own
example : (publish fresh0 1 true base { base with epoch := 2 } false).2 = false := by decide
example : (publish fresh0 1 true base { base with perms := [1] } false).2 = false := by decide
example : (publish fresh0 1 true base { base with principal := 8 } false).2 = false := by decide
-- another authority incarnation at the same version
example : (publish fresh0 1 true base { base with inc := 2 } false).2 = false := by decide
-- a version that agrees in its low 32 bits
example : (publish fresh0 1 true base { base with ver := 5 + 4294967296 } false).2 = false := by decide
-- interruption, cancellation, an incomplete build and supersession
example : (publish { fresh0 with interrupted := true } 1 true base base false).2 = false := by decide
example : (publish fresh0 1 true base base true).2 = false := by decide
example : (publish fresh0 1 false base base false).2 = false := by decide
example : (publish fresh0 0 true base base false).2 = false := by decide
-- failure leaves the earlier watermark in place
example : (publish { fresh0 with mark := some base, handle := some base } 1 true
    { base with ver := 6 } base false).1.mark = some base := by decide
-- returns
example : returnOk { fresh0 with mark := some base } base = true := by decide
example : returnOk { fresh0 with mark := some base } { base with epoch := 2 } = false := by decide
example : returnOk { fresh0 with mark := some base } { base with perms := [] } = false := by decide
example : returnOk fresh0 base = false := by decide

-- eligibility witnesses
def g1 : Grant := { active := true, topics := [1], tasks := [10, 11] }
example : eligible g1 none { id := 10, topic := 1, isTask := true } = true := by decide
example : eligible g1 none { id := 12, topic := 1, isTask := true } = false := by decide
example : eligible g1 none { id := 10, topic := 2, isTask := true } = false := by decide
example : eligible g1 (some 2) { id := 10, topic := 1, isTask := true } = false := by decide
example : eligible { g1 with active := false } none { id := 10, topic := 1, isTask := true } = false := by decide
example : eligible g1 none { id := 10, topic := 1, isTask := false } = false := by decide

end Retrieval
