import Oracle.Groups.ServicesAdmission.Codecs.RetainedScopePolicy

namespace Oracle.Groups.ServicesAdmission.RetainedScopePolicy
open Lean Oracle NokoSpec.Services.RetainedScopePolicy
open Oracle.Groups.ServicesAdmission.ServerAuthSandbox (rootCodec scopeCodec)
private def obj := Json.mkObj
private def v (k : String) := obj [("kind", Json.str k), ("fields", obj [])]
private def rootsHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return toJson supersededRoots
private def requiredHandler (j : Json) : Except String Json := do
  Codec.object ["root", "field"] j
  return Codec.encodeOptional scopeCodec.encode (retainedRequiredScope (← rootCodec.decode (← j.getObjVal? "root")) (← j.getObjValAs? String "field"))
private def authorizeHandler (j : Json) : Except String Json := do
  Codec.object ["scope", "root", "field"] j
  return toJson (authorizeRetained (← scopeCodec.decode (← j.getObjVal? "scope")) (← rootCodec.decode (← j.getObjVal? "root")) (← j.getObjValAs? String "field"))
private def documentHandler (j : Json) : Except String Json := do
  Codec.object ["scope", "ops"] j
  return toJson (authorizeRetainedDocument (← scopeCodec.decode (← j.getObjVal? "scope")) (← Codec.list operationCodec.decode (← j.getObjVal? "ops")))
private def roots : Json := toJson (["pairingGrants", "remotes", "mintPairingCode", "revokePairingGrant", "addRemote", "removeRemote", "useRemote", "askConversations", "askConversation", "askActivity", "startAsk", "sendAskMessage", "cancelAsk", "confirmAskAction", "dismissAskAction", "removeAskConversation", "bots", "bot", "botActivity", "botMemory", "botMemoryHistory", "botMemoryDiff", "botJobHistory", "botSuggestions", "createBot", "updateBot", "removeBot", "setBotPaused", "setBotListState", "answerBotRequest", "updateBotMemory", "undoBotMemoryChange", "captureBotFeedback", "runBotJob", "decideBotSuggestion"] : List String)
private def input (field : String) := obj [("root", v "query"), ("field", Json.str field)]
private def auth (field : String) := obj [("scope", v "admin"), ("root", v "query"), ("field", Json.str field)]
def entries : List OracleEntry := [
  -- The fixed inventory is the literal list in the policy; the two zero-argument examples coincide.
  ⟨"Services.RetainedScopePolicy", "supersededRoots", ``supersededRoots, rootsHandler, [(obj [], roots), (obj [], roots)]⟩,
  -- A retained query needs read scope; a superseded field has no scope.
  ⟨"Services.RetainedScopePolicy", "retainedRequiredScope", ``retainedRequiredScope, requiredHandler, [(input "workflows", v "read"), (input "bots", .null)]⟩,
  -- Admin can call a retained query, but cannot call a retired field.
  ⟨"Services.RetainedScopePolicy", "authorizeRetained", ``authorizeRetained, authorizeHandler, [(auth "workflows", toJson true), (auth "bots", toJson false)]⟩,
  -- An empty document is vacuously authorized; a retired field rejects its operation.
  ⟨"Services.RetainedScopePolicy", "authorizeRetainedDocument", ``authorizeRetainedDocument, documentHandler,
    [(obj [("scope", v "admin"), ("ops", toJson ([] : List Json))], toJson true),
     (obj [("scope", v "admin"), ("ops", toJson [toJson [v "query", toJson (["bots"] : List String)]])], toJson false)]⟩]
end Oracle.Groups.ServicesAdmission.RetainedScopePolicy
