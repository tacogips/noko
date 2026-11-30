import Std

namespace NokoSpec.Services.HttpAdmission

inductive Method where
  | get | head | post | other
  deriving DecidableEq, Repr

inductive Route where
  | pairingRedeem | worker | auth | health | overview | graphql | api
  deriving DecidableEq, Repr

inductive Dispatch where
  | routed (route : Route)
  | staticAsset
  deriving DecidableEq, Repr

def reservedRoot (name : String) : Bool :=
  name ∈ ["api", "graphql", "healthz", "overview", "distributed", "note"]

-- The components have already passed the path decoder's admission checks.
def routeRequest (method : Method) : List String → Option Route
  | ["api", "v1", "pairing", "redeem"] => if method = .post then some .pairingRedeem else none
  | ["distributed", "v1", "worker"] => if method = .post then some .worker else none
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
  | .routed .pairingRedeem => 4096
  | .routed .auth => 65536
  | .routed .worker | .routed .api => 2097152
  | .routed .graphql => 5242880
  | .routed .health | .routed .overview | .staticAsset => 0

def noStore : Dispatch → Bool
  | .routed .pairingRedeem | .routed .auth | .routed .worker => true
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

theorem dedicated_routes_precede_general_routing :
    dispatch .post ["api", "v1", "pairing", "redeem"] = some (.routed .pairingRedeem) ∧
    dispatch .post ["distributed", "v1", "worker"] = some (.routed .worker) ∧
    dispatch .get ["api", "v1", "auth", "status"] = some (.routed .auth) ∧
    dispatch .get ["api", "v1", "workflow-editor", "generations"] = none := by decide

theorem wrong_method_cannot_fall_through :
    dispatch .get ["api", "v1", "pairing", "redeem"] = none ∧
    dispatch .get ["distributed", "v1", "worker"] = none ∧
    dispatch .get ["graphql"] = none := by decide

theorem early_routes_are_bounded_and_no_store :
    bodyLimit (.routed .pairingRedeem) = 4096 ∧ noStore (.routed .pairingRedeem) = true ∧
    bodyLimit (.routed .auth) = 65536 ∧ noStore (.routed .auth) = true ∧
    bodyLimit (.routed .worker) = 2097152 ∧ noStore (.routed .worker) = true := by decide

end NokoSpec.Services.HttpAdmission
