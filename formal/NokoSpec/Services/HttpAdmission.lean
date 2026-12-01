import Std

namespace NokoSpec.Services.HttpAdmission

inductive Method where
  | get | head | post | other
  deriving DecidableEq, Repr

inductive Route where
  | auth | health | overview | graphql | api
  deriving DecidableEq, Repr

inductive Dispatch where
  | routed (route : Route)
  | staticAsset
  deriving DecidableEq, Repr

def reservedRoot (name : String) : Bool :=
  name ∈ ["api", "graphql", "healthz", "overview", "distributed", "note"]

-- The components have already passed the path decoder's admission checks.
def routeRequest (method : Method) : List String → Option Route
  | ["api", "v1", "pairing", "redeem"] => none
  | ["distributed", "v1", "worker"] => none
  | "api" :: "v1" :: "auth" :: _ => some .auth
  | ["healthz"] => if method = .get then some .health else none
  | ["overview"] => if method = .get then some .overview else none
  | ["graphql"] => if method = .post then some .graphql else none
  | "api" :: "v1" :: "workflow-editor" :: "generations" :: _ => none
  | "api" :: "v1" :: _ :: _ => some .api
  | _ => none

def dispatch (method : Method) (path : List String) : Option Dispatch :=
  match routeRequest method path with
  | some route => some (.routed route)
  | none =>
    if path.head?.any reservedRoot then none
    else if method = .get ∨ method = .head then some .staticAsset else none

def bodyLimit : Dispatch → Nat
  | .routed .auth => 65536
  | .routed .api => 2097152
  | .routed .graphql => 5242880
  | .routed .health | .routed .overview | .staticAsset => 0

def noStore : Dispatch → Bool
  | .routed .auth => true
  | _ => false

theorem reserved_path_cannot_be_static (method : Method) (name : String) (rest : List String)
    (reserved : reservedRoot name = true) :
    dispatch method (name :: rest) ≠ some .staticAsset := by
  unfold dispatch
  split <;> simp_all

theorem static_requires_read_method (method : Method) (path : List String)
    (static : dispatch method path = some .staticAsset) : method = .get ∨ method = .head := by
  by_cases readOnly : method = .get ∨ method = .head
  · exact readOnly
  · cases route : routeRequest method path <;> simp [dispatch, route, readOnly] at static

-- Both paths are rejected by dispatch, including its static fallback, for every method.
theorem retired_routes_rejected_before_fallback (method : Method) :
    dispatch method ["api", "v1", "pairing", "redeem"] = none ∧
    dispatch method ["distributed", "v1", "worker"] = none := by
  cases method <;> decide

theorem auth_precedes_general_routing :
    dispatch .get ["api", "v1", "auth", "status"] = some (.routed .auth) ∧
    dispatch .get ["api", "v1", "workflow-editor", "generations"] = none := by decide

theorem wrong_method_cannot_fall_through :
    dispatch .get ["graphql"] = none := by decide

theorem auth_is_bounded_and_no_store :
    bodyLimit (.routed .auth) = 65536 ∧ noStore (.routed .auth) = true := by decide

end NokoSpec.Services.HttpAdmission
