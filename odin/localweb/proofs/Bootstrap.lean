-- The bootstrap decision of the loopback web host
-- (docs/migration/noko-web-bootstrap-values.md, "Acceptance after approval").
--
-- `bootstrapDecide` mirrors `bootstrap_decide` in odin/localweb/bootstrap.odin.
-- The `#guard` rows are read by odin/localweb/check.py and run against the
-- production procedure. The theorems assume validated facts. They do not prove
-- I/O, dispatch or JSON. No `sorry`, no admits, no added axioms.

namespace LocalWebBootstrap

inductive Capability where
  | workflows
  | instanceActions
  | workflowEditor
  | workflowEditorWrite
  | workers
  | workersWrite
  deriving DecidableEq

/-- Wire order, which is also the bit order of the Odin set. -/
def Capability.index : Capability → Nat
  | .workflows => 0
  | .instanceActions => 1
  | .workflowEditor => 2
  | .workflowEditorWrite => 3
  | .workers => 4
  | .workersWrite => 5

structure Desired where
  port : UInt16
  enabled : Bool
  revision : UInt64

structure Facts where
  requested : UInt16
  bound : UInt16
  desired : Option Desired
  capabilities : Capability → Bool

structure View where
  configured : UInt16
  bound : UInt16
  enabled : Bool
  revision : Option UInt64
  restart : Bool
  capabilities : Capability → Bool

def configuredOf (f : Facts) : UInt16 :=
  match f.desired with
  | some d => d.port
  | none => f.bound

def enabledOf (f : Facts) : Bool :=
  match f.desired with
  | some d => d.enabled
  | none => true

/-- The desired listener. A disabled configuration desires none. -/
def desiredEndpoint (f : Facts) : Option UInt16 :=
  if enabledOf f then some (configuredOf f) else none

def listenerOk (f : Facts) : Bool :=
  f.bound != 0 && (f.requested == 0 || f.requested == f.bound)

def desiredOk (f : Facts) : Bool :=
  match f.desired with
  | some d => d.port != 0 && d.revision != 0
  | none => true

def consistent (c : Capability → Bool) : Bool :=
  (!c .workflowEditorWrite || c .workflowEditor) && (!c .workersWrite || c .workers)

def valid (f : Facts) : Bool :=
  listenerOk f && desiredOk f && consistent f.capabilities

def viewOf (f : Facts) : View :=
  { configured := configuredOf f
    bound := f.bound
    enabled := enabledOf f
    revision := f.desired.map (fun d => d.revision)
    restart := decide (desiredEndpoint f ≠ some f.bound)
    capabilities := f.capabilities }

def bootstrapDecide (f : Facts) : Option View :=
  if valid f then some (viewOf f) else none

/-- Both wire revision fields carry this one number. -/
def wireRevision (v : View) : UInt64 :=
  v.revision.getD 0

theorem success_is_view (f : Facts) (v : View) (h : bootstrapDecide f = some v) :
    valid f = true ∧ v = viewOf f := by
  unfold bootstrapDecide at h
  split at h
  · next ok =>
    injection h with same
    exact ⟨ok, same.symm⟩
  · contradiction

/-- A successful decision keeps the socket port, the snapshot revision and the
supported set, and asks for a restart exactly when the listeners differ. -/
theorem bootstrap_success (f : Facts) (v : View) (h : bootstrapDecide f = some v) :
    v.bound = f.bound ∧
    v.revision = f.desired.map (fun d => d.revision) ∧
    wireRevision v = (f.desired.map (fun d => d.revision)).getD 0 ∧
    v.capabilities = f.capabilities ∧
    (v.restart = true ↔ desiredEndpoint f ≠ some f.bound) := by
  have shape := (success_is_view f v h).2
  subst shape
  refine ⟨rfl, rfl, rfl, rfl, ?_⟩
  show decide (desiredEndpoint f ≠ some f.bound) = true ↔ desiredEndpoint f ≠ some f.bound
  exact decide_eq_true_iff

theorem bootstrap_refused (f : Facts) (h : valid f = false) : bootstrapDecide f = none := by
  simp [bootstrapDecide, h]

theorem bootstrap_admits (f : Facts) (h : valid f = true) : bootstrapDecide f = some (viewOf f) := by
  simp [bootstrapDecide, h]

/-- Without a grant the configured port is the bound port for a zero or fixed
request, the host reports enabled and no restart. -/
theorem absent_never_restarts (f : Facts) (v : View) (h : bootstrapDecide f = some v)
    (absent : f.desired = none) :
    v.configured = f.bound ∧ v.enabled = true ∧ v.revision = none ∧ v.restart = false := by
  have shape := (success_is_view f v h).2
  subst shape
  simp [viewOf, configuredOf, enabledOf, desiredEndpoint, absent]

theorem disabled_restarts (f : Facts) (v : View) (d : Desired) (h : bootstrapDecide f = some v)
    (granted : f.desired = some d) (off : d.enabled = false) : v.restart = true := by
  have shape := (success_is_view f v h).2
  subst shape
  simp [viewOf, enabledOf, desiredEndpoint, granted, off]

def ofMask (mask : Nat) : Capability → Bool :=
  fun c => mask.testBit c.index

def maskOf (c : Capability → Bool) : Nat :=
  [Capability.workflows, .instanceActions, .workflowEditor, .workflowEditorWrite, .workers, .workersWrite].foldl
    (fun total x => if c x then total + 2 ^ x.index else total) 0

/-- One boundary vector. A refusal is `[0]`. -/
def row (requested bound granted port enabled revision mask : Nat) : List Nat :=
  let desired : Option Desired :=
    if granted = 1 then
      some { port := UInt16.ofNat port, enabled := enabled == 1, revision := UInt64.ofNat revision }
    else none
  match bootstrapDecide
      { requested := UInt16.ofNat requested, bound := UInt16.ofNat bound, desired := desired,
        capabilities := ofMask mask } with
  | none => [0]
  | some v =>
    [1, v.configured.toNat, v.bound.toNat, cond v.enabled 1 0, (wireRevision v).toNat, cond v.restart 1 0,
      maskOf v.capabilities]

#guard row 0 4100 0 0 0 0 1 == [1, 4100, 4100, 1, 0, 0, 1]
#guard row 8787 8787 0 0 0 0 1 == [1, 8787, 8787, 1, 0, 0, 1]
#guard row 0 4100 1 4100 1 2 1 == [1, 4100, 4100, 1, 2, 0, 1]
#guard row 0 4100 1 4200 1 3 1 == [1, 4200, 4100, 1, 3, 1, 1]
#guard row 4100 4100 1 4100 0 4 1 == [1, 4100, 4100, 0, 4, 1, 1]
#guard row 65535 65535 1 1 1 2147483647 63 == [1, 1, 65535, 1, 2147483647, 1, 63]
#guard row 0 0 0 0 0 0 1 == [0]
#guard row 8787 8788 0 0 0 0 1 == [0]
#guard row 0 4100 1 0 1 2 1 == [0]
#guard row 0 4100 1 4100 1 0 1 == [0]
#guard row 0 4100 0 0 0 0 9 == [0]
#guard row 0 4100 0 0 0 0 33 == [0]

end LocalWebBootstrap
