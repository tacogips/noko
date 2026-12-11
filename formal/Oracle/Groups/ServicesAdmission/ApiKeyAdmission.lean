import Oracle.Groups.ServicesAdmission.Codecs.ApiKeyAdmission
namespace Oracle.Groups.ServicesAdmission.ApiKeyAdmission
open Lean Oracle NokoSpec.Services.ApiKeyAdmission
open Oracle.Groups.ServicesAdmission.ServerAuthSandbox (scopeCodec)
private def obj := Json.mkObj
private def s := Json.str
private def v (k : String) := obj [("kind", s k), ("fields", obj [])]
private def key (revoked : Bool) (expiry scope : Json) := obj [("purpose", v "client"), ("workerId", .null), ("activation", .null), ("explicitlyRevoked", toJson revoked), ("expiresAt", expiry), ("persistedScope", scope)]
private def req (now : String) := obj [("purpose", v "client"), ("workerId", .null), ("now", s now), ("digestMatches", toJson true)]
private def activationHandler (j : Json) : Except String Json := do
  Codec.object ["key"] j
  return activationCodec.encode (KeyRecord.effectiveActivation (← keyCodec.decode (← j.getObjVal? "key")))
private def scopeHandler (j : Json) : Except String Json := do
  Codec.object ["key"] j
  return scopeCodec.encode (KeyRecord.scope (← keyCodec.decode (← j.getObjVal? "key")))
private def admitHandler (j : Json) : Except String Json := do
  Codec.object ["key", "request"] j
  return toJson (admitKey (← keyCodec.decode (← j.getObjVal? "key")) (← requestCodec.decode (← j.getObjVal? "request")))
def entries : List OracleEntry := [
  -- Missing activation defaults to active; explicit revocation overrides it.
  ⟨"Services.ApiKeyAdmission", "KeyRecord.effectiveActivation", ``KeyRecord.effectiveActivation, activationHandler,
    [(obj [("key", key false .null .null)], v "active"), (obj [("key", key true .null .null)], v "revoked")]⟩,
  -- Persisted admin is preserved; legacy absent scope defaults to read.
  ⟨"Services.ApiKeyAdmission", "KeyRecord.scope", ``KeyRecord.scope, scopeHandler,
    [(obj [("key", key false .null (v "admin"))], v "admin"), (obj [("key", key false .null .null)], v "read")]⟩,
  -- Matching client is admitted before expiry; equality with expiry is denied.
  ⟨"Services.ApiKeyAdmission", "admitKey", ``admitKey, admitHandler,
    [(obj [("key", key false (s "10") .null), ("request", req "9")], toJson true),
     (obj [("key", key false (s "10") .null), ("request", req "10")], toJson false)]⟩]
end Oracle.Groups.ServicesAdmission.ApiKeyAdmission
