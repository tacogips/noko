import Oracle.Codec.Combinators
import Oracle.Codec.Instances
import NokoSpec.Plugins.SocialWebApple.WebhookySecurity

namespace Oracle.Groups.PluginsSWA.WebhookySecurity
open Lean Oracle Oracle.Codec NokoSpec.Plugins.SocialWebApple.WebhookySecurity

def profileCodec : ObjectCodec SignatureProfile := variant
  (fun x => (match x with | .svixV1 => "svixV1" | .timestampBodyV1 => "timestampBodyV1", Json.mkObj []))
  [⟨"svixV1", [], fun _ => pure .svixV1⟩, ⟨"timestampBodyV1", [], fun _ => pure .timestampBodyV1⟩]
def messageCodec : ObjectCodec SignedMessage := struct
  [⟨"deliveryId", fun x => OracleEncode.encode x.deliveryId⟩, ⟨"timestamp", fun x => OracleEncode.encode x.timestamp⟩,
   ⟨"body", fun x => toJson x.body⟩]
  (fun j => do return ⟨← field OracleDecode.decode "deliveryId" j, ← field OracleDecode.decode "timestamp" j, ← field fromJson? "body" j⟩)
def closeCodec : ObjectCodec CloseOutcome := variant
  (fun x => (match x with | .policyRevoked1008 => "policyRevoked1008" | .normalClose1000 => "normalClose1000" | .goingAway1001 => "goingAway1001" | .transportError => "transportError" | .malformedFrame => "malformedFrame" | .canceled => "canceled", Json.mkObj []))
  [⟨"policyRevoked1008", [], fun _ => pure .policyRevoked1008⟩, ⟨"normalClose1000", [], fun _ => pure .normalClose1000⟩,
   ⟨"goingAway1001", [], fun _ => pure .goingAway1001⟩, ⟨"transportError", [], fun _ => pure .transportError⟩,
   ⟨"malformedFrame", [], fun _ => pure .malformedFrame⟩, ⟨"canceled", [], fun _ => pure .canceled⟩]
def actionCodec : ObjectCodec StreamAction := variant
  (fun x => (match x with | .stopTerminal => "stopTerminal" | .stopClean => "stopClean" | .reconnect => "reconnect", Json.mkObj []))
  [⟨"stopTerminal", [], fun _ => pure .stopTerminal⟩, ⟨"stopClean", [], fun _ => pure .stopClean⟩, ⟨"reconnect", [], fun _ => pure .reconnect⟩]
def sourceCodec : ObjectCodec SourceConfig := struct
  [⟨"sourceId", fun x => toJson x.sourceId⟩, ⟨"includeFetched", fun x => toJson x.includeFetched⟩]
  (fun j => do return ⟨← field fromJson? "sourceId" j, ← field fromJson? "includeFetched" j⟩)
def relayCodec : ObjectCodec RelayRecord := struct
  [⟨"t", fun x => OracleEncode.encode x.t⟩, ⟨"fetched", fun x => toJson x.fetched⟩, ⟨"payloadHash", fun x => toJson x.payloadHash⟩]
  (fun j => do return ⟨← field OracleDecode.decode "t" j, ← field fromJson? "fetched" j, ← field fromJson? "payloadHash" j⟩)
def ingestCodec : ObjectCodec RelayIngestResult := variant
  (fun x => match x with | .droppedFetched => ("droppedFetched", Json.mkObj []) | .accepted k => ("accepted", Json.mkObj [("dedupeKey", toJson k)]))
  [⟨"droppedFetched", [], fun _ => pure .droppedFetched⟩, ⟨"accepted", ["dedupeKey"], fun j => .accepted <$> field fromJson? "dedupeKey" j⟩]
def errorCodec : ObjectCodec VerifyError := variant
  (fun x => (match x with | .invalidMessageFraming => "invalidMessageFraming" | .timestampOutOfSkew => "timestampOutOfSkew" | .invalidSignature => "invalidSignature" | .invalidRetention => "invalidRetention" | .replayDetected => "replayDetected" | .replayCacheSaturated => "replayCacheSaturated", Json.mkObj []))
  [⟨"invalidMessageFraming", [], fun _ => pure .invalidMessageFraming⟩, ⟨"timestampOutOfSkew", [], fun _ => pure .timestampOutOfSkew⟩, ⟨"invalidSignature", [], fun _ => pure .invalidSignature⟩, ⟨"invalidRetention", [], fun _ => pure .invalidRetention⟩, ⟨"replayDetected", [], fun _ => pure .replayDetected⟩, ⟨"replayCacheSaturated", [], fun _ => pure .replayCacheSaturated⟩]
instance : OracleEncode VerifyError := ⟨errorCodec.encode⟩
instance : OracleDecode VerifyError := ⟨errorCodec.decode⟩
def replayEntryCodec : ObjectCodec ReplayEntry := struct
  [⟨"sourceId", fun x => toJson x.sourceId⟩, ⟨"replayId", fun x => toJson x.replayId⟩, ⟨"expiresAt", fun x => OracleEncode.encode x.expiresAt⟩]
  (fun j => do return ⟨← field fromJson? "sourceId" j, ← field fromJson? "replayId" j, ← field OracleDecode.decode "expiresAt" j⟩)
instance : OracleEncode ReplayEntry := ⟨replayEntryCodec.encode⟩
instance : OracleDecode ReplayEntry := ⟨replayEntryCodec.decode⟩
def storeCodec : ObjectCodec ReplayStore := struct
  [⟨"maxCapacity", fun x => OracleEncode.encode x.maxCapacity⟩, ⟨"entries", fun x => OracleEncode.encode x.entries⟩]
  (fun j => do return ⟨← field OracleDecode.decode "maxCapacity" j, ← field OracleDecode.decode "entries" j⟩)
instance : OracleEncode ReplayStore := ⟨storeCodec.encode⟩
instance : OracleDecode ReplayStore := ⟨storeCodec.decode⟩
def inputCodec : ObjectCodec HmacVerificationInput := struct
  [⟨"profile", fun x => profileCodec.encode x.profile⟩, ⟨"secret", fun x => toJson x.secret⟩, ⟨"msg", fun x => messageCodec.encode x.msg⟩, ⟨"candidateSigs", fun x => OracleEncode.encode x.candidateSigs⟩, ⟨"now", fun x => OracleEncode.encode x.now⟩, ⟨"maxSkew", fun x => OracleEncode.encode x.maxSkew⟩]
  (fun j => do return ⟨← field profileCodec.decode "profile" j, ← field fromJson? "secret" j, ← field messageCodec.decode "msg" j, ← field OracleDecode.decode "candidateSigs" j, ← field OracleDecode.decode "now" j, ← field OracleDecode.decode "maxSkew" j⟩)
end Oracle.Groups.PluginsSWA.WebhookySecurity
