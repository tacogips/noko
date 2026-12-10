import Oracle.Entry
import Oracle.Groups.PluginsSocial.Codecs.MetaPolicy

namespace Oracle.Groups.PluginsSocial.MetaPolicy
open Lean Oracle NokoSpec.Plugins.Social.MetaPolicy
private def obj := Json.mkObj
private def statusHandler (j : Json) : Except String Json := do
  Codec.object ["status"] j
  return toJson (retryableStatus (← Codec.u64 (← j.getObjVal? "status")))
private def peerHandler (j : Json) : Except String Json := do
  Codec.object ["local", "expected", "actual"] j
  return toJson (verifyPeer (← Codec.u64 (← j.getObjVal? "local")) (← Codec.u64 (← j.getObjVal? "expected")) (← Codec.u64 (← j.getObjVal? "actual")))
private def frameHandler (j : Json) : Except String Json := do
  Codec.object ["size"] j
  return toJson (frameAllowed (← Codec.u64 (← j.getObjVal? "size")))
private def planHandler (j : Json) : Except String Json := do
  Codec.object ["schema", "account", "operation", "confirmation", "created", "now", "digestMatches"] j
  return toJson (planValid (← Codec.u64 (← j.getObjVal? "schema")) (← j.getObjValAs? String "account")
    (← j.getObjValAs? String "operation") (← j.getObjValAs? String "confirmation")
    (← Codec.u64 (← j.getObjVal? "created")) (← Codec.u64 (← j.getObjVal? "now")) (← j.getObjValAs? Bool "digestMatches"))
private def deleteHandler (j : Json) : Except String Json := do
  Codec.object ["id", "confirmation"] j
  return toJson (typedDelete (← j.getObjValAs? String "id") (← j.getObjValAs? String "confirmation"))
private def idHandler (j : Json) : Except String Json := do
  Codec.object ["id"] j
  return toJson (adsId (← j.getObjValAs? String "id"))
private def accountHandler (j : Json) : Except String Json := do
  Codec.object ["account", "firstSegment"] j
  return toJson (accountMatchesPath (← j.getObjValAs? String "account") (← j.getObjValAs? String "firstSegment"))
private def queryHandler (j : Json) : Except String Json := do
  Codec.object ["name", "existing"] j
  return toJson (queryNameAllowed (← j.getObjValAs? String "name") (← j.getObjValAs? (List String) "existing"))
private def catalogHandler (j : Json) : Except String Json := do
  Codec.object ["tier"] j
  return toJson (catalogOps (← j.getObjValAs? String "tier"))
private def sensitiveHandler (j : Json) : Except String Json := do
  Codec.object ["name"] j
  return toJson (sensitiveField (← j.getObjValAs? String "name"))
private def scrubHandler (j : Json) : Except String Json := do
  Codec.object ["name", "value"] j
  return toJson (scrubField (← j.getObjValAs? String "name") (← j.getObjValAs? String "value"))
private def reservedHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return toJson reservedNames
private def methodHandler (j : Json) : Except String Json := do
  Codec.object ["tier"] j
  return toJson (catalogMethod (← j.getObjValAs? String "tier"))
private def uploadHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return toJson publicTransportUpload
private def pausedHandler (j : Json) : Except String Json := do
  Codec.object ["valid", "fields"] j
  return toJson (pausedBodyAllowed (← j.getObjValAs? Bool "valid") (← j.getObjValAs? (List (String × String)) "fields"))
private def stage (s : String) : Except String ReadStage :=
  match s with
  | "dns" => pure .dns | "connect" => pure .connect | "tls" => pure .tls
  | "requestWriting" => pure .requestWriting | "responseReading" => pure .responseReading
  | "other" => pure .other | _ => throw "invalid stage"
private def cause (s : String) : Except String ReadCause :=
  match s with
  | "timeout" => pure .timeout | "offline" => pure .offline
  | "connectionRefused" => pure .connectionRefused | "reset" => pure .reset
  | "other" => pure .other | _ => throw "invalid cause"
private def retryHandler (j : Json) : Except String Json := do
  Codec.object ["stage", "cause"] j
  return toJson (retryable (← stage (← j.getObjValAs? String "stage")) (← cause (← j.getObjValAs? String "cause")))
private def errorHandler (j : Json) : Except String Json := do
  Codec.object ["isTransport", "stage", "causes"] j
  let causes ← (← j.getObjValAs? (List String) "causes").mapM cause
  return toJson (retryableError (← j.getObjValAs? Bool "isTransport") (← stage (← j.getObjValAs? String "stage")) causes)
private def jsonHandler (j : Json) : Except String Json := do
  Codec.object ["syntaxValid", "byteCount", "objectKeys"] j
  return toJson (validJsonProjection (← j.getObjValAs? Bool "syntaxValid") (← Codec.u64 (← j.getObjVal? "byteCount")) (← j.getObjValAs? (List (List String)) "objectKeys"))
private def cursorHandler (j : Json) : Except String Json := do
  Codec.object ["https", "hostMatches", "noPort", "noUserInfo", "noFragment", "versionMatches"] j
  let c : CursorProjection := ⟨(← j.getObjValAs? Bool "https"), (← j.getObjValAs? Bool "hostMatches"),
    (← j.getObjValAs? Bool "noPort"), (← j.getObjValAs? Bool "noUserInfo"),
    (← j.getObjValAs? Bool "noFragment"), (← j.getObjValAs? Bool "versionMatches")⟩
  return toJson (cursorAllowed c)
private def budgetHandler (j : Json) : Except String Json := do
  Codec.object ["pages", "items", "bytes", "maxPages", "maxItems", "maxBytes", "addItems", "addBytes"] j
  let b : Budget := ⟨(← Codec.u64 (← j.getObjVal? "pages")), (← Codec.u64 (← j.getObjVal? "items")),
    (← Codec.u64 (← j.getObjVal? "bytes")), (← Codec.u64 (← j.getObjVal? "maxPages")),
    (← Codec.u64 (← j.getObjVal? "maxItems")), (← Codec.u64 (← j.getObjVal? "maxBytes"))⟩
  match consume b (← Codec.u64 (← j.getObjVal? "addItems")) (← Codec.u64 (← j.getObjVal? "addBytes")) with
  | none => return Json.null
  | some r => return obj [("pages", toJson (toString r.pages)), ("items", toJson (toString r.items)),
      ("bytes", toJson (toString r.bytes)), ("maxPages", toJson (toString r.maxPages)),
      ("maxItems", toJson (toString r.maxItems)), ("maxBytes", toJson (toString r.maxBytes))]
private def cursorExample (https : Bool) := obj [("https", toJson https), ("hostMatches", toJson true), ("noPort", toJson true), ("noUserInfo", toJson true), ("noFragment", toJson true), ("versionMatches", toJson true)]
private def budgetExample (maxPages : String) := obj [("pages", toJson "0"), ("items", toJson "0"), ("bytes", toJson "0"), ("maxPages", toJson maxPages), ("maxItems", toJson "1"), ("maxBytes", toJson "1"), ("addItems", toJson "0"), ("addBytes", toJson "0")]
private def planExample (now : String) := obj [("schema", toJson "5"), ("account", toJson "act_1"), ("operation", toJson "create"), ("confirmation", toJson "act_1"), ("created", toJson "100"), ("now", toJson now), ("digestMatches", toJson true)]
def entries : List OracleEntry := [
  ⟨"Plugins.Social.MetaPolicy", "sensitiveField", ``NokoSpec.Plugins.Social.MetaPolicy.sensitiveField, sensitiveHandler,
    [(obj [("name", toJson "ACCESS_TOKEN")], toJson true), (obj [("name", toJson "name")], toJson false)]⟩,
  ⟨"Plugins.Social.MetaPolicy", "scrubField", ``NokoSpec.Plugins.Social.MetaPolicy.scrubField, scrubHandler,
    [(obj [("name", toJson "access_token"), ("value", toJson "secret")], toJson "[REDACTED]"), (obj [("name", toJson "name"), ("value", toJson "safe")], toJson "safe")]⟩,
  ⟨"Plugins.Social.MetaPolicy", "reservedNames", ``NokoSpec.Plugins.Social.MetaPolicy.reservedNames, reservedHandler,
    [(obj [], toJson reservedNames), (obj [], toJson reservedNames)]⟩,
  ⟨"Plugins.Social.MetaPolicy", "catalogMethod", ``NokoSpec.Plugins.Social.MetaPolicy.catalogMethod, methodHandler,
    [(obj [("tier", toJson "deleter")], toJson (some "DELETE")), (obj [("tier", toJson "other")], Json.null)]⟩,
  ⟨"Plugins.Social.MetaPolicy", "publicTransportUpload", ``NokoSpec.Plugins.Social.MetaPolicy.publicTransportUpload, uploadHandler,
    [(obj [], toJson false), (obj [], toJson false)]⟩,
  ⟨"Plugins.Social.MetaPolicy", "pausedBodyAllowed", ``NokoSpec.Plugins.Social.MetaPolicy.pausedBodyAllowed, pausedHandler,
    [(obj [("valid", toJson true), ("fields", toJson ([("status", "PAUSED")] : List (String × String)))], toJson true), (obj [("valid", toJson false), ("fields", toJson ([("status", "PAUSED")] : List (String × String)))], toJson false)]⟩,
  ⟨"Plugins.Social.MetaPolicy", "retryable", ``NokoSpec.Plugins.Social.MetaPolicy.retryable, retryHandler,
    [(obj [("stage", toJson "connect"), ("cause", toJson "connectionRefused")], toJson true), (obj [("stage", toJson "dns"), ("cause", toJson "reset")], toJson false)]⟩,
  ⟨"Plugins.Social.MetaPolicy", "retryableError", ``NokoSpec.Plugins.Social.MetaPolicy.retryableError, errorHandler,
    [(obj [("isTransport", toJson true), ("stage", toJson "dns"), ("causes", toJson (["timeout"] : List String))], toJson true), (obj [("isTransport", toJson false), ("stage", toJson "dns"), ("causes", toJson (["timeout"] : List String))], toJson false)]⟩,
  ⟨"Plugins.Social.MetaPolicy", "validJsonProjection", ``NokoSpec.Plugins.Social.MetaPolicy.validJsonProjection, jsonHandler,
    [(obj [("syntaxValid", toJson true), ("byteCount", toJson "10"), ("objectKeys", toJson ([["a"]] : List (List String)))], toJson true), (obj [("syntaxValid", toJson true), ("byteCount", toJson "20"), ("objectKeys", toJson ([["a", "a"]] : List (List String)))], toJson false)]⟩,
  ⟨"Plugins.Social.MetaPolicy", "cursorAllowed", ``NokoSpec.Plugins.Social.MetaPolicy.cursorAllowed, cursorHandler,
    [(cursorExample true, toJson true), (cursorExample false, toJson false)]⟩,
  ⟨"Plugins.Social.MetaPolicy", "consume", ``NokoSpec.Plugins.Social.MetaPolicy.consume, budgetHandler,
    [(budgetExample "0", Json.null), (budgetExample "1", obj [("pages", toJson "1"), ("items", toJson "0"), ("bytes", toJson "0"), ("maxPages", toJson "1"), ("maxItems", toJson "1"), ("maxBytes", toJson "1")])]⟩,

  ⟨"Plugins.Social.MetaPolicy", "queryNameAllowed", ``NokoSpec.Plugins.Social.MetaPolicy.queryNameAllowed, queryHandler,
    [(obj [("name", toJson "fields"), ("existing", toJson ([] : List String))], toJson true), (obj [("name", toJson "ACCESS_TOKEN"), ("existing", toJson ([] : List String))], toJson false)]⟩,
  ⟨"Plugins.Social.MetaPolicy", "catalogOps", ``NokoSpec.Plugins.Social.MetaPolicy.catalogOps, catalogHandler,
    [(obj [("tier", toJson "other")], toJson ([] : List String)), (obj [("tier", toJson "deleter")], toJson (["meta.ads.campaign.delete", "meta.ads.adset.delete", "meta.ads.ad.delete", "meta.ads.adcreative.delete", "meta.generic.delete"] : List String))]⟩,
  ⟨"Plugins.Social.MetaPolicy", "retryableStatus", ``NokoSpec.Plugins.Social.MetaPolicy.retryableStatus, statusHandler,
    [(obj [("status", toJson "429")], toJson true), (obj [("status", toJson "400")], toJson false)]⟩,
  ⟨"Plugins.Social.MetaPolicy", "verifyPeer", ``NokoSpec.Plugins.Social.MetaPolicy.verifyPeer, peerHandler,
    [(obj [("local", toJson "1"), ("expected", toJson "2"), ("actual", toJson "2")], toJson true), (obj [("local", toJson "1"), ("expected", toJson "2"), ("actual", toJson "0")], toJson false)]⟩,
  ⟨"Plugins.Social.MetaPolicy", "frameAllowed", ``NokoSpec.Plugins.Social.MetaPolicy.frameAllowed, frameHandler,
    [(obj [("size", toJson "8192")], toJson true), (obj [("size", toJson "8193")], toJson false)]⟩,
  ⟨"Plugins.Social.MetaPolicy", "planValid", ``NokoSpec.Plugins.Social.MetaPolicy.planValid, planHandler,
    [(planExample "1000", toJson true), (planExample "1001", toJson false)]⟩,
  ⟨"Plugins.Social.MetaPolicy", "typedDelete", ``NokoSpec.Plugins.Social.MetaPolicy.typedDelete, deleteHandler,
    [(obj [("id", toJson "12"), ("confirmation", toJson "12")], toJson true), (obj [("id", toJson "12"), ("confirmation", toJson "012")], toJson false)]⟩,
  ⟨"Plugins.Social.MetaPolicy", "adsId", ``NokoSpec.Plugins.Social.MetaPolicy.adsId, idHandler,
    [(obj [("id", toJson "001")], toJson true), (obj [("id", toJson "1 ")], toJson false)]⟩,
  ⟨"Plugins.Social.MetaPolicy", "accountMatchesPath", ``NokoSpec.Plugins.Social.MetaPolicy.accountMatchesPath, accountHandler,
    [(obj [("account", toJson "act_1"), ("firstSegment", toJson "act_1")], toJson true), (obj [("account", toJson "act_1"), ("firstSegment", toJson "act_2")], toJson false)]⟩]
end Oracle.Groups.PluginsSocial.MetaPolicy
