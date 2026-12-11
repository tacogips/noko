import Oracle.Entry
namespace Oracle.Groups.ServicesAdmission.HttpAdmission
open Lean Oracle NokoSpec.Services.HttpAdmission

def methodCodec : Codec.ObjectCodec Method := Codec.variant
  (fun x => (match x with | .get => "get" | .head => "head" | .post => "post" | .other => "other", Json.mkObj []))
  [{kind := "get", keys := [], decode := fun _ => pure .get}, {kind := "head", keys := [], decode := fun _ => pure .head}, {kind := "post", keys := [], decode := fun _ => pure .post}, {kind := "other", keys := [], decode := fun _ => pure .other}]
def routeCodec : Codec.ObjectCodec Route := Codec.variant
  (fun x => (match x with | .auth => "auth" | .health => "health" | .overview => "overview" | .graphql => "graphql" | .api => "api", Json.mkObj []))
  [{kind := "auth", keys := [], decode := fun _ => pure .auth}, {kind := "health", keys := [], decode := fun _ => pure .health}, {kind := "overview", keys := [], decode := fun _ => pure .overview}, {kind := "graphql", keys := [], decode := fun _ => pure .graphql}, {kind := "api", keys := [], decode := fun _ => pure .api}]
def dispatchCodec : Codec.ObjectCodec Dispatch := Codec.variant
  (fun x => match x with | .staticAsset => ("staticAsset", Json.mkObj []) | .routed r => ("routed", Json.mkObj [("route", routeCodec.encode r)]))
  [{kind := "staticAsset", keys := [], decode := fun _ => pure .staticAsset}, {kind := "routed", keys := ["route"], decode := fun j => do return .routed (← routeCodec.decode (← j.getObjVal? "route"))}]
end Oracle.Groups.ServicesAdmission.HttpAdmission
