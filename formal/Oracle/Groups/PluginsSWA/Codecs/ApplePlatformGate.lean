import Oracle.Codec.Combinators
import Oracle.Codec.Instances
import NokoSpec.Plugins.SocialWebApple.ApplePlatformGate
namespace Oracle.Groups.PluginsSWA.ApplePlatformGate
open Lean Oracle Oracle.Codec NokoSpec.Plugins.SocialWebApple.ApplePlatformGate
def targetOSCodec : ObjectCodec TargetOS := variant
  (fun x => (match x with | .macos => "macos" | .linux => "linux" | .other => "other", Json.mkObj []))
  [⟨"macos", [], fun _ => pure .macos⟩, ⟨"linux", [], fun _ => pure .linux⟩, ⟨"other", [], fun _ => pure .other⟩]
def appleRoleCodec : ObjectCodec AppleRole := variant
  (fun x => (match x with | .full => "full" | .reader => "reader", Json.mkObj []))
  [⟨"full", [], fun _ => pure .full⟩, ⟨"reader", [], fun _ => pure .reader⟩]
def appleCapabilityKindCodec : ObjectCodec AppleCapabilityKind := variant
  (fun x => (match x with | .eventKit => "eventKit" | .notifications => "notifications" | .accessibility => "accessibility" | .phoneAudio => "phoneAudio" | .liveNotesMail => "liveNotesMail" | .pureSchemaValidation => "pureSchemaValidation", Json.mkObj []))
  [⟨"eventKit", [], fun _ => pure .eventKit⟩, ⟨"notifications", [], fun _ => pure .notifications⟩, ⟨"accessibility", [], fun _ => pure .accessibility⟩, ⟨"phoneAudio", [], fun _ => pure .phoneAudio⟩, ⟨"liveNotesMail", [], fun _ => pure .liveNotesMail⟩, ⟨"pureSchemaValidation", [], fun _ => pure .pureSchemaValidation⟩]
def gateResultCodec : ObjectCodec GateResult := variant
  (fun x => (match x with | .allowed => "allowed" | .platformUnavailable => "platformUnavailable", Json.mkObj []))
  [⟨"allowed", [], fun _ => pure .allowed⟩, ⟨"platformUnavailable", [], fun _ => pure .platformUnavailable⟩]
def manifestErrorCodec : ObjectCodec ManifestError := variant
  (fun x => (match x with | .excludedByD16 => "excludedByD16", Json.mkObj []))
  [⟨"excludedByD16", [], fun _ => pure .excludedByD16⟩]
def appleOpKindCodec : ObjectCodec AppleOpKind := variant
  (fun x => (match x with | .query => "query" | .mutation => "mutation" | .hiddenPhoneAudio => "hiddenPhoneAudio", Json.mkObj []))
  [⟨"query", [], fun _ => pure .query⟩, ⟨"mutation", [], fun _ => pure .mutation⟩, ⟨"hiddenPhoneAudio", [], fun _ => pure .hiddenPhoneAudio⟩]
def appleWriteDecisionCodec : ObjectCodec AppleWriteDecision := variant
  (fun x => (match x with | .retry => "retry" | .stopFailed => "stopFailed" | .stopUnknown => "stopUnknown", Json.mkObj []))
  [⟨"retry", [], fun _ => pure .retry⟩, ⟨"stopFailed", [], fun _ => pure .stopFailed⟩, ⟨"stopUnknown", [], fun _ => pure .stopUnknown⟩]
def appleWriteFailureCodec : ObjectCodec AppleWriteFailure := struct
  [⟨"definitelyNotDispatched", fun x => toJson x.definitelyNotDispatched⟩, ⟨"transient", fun x => toJson x.transient⟩]
  (fun j => do
    return ⟨← j.getObjValAs? Bool "definitelyNotDispatched", ← j.getObjValAs? Bool "transient"⟩)
def appleWriteStateCodec : ObjectCodec AppleWriteState := struct
  [⟨"retries", fun x => Codec.encodeU64 x.retries⟩, ⟨"maxRetries", fun x => Codec.encodeU64 x.maxRetries⟩, ⟨"deadlineExceeded", fun x => toJson x.deadlineExceeded⟩]
  (fun j => do
    return ⟨← Codec.u64 (← j.getObjVal? "retries"), ← Codec.u64 (← j.getObjVal? "maxRetries"), ← j.getObjValAs? Bool "deadlineExceeded"⟩)
end Oracle.Groups.PluginsSWA.ApplePlatformGate
