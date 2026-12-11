import Oracle.Entry
import Oracle.Groups.PluginsSocial.Codecs.TikTok

namespace Oracle.Groups.PluginsSocial.TikTok
open Lean Oracle NokoSpec.Plugins.Social.TikTok NokoSpec.Plugins.SocialWebApple.SocialTierPolicy
private def obj := Json.mkObj
private def num (j : Json) (k : String) : Except String Nat := do
  Codec.u64 (← j.getObjVal? k)
private def retryHandler (j : Json) : Except String Json := do
  Codec.object ["write", "status", "attempts"] j
  return toJson (allowsHttpRetry (← j.getObjValAs? Bool "write") (← num j "status") (← num j "attempts"))
private def backoffHandler (j : Json) : Except String Json := do
  Codec.object ["attempts"] j
  return match backoff (← num j "attempts") with
    | some n => toJson (toString n)
    | none => Json.null
private def duplicateHandler (j : Json) : Except String Json := do
  Codec.object ["syntaxValid", "objectKeys"] j
  return toJson (duplicateKeysValid (← j.getObjValAs? Bool "syntaxValid") (← j.getObjValAs? (List (List String)) "objectKeys"))
private def requiredHandler (j : Json) : Except String Json := do
  Codec.object ["isObject", "keys", "required"] j
  return toJson (requiredKeys (← j.getObjValAs? Bool "isObject") (← j.getObjValAs? (List String) "keys") (← j.getObjValAs? (List String) "required"))
private def profileHandler (j : Json) : Except String Json := do
  Codec.object ["exists", "capability"] j
  return toJson (profileAllowed (← j.getObjValAs? Bool "exists") (← j.getObjValAs? Bool "capability"))
private def envelopeHandler (j : Json) : Except String Json := do
  Codec.object ["status", "code", "hasData"] j
  let code : Option Int := (fromJson? (← j.getObjVal? "code") : Except String Int).toOption
  return toJson (envelopeAccepted (← num j "status") code (← j.getObjValAs? Bool "hasData"))
private def datesHandler (j : Json) : Except String Json := do
  Codec.object ["start", "end", "now"] j
  return toJson (reportDatesValid (← num j "start") (← num j "end") (← num j "now"))
private def paginationHandler (j : Json) : Except String Json := do
  Codec.object ["page", "pageSize"] j
  return toJson (paginationValid (← num j "page") (← num j "pageSize"))
private def pathHandler (j : Json) : Except String Json := do
  Codec.object ["operation"] j
  return toJson (operationPath (← j.getObjValAs? String "operation"))
private def writeHandler (j : Json) : Except String Json := do
  Codec.object ["operation"] j
  return toJson (writeOperationAllowed (← j.getObjValAs? String "operation"))
private def stage (s : String) : Except String TikTokStage :=
  match s with
  | "none" => pure .noneStage | "dns" => pure .dns | "connect" => pure .connect
  | "tls" => pure .tls | "requestWriting" | "requestWritten" => pure .requestWriting
  | "response" => pure .responseReading | _ => throw "invalid stage"
private def cause (s : String) : Except String TikTokCause :=
  match s with
  | "timeout" => pure .timeout | "offline" => pure .offline
  | "connectionRefused" => pure .connectionRefused | "reset" => pure .reset
  | "other" => pure .other | _ => throw "invalid cause"
private def className : TikTokClass → String
  | .preDispatchPermanent => "preDispatchPermanent" | .preDispatchTransient => "preDispatchTransient"
  | .unknownTransient => "unknownTransient" | .unknownPermanent => "unknownPermanent"
private def transportHandler (j : Json) : Except String Json := do
  Codec.object ["transport", "notDispatched", "stage", "lastStage", "cause"] j
  let (c, n) := classifyTransport (← j.getObjValAs? Bool "transport")
    (← j.getObjValAs? Bool "notDispatched") (← stage (← j.getObjValAs? String "stage"))
    (← stage (← j.getObjValAs? String "lastStage")) (← cause (← j.getObjValAs? String "cause"))
  return obj [("class", toJson (className c)), ("notDispatched", toJson n)]
private def transport (t : Bool) := obj [("transport", toJson t), ("notDispatched", toJson true),
  ("stage", toJson "response"), ("lastStage", toJson "dns"), ("cause", toJson "other")]
private def prepareHandler (j : Json) : Except String Json := do
  Codec.object ["capability", "operations", "advertisers", "operation", "advertiser", "resourceId", "resourceFamily", "status", "confirmStatus"] j
  return toJson (prepareUpdate (← j.getObjValAs? Bool "capability") (← j.getObjValAs? (List String) "operations")
    (← j.getObjValAs? (List String) "advertisers") (← j.getObjValAs? String "operation")
    (← j.getObjValAs? String "advertiser") (← j.getObjValAs? String "resourceId")
    (← j.getObjValAs? String "resourceFamily") (← j.getObjValAs? String "status")
    (← j.getObjValAs? (Option String) "confirmStatus"))
private def prepare (capability : Bool) := obj [("capability", toJson capability),
  ("operations", toJson (["ads.status.update"] : List String)), ("advertisers", toJson (["1"] : List String)),
  ("operation", toJson "ads.status.update"), ("advertiser", toJson "1"), ("resourceId", toJson "123"),
  ("resourceFamily", toJson "MANUAL"), ("status", toJson "ENABLE"), ("confirmStatus", toJson (some "ENABLE"))]
private def operation (s : String) := obj [("operation", toJson s)]
private def page (p s : String) := obj [("page", toJson p), ("pageSize", toJson s)]
private def dates (s e : String) := obj [("start", toJson s), ("end", toJson e), ("now", toJson "40")]
private def retry (w : Bool) := obj [("write", toJson w), ("status", toJson "429"), ("attempts", toJson "1")]
private def dup (ks : List (List String)) := obj [("syntaxValid", toJson true), ("objectKeys", toJson ks)]
private def req (ks : List String) := obj [("isObject", toJson true), ("keys", toJson ks), ("required", toJson (["id"] : List String))]
private def profile (c : Bool) := obj [("exists", toJson true), ("capability", toJson c)]
private def envelope (c : Int) := obj [("status", toJson "200"), ("code", toJson c), ("hasData", toJson true)]
def entries : List OracleEntry := [
 ⟨"Plugins.Social.TikTok", "classifyTransport", ``NokoSpec.Plugins.Social.TikTok.classifyTransport, transportHandler,
   [(transport true, obj [("class", toJson "unknownPermanent"), ("notDispatched", toJson false)]),
    (transport false, obj [("class", toJson "unknownPermanent"), ("notDispatched", toJson false)])]⟩,
 ⟨"Plugins.Social.TikTok", "prepareUpdate", ``NokoSpec.Plugins.Social.TikTok.prepareUpdate, prepareHandler, [(prepare true, toJson true), (prepare false, toJson false)]⟩,
 ⟨"Plugins.Social.TikTok", "allowsHttpRetry", ``NokoSpec.Plugins.Social.TikTok.allowsHttpRetry, retryHandler, [(retry false, toJson true), (retry true, toJson false)]⟩,
 ⟨"Plugins.Social.TikTok", "backoff", ``NokoSpec.Plugins.Social.TikTok.backoff, backoffHandler, [(obj [("attempts", toJson "1")], toJson "200"), (obj [("attempts", toJson "3")], Json.null)]⟩,
 ⟨"Plugins.Social.TikTok", "duplicateKeysValid", ``NokoSpec.Plugins.Social.TikTok.duplicateKeysValid, duplicateHandler, [(dup [["a"]], toJson true), (dup [["a", "a"]], toJson false)]⟩,
 ⟨"Plugins.Social.TikTok", "requiredKeys", ``NokoSpec.Plugins.Social.TikTok.requiredKeys, requiredHandler, [(req ["id"], toJson true), (req [], toJson false)]⟩,
 ⟨"Plugins.Social.TikTok", "profileAllowed", ``NokoSpec.Plugins.Social.TikTok.profileAllowed, profileHandler, [(profile true, toJson true), (profile false, toJson false)]⟩,
 ⟨"Plugins.Social.TikTok", "envelopeAccepted", ``NokoSpec.Plugins.Social.TikTok.envelopeAccepted, envelopeHandler, [(envelope 0, toJson true), (envelope 1, toJson false), (obj [("status", toJson "200"), ("code", toJson "0"), ("hasData", toJson true)], toJson false)]⟩,
 ⟨"Plugins.Social.TikTok", "reportDatesValid", ``NokoSpec.Plugins.Social.TikTok.reportDatesValid, datesHandler, [(dates "1" "31", toJson true), (dates "1" "32", toJson false)]⟩,
 ⟨"Plugins.Social.TikTok", "paginationValid", ``NokoSpec.Plugins.Social.TikTok.paginationValid, paginationHandler, [(page "1" "1000", toJson true), (page "0" "1", toJson false)]⟩,
 ⟨"Plugins.Social.TikTok", "operationPath", ``NokoSpec.Plugins.Social.TikTok.operationPath, pathHandler, [(operation "ads.list", toJson (some "ad/get/")), (operation "no", Json.null)]⟩,
 ⟨"Plugins.Social.TikTok", "writeOperationAllowed", ``NokoSpec.Plugins.Social.TikTok.writeOperationAllowed, writeHandler, [(operation "ads.status.update", toJson true), (operation "ads.create", toJson false)]⟩]
end Oracle.Groups.PluginsSocial.TikTok
