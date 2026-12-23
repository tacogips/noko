/-!
Pure comparisons of the definition read decision in `decision.odin` and
`describe.odin`. Storage, parsing and encoding are outside this proof.
-/
namespace WorkflowDescription

inductive Verb | inspect | usage | status
  deriving DecidableEq, Repr

inductive Scope | auto | user | project
  deriving DecidableEq, Repr

inductive Access | allow | unauthorized | hidden | inactive
  deriving DecidableEq, Repr

structure Facts where
  read : Bool
  source : Bool
  found : Bool
  sameAuthority : Bool
  sameId : Bool
  current : Bool
  active : Bool
  scope : Scope
  verb : Verb

/-- The same guard precedence as the production `decide`. -/
def access (f : Facts) : Access :=
  if (f.read && f.source) = false then .unauthorized
  else if f.scope ≠ .auto then .hidden
  else if (f.found && f.sameAuthority && f.sameId && f.current) = false then .hidden
  else if f.verb ≠ .status ∧ f.active = false then .inactive
  else .allow

theorem allow_iff (f : Facts) :
    access f = .allow ↔
      f.read = true ∧ f.source = true ∧ f.scope = .auto ∧ f.found = true ∧
      f.sameAuthority = true ∧ f.sameId = true ∧ f.current = true ∧
      (f.verb = .status ∨ f.active = true) := by
  obtain ⟨r, s, fo, a, i, c, ac, sc, v⟩ := f
  cases r <;> cases s <;> cases fo <;> cases a <;> cases i <;> cases c <;> cases ac <;>
    cases sc <;> cases v <;> decide

/-- Content and policy checks run only after an allowed access. -/
def succeeds (f : Facts) (validData validPolicy : Bool) : Bool :=
  decide (access f = .allow) && validData && validPolicy

theorem succeeds_iff (f : Facts) (d p : Bool) :
    succeeds f d p = true ↔ access f = .allow ∧ d = true ∧ p = true := by
  unfold succeeds
  rw [Bool.and_eq_true, Bool.and_eq_true, decide_eq_true_iff]
  exact and_assoc

theorem rights_precede_existence (f : Facts) (h : (f.read && f.source) = false) :
    access f = .unauthorized := by
  unfold access
  rw [ite_eq_left h]

structure Stored where
  active : Bool
  sequence : Nat
  digest : Nat

structure Report where
  active : Bool
  revision : Nat
  digest : Nat

def statusReport (s : Stored) : Report := ⟨s.active, s.sequence, s.digest⟩

theorem status_preserves (s : Stored) :
    (statusReport s).active = s.active ∧ (statusReport s).revision = s.sequence ∧
      (statusReport s).digest = s.digest := ⟨rfl, rfl, rfl⟩

def observe (s : Stored) (f : Facts) : Stored × Access := (s, access f)

theorem observe_leaves_state (s : Stored) (f : Facts) : (observe s f).1 = s := rfl

def healthy : Facts := ⟨true, true, true, true, true, true, true, .auto, .usage⟩

example : access healthy = .allow := by decide
example : access { healthy with active := false } = .inactive := by decide
example : access { healthy with active := false, verb := .status } = .allow := by decide
example : access { healthy with scope := .user } = .hidden := by decide
example : access { healthy with sameAuthority := false } = .hidden := by decide
example : access { healthy with source := false, found := false } = .unauthorized := by decide

end WorkflowDescription
