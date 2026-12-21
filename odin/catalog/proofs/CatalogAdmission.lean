import Std

-- Catalog admission decision rule (docs/migration/noko-catalog-admission.md, gate 4).
--
-- This proves the decision rule only. It models the order of checks in
-- planhost.open_inputs, planhost.admit_inputs, catalog.compile_candidate_inputs,
-- catalog.admit_selection and the guarded review-run route. The compiler, the
-- store, the transport and process effects are outside this file. The Quint
-- model odin/catalog/admission.qnt and the replay under tests/catalog_admission
-- relate the same rule to production code.
--
-- No holes, no admitted goals, no native evaluation and no added axioms.

namespace CatalogAdmission

set_option maxRecDepth 100000

inductive Op where
  | register | reopen | validate | update | run | review
  deriving DecidableEq

inductive Route where
  | definition | execution | review
  deriving DecidableEq

-- Verdicts follow the production denial order: binding, role, dependency, agent
-- and then a surplus permission. Conflict, grant and shape come from the
-- selection compare and the guarded review route.
inductive Verdict where
  | ok | binding | role | dependency | agent | surplus | conflict | grant | shape
  deriving DecidableEq

-- Every operation has exactly one route. Only run and review execute.
def route : Op → Route
  | .register => .definition
  | .reopen => .definition
  | .validate => .definition
  | .update => .definition
  | .run => .execution
  | .review => .review

-- A profile is what flowplan.admit receives. Only the roles and the agent bit
-- matter here. Permissions always come from the request.
structure Profile where
  reviewer : Bool
  agent : Bool

-- planhost.definition_caps: private to definition checking, never executable.
def definitionProfile : Profile := { reviewer := true, agent := true }

-- planhost.runtime_caps: local roles only, the agent bit is the validated grant.
def runtimeProfile (grant : Bool) : Profile := { reviewer := false, agent := grant }

-- planhost.review_caps: the only profile that adds Reviewer to execution.
def reviewProfile : Profile := { reviewer := true, agent := true }

-- The profile an operation executes under. Definition operations never execute,
-- so their entry only names the definition profile.
def executionProfile : Op → Bool → Profile
  | .run, grant => runtimeProfile grant
  | .review, _ => reviewProfile
  | _, _ => definitionProfile

structure Plan where
  agent : Bool
  reviewer : Bool

-- Any agent step, including a reviewer step, can start work.
def Plan.launches (p : Plan) : Bool := p.agent || p.reviewer

-- Facts derived from the supplied bindings and permissions.
-- bound: the bindings match the declared parameters.
-- covered: every effective requirement is among the supplied permissions.
-- exact: every supplied permission is an effective requirement.
structure Given where
  bound : Bool
  covered : Bool
  exact : Bool

def admit (prof : Profile) (p : Plan) (g : Given) : Verdict :=
  if !g.bound then .binding
  else if p.reviewer && !prof.reviewer then .role
  else if !g.covered then .dependency
  else if p.launches && !prof.agent then .agent
  else if !g.exact then .surplus
  else .ok

structure Request where
  op : Op
  plan : Plan
  given : Given
  same : Bool
  grant : Bool
  shape : Bool

structure Outcome where
  verdict : Verdict
  issue : Bool
  deriving DecidableEq

def definitionOutcome (r : Request) : Outcome :=
  { verdict := admit definitionProfile r.plan r.given, issue := false }

-- Selection admits the definition, compares the resolved instance and only then
-- re-admits under the independent runtime profile.
def runOutcome (r : Request) : Outcome :=
  match admit definitionProfile r.plan r.given with
  | .ok =>
    if r.same then
      { verdict := admit (runtimeProfile r.grant) r.plan r.given,
        issue := decide (admit (runtimeProfile r.grant) r.plan r.given = Verdict.ok) && r.plan.launches }
    else
      { verdict := .conflict, issue := false }
  | v => { verdict := v, issue := false }

-- The guard order is grant, admission, then the five step shape.
def reviewOutcome (r : Request) : Outcome :=
  if r.grant then
    match admit reviewProfile r.plan r.given with
    | .ok =>
      if r.shape then
        { verdict := .ok, issue := r.plan.launches }
      else
        { verdict := .shape, issue := false }
    | v => { verdict := v, issue := false }
  else
    { verdict := .grant, issue := false }

def judge (r : Request) : Outcome :=
  match r.op with
  | .register => definitionOutcome r
  | .reopen => definitionOutcome r
  | .validate => definitionOutcome r
  | .update => definitionOutcome r
  | .run => runOutcome r
  | .review => reviewOutcome r

-- Argument order: op, agent, reviewer, bound, covered, exact, same, grant, shape.
def req (op : Op) (agent reviewer bound covered exact same grant shape : Bool) : Request :=
  { op := op,
    plan := { agent := agent, reviewer := reviewer },
    given := { bound := bound, covered := covered, exact := exact },
    same := same, grant := grant, shape := shape }

def allOps : List Op := [.register, .reopen, .validate, .update, .run, .review]
def definitionOps : List Op := [.register, .reopen, .validate, .update]

theorem allOps_complete (op : Op) : op ∈ allOps := by
  cases op <;> decide

theorem definition_ops_have_definition_route :
    ∀ op ∈ definitionOps, route op = Route.definition := by
  decide

-- Every request is some `req`, so quantifying over the nine parts covers all inputs.
theorem request_is_req (r : Request) :
    ∃ op a b c d e f g h, r = req op a b c d e f g h := by
  obtain ⟨op, ⟨a, b⟩, ⟨c, d, e⟩, f, g, h⟩ := r
  exact ⟨op, a, b, c, d, e, f, g, h, rfl⟩

-- Definition operations never issue, whatever the grant says.
theorem definition_ops_never_issue :
    ∀ op ∈ definitionOps, ∀ a b c d e f g h : Bool,
      (judge (req op a b c d e f g h)).issue = false := by
  decide

-- An issue needs an execution route.
theorem issue_implies_execution_route_aux :
    ∀ op ∈ allOps, ∀ a b c d e f g h : Bool,
      (judge (req op a b c d e f g h)).issue = true →
        route op = Route.execution ∨ route op = Route.review := by
  decide

theorem issue_implies_execution_route (op : Op) :
    ∀ a b c d e f g h : Bool,
      (judge (req op a b c d e f g h)).issue = true →
        route op = Route.execution ∨ route op = Route.review :=
  issue_implies_execution_route_aux op (allOps_complete op)

-- An issue needs successful runtime admission under the independent profile and
-- a valid grant. Run also needs the definition and the same resolved instance.
-- Review also needs its shape.
theorem issue_needs_admission_and_grant_aux :
    ∀ op ∈ allOps, ∀ a b c d e f g h : Bool,
      (judge (req op a b c d e f g h)).issue = true →
        g = true ∧
        admit (executionProfile op g) ⟨a, b⟩ ⟨c, d, e⟩ = Verdict.ok ∧
        (op = Op.run → admit definitionProfile ⟨a, b⟩ ⟨c, d, e⟩ = Verdict.ok ∧ f = true) ∧
        (op = Op.review → h = true) := by
  decide

theorem issue_needs_admission_and_grant (op : Op) :
    ∀ a b c d e f g h : Bool,
      (judge (req op a b c d e f g h)).issue = true →
        g = true ∧
        admit (executionProfile op g) ⟨a, b⟩ ⟨c, d, e⟩ = Verdict.ok ∧
        (op = Op.run → admit definitionProfile ⟨a, b⟩ ⟨c, d, e⟩ = Verdict.ok ∧ f = true) ∧
        (op = Op.review → h = true) :=
  issue_needs_admission_and_grant_aux op (allOps_complete op)

-- Reviewer execution implies the guarded review route with grant and shape.
theorem reviewer_issue_needs_guarded_review_aux :
    ∀ op ∈ allOps, ∀ a c d e f g h : Bool,
      (judge (req op a true c d e f g h)).issue = true →
        op = Op.review ∧ h = true ∧ g = true := by
  decide

theorem reviewer_issue_needs_guarded_review (op : Op) :
    ∀ a c d e f g h : Bool,
      (judge (req op a true c d e f g h)).issue = true →
        op = Op.review ∧ h = true ∧ g = true :=
  reviewer_issue_needs_guarded_review_aux op (allOps_complete op)

-- Ordinary execution never admits a Reviewer step.
theorem ordinary_run_denies_reviewer :
    ∀ a c d e f g h : Bool,
      (judge (req Op.run a true c d e f g h)).verdict ≠ Verdict.ok := by
  decide

-- An agent step without a grant is denied and issues nothing, off the taken
-- branch too, because admission looks at every step.
theorem run_without_grant_denies_agents :
    ∀ a b c d e f h : Bool, (a || b) = true →
      (judge (req Op.run a b c d e f false h)).verdict ≠ Verdict.ok ∧
      (judge (req Op.run a b c d e f false h)).issue = false := by
  decide

-- Definition admission accepts agent and reviewer syntax apart from any grant.
theorem definition_admits_agent_syntax :
    ∀ op ∈ definitionOps, ∀ a b f g h : Bool,
      (judge (req op a b true true true f g h)).verdict = Verdict.ok := by
  decide

-- Success needs bound parameters and exactly the effective permissions.
theorem ok_needs_exact_inputs :
    ∀ op ∈ allOps, ∀ a b c d e f g h : Bool,
      (judge (req op a b c d e f g h)).verdict = Verdict.ok →
        c = true ∧ d = true ∧ e = true := by
  decide

-- A changed resolved instance is a conflict and never issues.
theorem changed_instance_conflicts :
    ∀ a b d e g h : Bool,
      (judge (req Op.run a b true d e false g h)).issue = false := by
  decide

theorem issue_implies_ok (r : Request) :
    (judge r).issue = true → (judge r).verdict = Verdict.ok := by
  have key : ∀ op ∈ allOps, ∀ a b c d e f g h : Bool,
      (judge (req op a b c d e f g h)).issue = true →
        (judge (req op a b c d e f g h)).verdict = Verdict.ok := by
    decide
  obtain ⟨op, ⟨a, b⟩, ⟨c, d, e⟩, f, g, h⟩ := r
  exact key op (allOps_complete op) a b c d e f g h

-- Counters. Only register and update commit. Nothing carries a grant.
structure State where
  writes : Nat
  issues : Nat

def commits : Op → Bool
  | .register => true
  | .update => true
  | _ => false

def next (s : State) (r : Request) : State :=
  { writes := if commits r.op && decide ((judge r).verdict = Verdict.ok) then s.writes + 1 else s.writes,
    issues := if (judge r).issue then s.issues + 1 else s.issues }

theorem refusal_keeps_state (s : State) (r : Request)
    (h : (judge r).verdict ≠ Verdict.ok) : next s r = s := by
  have hi : (judge r).issue = false := by
    cases hx : (judge r).issue with
    | false => rfl
    | true => exact absurd (issue_implies_ok r hx) h
  cases s
  simp [next, h, hi]

theorem reads_never_write (s : State) (r : Request)
    (h : commits r.op = false) : (next s r).writes = s.writes := by
  simp [next, h]

theorem grant_does_not_carry (s t : State) (r : Request) :
    (next s r).issues - s.issues = (next t r).issues - t.issues := by
  unfold next
  by_cases hc : (judge r).issue = true <;> simp [hc]

-- Positive witnesses over the decision function itself.
theorem witness_definition_admits_reviewer_gate :
    judge (req Op.register true true true true true true false false) = ⟨Verdict.ok, false⟩ := by
  decide

theorem witness_granted_run_issues :
    judge (req Op.run true false true true true true true false) = ⟨Verdict.ok, true⟩ := by
  decide

theorem witness_denied_launch :
    judge (req Op.run true false true true true true false false) = ⟨Verdict.agent, false⟩ := by
  decide

theorem witness_denied_dependency :
    judge (req Op.validate false false true false true true false false) = ⟨Verdict.dependency, false⟩ := by
  decide

theorem witness_surplus_permission :
    judge (req Op.validate false false true true false true false false) = ⟨Verdict.surplus, false⟩ := by
  decide

theorem witness_changed_instance :
    judge (req Op.run true false true true true false true false) = ⟨Verdict.conflict, false⟩ := by
  decide

theorem witness_ordinary_reviewer_denied :
    judge (req Op.run true true true true true true true false) = ⟨Verdict.role, false⟩ := by
  decide

theorem witness_accepted_review :
    judge (req Op.review true true true true true true true true) = ⟨Verdict.ok, true⟩ := by
  decide

theorem witness_review_without_grant :
    judge (req Op.review true true true true true true false true) = ⟨Verdict.grant, false⟩ := by
  decide

theorem witness_review_wrong_shape :
    judge (req Op.review true false true true true true true false) = ⟨Verdict.shape, false⟩ := by
  decide

end CatalogAdmission
