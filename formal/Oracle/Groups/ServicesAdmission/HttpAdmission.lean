import Oracle.Groups.ServicesAdmission.Codecs.HttpAdmission
namespace Oracle.Groups.ServicesAdmission.HttpAdmission
open Lean Oracle NokoSpec.Services.HttpAdmission
private def obj := Json.mkObj
private def s := Json.str
private def v (kind : String) := obj [("kind", s kind), ("fields", obj [])]
private def routed (kind : String) := obj [("kind", s "routed"), ("fields", obj [("route", v kind)])]
private def reservedHandler (j : Json) : Except String Json := do
  Codec.object ["name"] j
  return toJson (reservedRoot (← j.getObjValAs? String "name"))
private def routeHandler (j : Json) : Except String Json := do
  Codec.object ["method", "path"] j
  return Codec.encodeOptional routeCodec.encode (routeRequest (← methodCodec.decode (← j.getObjVal? "method")) (← j.getObjValAs? (List String) "path"))
private def dispatchHandler (j : Json) : Except String Json := do
  Codec.object ["method", "path"] j
  return Codec.encodeOptional dispatchCodec.encode (dispatch (← methodCodec.decode (← j.getObjVal? "method")) (← j.getObjValAs? (List String) "path"))
private def bodyHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  return Codec.encodeU64 (bodyLimit (← dispatchCodec.decode (← j.getObjVal? "a")))
private def storeHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  return toJson (noStore (← dispatchCodec.decode (← j.getObjVal? "a")))
private def request (method : String) (path : List String) := obj [("method", v method), ("path", toJson path)]
def entries : List OracleEntry := [
  -- api is reserved; arbitrary asset names are not.
  ⟨"Services.HttpAdmission", "reservedRoot", ``reservedRoot, reservedHandler, [(obj [("name", s "api")], toJson true), (obj [("name", s "assets")], toJson false)]⟩,
  -- GET healthz routes to health; POST to the same endpoint is rejected.
  ⟨"Services.HttpAdmission", "routeRequest", ``routeRequest, routeHandler, [(request "get" ["healthz"], v "health"), (request "post" ["healthz"], .null)]⟩,
  -- GET on a nonreserved path serves a static asset; a reserved wrong-method path fails.
  ⟨"Services.HttpAdmission", "dispatch", ``dispatch, dispatchHandler, [(request "get" ["asset"], v "staticAsset"), (request "get" ["graphql"], .null)]⟩,
  -- Auth accepts 65536 bytes; static assets have no request body allowance.
  ⟨"Services.HttpAdmission", "bodyLimit", ``bodyLimit, bodyHandler, [(obj [("a", routed "auth")], s "65536"), (obj [("a", v "staticAsset")], s "0")]⟩,
  -- Auth responses forbid storage; static assets do not receive that policy.
  ⟨"Services.HttpAdmission", "noStore", ``noStore, storeHandler, [(obj [("a", routed "auth")], toJson true), (obj [("a", v "staticAsset")], toJson false)]⟩]
end Oracle.Groups.ServicesAdmission.HttpAdmission
