/-
  Local protocol routes: admission, dispatch and grant consumption.

  `checks` lists the admission rules in the order of the production decision
  (odin/adapter/plan.odin, protocol_reason, behind machine_admit). The model
  makes its own decisions: policy is the conjunction of the rules, `plan` is the
  one dispatch an admitted input selects, and every theorem below is stated about
  those definitions. Tests/protocol_routes/Route.qnt restates the same rules and
  replay compares them with the production Odin decisions.
-/
namespace RouteProof

inductive Route where
  | pi | cursor | kiro | openCode | muse | foreign
  deriving DecidableEq, Repr

inductive Vendor where
  | piRpc | cursorAcp | kiroAcp | openCodeAcp | museAcp
  deriving DecidableEq, Repr

inductive Driver where
  | piRpc | acp
  deriving DecidableEq, Repr

inductive Reason where
  | duplicate | mismatch | permission | tools | feature | prompt | model | env | paths | limits | cancelled
  deriving DecidableEq, Repr

def isProtocol : Route → Bool
  | .foreign => false
  | _ => true

-- The only dispatch table: one vendor and one Miko driver per protocol route.
def vendorOf : Route → Option (Vendor × Driver)
  | .pi => some (.piRpc, .piRpc)
  | .cursor => some (.cursorAcp, .acp)
  | .kiro => some (.kiroAcp, .acp)
  | .openCode => some (.openCodeAcp, .acp)
  | .muse => some (.museAcp, .acp)
  | .foreign => none

structure Input where
  fresh : Bool
  route : Route
  grantRoute : Route
  permitted : Bool
  noTools : Bool
  noFeatures : Bool
  promptOk : Bool
  modelsValid : Bool
  model : Nat
  grantModel : Nat
  noEnv : Bool
  pathsOk : Bool
  limitsOk : Bool
  notCancelled : Bool

structure Plan where
  vendor : Vendor
  driver : Driver
  model : Nat

def checks (i : Input) : List (Bool × Reason) :=
  [ (i.fresh, .duplicate),
    (isProtocol i.route && decide (i.route = i.grantRoute), .mismatch),
    (i.permitted, .permission),
    (i.noTools, .tools),
    (i.noFeatures, .feature),
    (i.promptOk, .prompt),
    (i.modelsValid, .model),
    (decide (i.model = i.grantModel), .mismatch),
    (i.noEnv, .env),
    (i.pathsOk, .paths),
    (i.limitsOk, .limits),
    (i.notCancelled, .cancelled) ]

-- The first failing rule decides.
def firstFail : List (Bool × Reason) → Option Reason
  | [] => none
  | (ok, r) :: rest => if ok = true then firstFail rest else some r

def policy (i : Input) : Prop := ∀ p ∈ checks i, p.1 = true

def plan (i : Input) : Option Plan :=
  if firstFail (checks i) = none then
    (vendorOf i.route).map fun x => ⟨x.1, x.2, i.grantModel⟩
  else none

def dispatches (i : Input) : Nat := if (plan i).isSome = true then 1 else 0

-- A grant that was used once is a consumed grant.
def consume (i : Input) : Input := { i with fresh := false }

theorem firstFail_none (l : List (Bool × Reason)) :
    firstFail l = none ↔ ∀ p ∈ l, p.1 = true := by
  induction l with
  | nil => simp [firstFail]
  | cons h t ih =>
    obtain ⟨ok, r⟩ := h
    cases ok <;> simp [firstFail, ih]

theorem vendorOf_isSome (r : Route) : (vendorOf r).isSome = true ↔ isProtocol r = true := by
  cases r <;> simp [vendorOf, isProtocol]

theorem vendor_of_checked (i : Input) (hn : firstFail (checks i) = none) :
    (vendorOf i.route).isSome = true := by
  have hall := (firstFail_none (checks i)).mp hn
  have h := hall (isProtocol i.route && decide (i.route = i.grantRoute), Reason.mismatch) (by simp [checks])
  simp at h
  exact (vendorOf_isSome i.route).mpr h.1

theorem plan_isSome (i : Input) : (plan i).isSome = true ↔ firstFail (checks i) = none := by
  by_cases hn : firstFail (checks i) = none
  · have hv := vendor_of_checked i hn
    simpa [plan, hn] using hv
  · simp [plan, hn]

-- Exact admission: a plan exists if and only if every rule of the policy holds.
theorem admission_iff_policy (i : Input) : (plan i).isSome = true ↔ policy i := by
  rw [plan_isSome]
  exact firstFail_none (checks i)

-- Unique vendor and driver: the dispatch table is injective on the routes it covers,
-- and a plan carries exactly the table entry of the route that was asked for.
theorem vendor_injective (a b : Route) (x : Vendor × Driver)
    (ha : vendorOf a = some x) (hb : vendorOf b = some x) : a = b := by
  have h : vendorOf a = vendorOf b := ha.trans hb.symm
  clear ha hb
  cases a <;> cases b <;> first | rfl | (exfalso; revert h; simp [vendorOf])

theorem plan_route (i : Input) (p : Plan) (h : plan i = some p) :
    vendorOf i.route = some (p.vendor, p.driver) := by
  by_cases hn : firstFail (checks i) = none
  · cases hr : vendorOf i.route with
    | none => simp [plan, hn, hr] at h
    | some x =>
      simp [plan, hn, hr] at h
      subst h
      rfl
  · simp [plan, hn] at h

theorem plan_unique (i : Input) (p q : Plan) (hp : plan i = some p) (hq : plan i = some q) : p = q := by
  rw [hp] at hq
  exact Option.some.inj hq

-- Model preservation: the model that is selected is the authored model, byte for byte,
-- and it is the granted one.
theorem model_preserved (i : Input) (p : Plan) (h : plan i = some p) :
    p.model = i.model ∧ p.model = i.grantModel := by
  have hn : firstFail (checks i) = none := by
    by_cases hn : firstFail (checks i) = none
    · exact hn
    · simp [plan, hn] at h
  have hall := (firstFail_none (checks i)).mp hn
  have heq := hall (decide (i.model = i.grantModel), Reason.mismatch) (by simp [checks])
  simp at heq
  cases hr : vendorOf i.route with
  | none => simp [plan, hn, hr] at h
  | some x =>
    simp [plan, hn, hr] at h
    subst h
    exact ⟨heq.symm, rfl⟩

theorem foreign_never_dispatches (i : Input) (h : i.route = Route.foreign) : plan i = none := by
  by_cases hn : firstFail (checks i) = none
  · simp [plan, hn, h, vendorOf]
  · simp [plan, hn]

-- A refusal dispatches nothing, and nothing dispatches more than once.
theorem refusal_no_dispatch (i : Input) (h : firstFail (checks i) ≠ none) : dispatches i = 0 := by
  have hs : ¬ ((plan i).isSome = true) := fun hs => h ((plan_isSome i).mp hs)
  unfold dispatches
  split
  · next hc => exact absurd hc hs
  · rfl

theorem dispatch_at_most_one (i : Input) : dispatches i ≤ 1 := by
  unfold dispatches
  split <;> decide

-- A consumed grant cannot relaunch.
theorem consumed_never_relaunches (i : Input) (h : i.fresh = false) : plan i = none := by
  have hf : firstFail (checks i) = some Reason.duplicate := by
    simp [firstFail, checks, h]
  simp [plan, hf]

theorem no_relaunch (i : Input) : plan (consume i) = none :=
  consumed_never_relaunches (consume i) rfl

theorem admitted_was_fresh (i : Input) (h : (plan i).isSome = true) : i.fresh = true := by
  have hall := (firstFail_none (checks i)).mp ((plan_isSome i).mp h)
  exact hall (i.fresh, Reason.duplicate) (by simp [checks])

end RouteProof
