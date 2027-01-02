-- Revision obligations of one workflow instance key
-- (docs/migration/noko-instances-graphql.md, "Acceptance after approval").
--
-- This covers the abstract transition of odin/instances/decision. Accepted writes
-- strictly advance the selected key within the bound and keep every other key.
-- A denial is identity. An earlier revision never succeeds again, also after
-- delete and recreate. Publication and transport are tested natively. Every
-- theorem has a complete proof and adds no assumptions.

namespace WorkflowInstances

inductive Status where
  | unused
  | live
  | deleted
  deriving DecidableEq

structure Record where
  status : Status
  revision : Nat
  deriving DecidableEq

inductive Verb where
  | create
  | update
  | remove
  deriving DecidableEq

def allowed : Verb → Status → Bool
  | .create, .live => false
  | .create, _ => true
  | _, .live => true
  | _, _ => false

def afterStatus : Verb → Status
  | .create => .live
  | .update => .live
  | .remove => .deleted

def guardOk (maxRev maxKeys : Nat) (r : Record) (v : Verb) (expected keys : Nat) : Bool :=
  allowed v r.status && decide (expected = r.revision) && decide (r.revision < maxRev)
    && (decide (r.status ≠ Status.unused) || decide (keys < maxKeys))

def step (maxRev maxKeys : Nat) (r : Record) (v : Verb) (expected keys : Nat) : Option Record :=
  if guardOk maxRev maxKeys r v expected keys then some ⟨afterStatus v, r.revision + 1⟩ else none

theorem accepted_advances (M K : Nat) (r n : Record) (v : Verb) (e k : Nat)
    (h : step M K r v e k = some n) :
    n.revision = r.revision + 1 ∧ n.revision ≤ M ∧ e = r.revision := by
  unfold step at h
  split at h
  next g =>
    simp only [guardOk, Bool.and_eq_true, decide_eq_true_eq] at g
    obtain ⟨⟨⟨_, he⟩, hlt⟩, _⟩ := g
    cases h
    exact ⟨rfl, hlt, he⟩
  next => cases h

theorem stale_rejected (M K : Nat) (r : Record) (v : Verb) (e k : Nat)
    (h : e ≠ r.revision) : step M K r v e k = none := by
  unfold step
  split
  next g =>
    simp only [guardOk, Bool.and_eq_true, decide_eq_true_eq] at g
    exact absurd g.1.1.2 h
  next => rfl

abbrev Store := Nat → Record

def commit (M K : Nat) (s : Store) (key : Nat) (v : Verb) (e keys : Nat) : Store :=
  match step M K (s key) v e keys with
  | some n => fun k => if k = key then n else s k
  | none => s

theorem other_keys_preserved (M K : Nat) (s : Store) (key other : Nat) (v : Verb) (e keys : Nat)
    (h : other ≠ key) : commit M K s key v e keys other = s other := by
  cases hs : step M K (s key) v e keys with
  | none => simp only [commit, hs]
  | some n => simp only [commit, hs, h, ite_false]

theorem denial_is_identity (M K : Nat) (s : Store) (key : Nat) (v : Verb) (e keys : Nat)
    (h : step M K (s key) v e keys = none) : commit M K s key v e keys = s := by
  simp [commit, h]

theorem revision_monotone (M K : Nat) (s : Store) (key other : Nat) (v : Verb) (e keys : Nat) :
    (s other).revision ≤ (commit M K s key v e keys other).revision := by
  cases hs : step M K (s key) v e keys with
  | none =>
    simp only [commit, hs]
    exact Nat.le_refl _
  | some n =>
    by_cases hk : other = key
    · have h1 := (accepted_advances _ _ _ _ _ _ _ hs).1
      simp only [commit, hs, hk, ite_true]
      rw [h1]
      exact Nat.le_succ _
    · simp only [commit, hs, hk, ite_false]
      exact Nat.le_refl _

structure Request where
  key : Nat
  verb : Verb
  expected : Nat
  keys : Nat

def history (M K : Nat) (s : Store) : List Request → Store
  | [] => s
  | o :: rest => history M K (commit M K s o.key o.verb o.expected o.keys) rest

theorem history_monotone (M K : Nat) (ops : List Request) :
    ∀ (s : Store) (k : Nat), (s k).revision ≤ (history M K s ops k).revision := by
  induction ops with
  | nil => intro s k; exact Nat.le_refl _
  | cons o rest ih =>
    intro s k
    exact Nat.le_trans (revision_monotone M K s o.key k o.verb o.expected o.keys) (ih _ k)

/-- Any history, including delete and recreate, keeps an earlier revision stale. -/
theorem earlier_revision_never_succeeds (M K : Nat) (s : Store) (ops : List Request) (k old keys : Nat)
    (v : Verb) (h : old < (s k).revision) :
    step M K (history M K s ops k) v old keys = none := by
  apply stale_rejected
  have := history_monotone M K ops s k
  omega

/-- A counterexample. Restarting at one on recreate lets an old writer succeed. -/
def resetStep (r : Record) (v : Verb) (expected : Nat) : Option Record :=
  if allowed v r.status && decide (expected = r.revision) then
    some ⟨afterStatus v, if v = Verb.create then 1 else r.revision + 1⟩
  else none

example : resetStep ⟨.deleted, 3⟩ .create 3 = some ⟨.live, 1⟩ := by decide
example : (resetStep ⟨.live, 1⟩ .update 1).isSome = true := by decide

-- Zero and maximum bounds.
example : step 0 4096 ⟨.unused, 0⟩ .create 0 0 = none := by decide
example : step 5 0 ⟨.unused, 0⟩ .create 0 0 = none := by decide
example : step 5 1 ⟨.unused, 0⟩ .create 0 1 = none := by decide
example : step 5 4 ⟨.live, 5⟩ .update 5 1 = none := by decide
example : step 5 1 ⟨.deleted, 4⟩ .create 4 1 = some ⟨.live, 5⟩ := by decide

end WorkflowInstances
