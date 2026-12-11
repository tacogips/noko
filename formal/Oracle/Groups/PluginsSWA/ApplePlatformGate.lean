import Oracle.Entry
import Oracle.Groups.PluginsSWA.Codecs.ApplePlatformGate
namespace Oracle.Groups.PluginsSWA.ApplePlatformGate
open Lean Oracle NokoSpec.Plugins.SocialWebApple.ApplePlatformGate
private def obj := Json.mkObj
private def v (k : String) := obj [("kind", toJson k), ("fields", obj [])]
private def evaluatePlatformGateHandler (j : Json) : Except String Json := do
  Codec.object ["os", "cap"] j
  let os ← targetOSCodec.decode (← j.getObjVal? "os")
  let cap ← appleCapabilityKindCodec.decode (← j.getObjVal? "cap")
  return gateResultCodec.encode (evaluatePlatformGate os cap)
private def isAppleWorkflowIdHandler (j : Json) : Except String Json := do
  Codec.object ["id"] j
  let id ← j.getObjValAs? String "id"
  return toJson (isAppleWorkflowId id)
private def validateWorkflowPluginManifestHandler (j : Json) : Except String Json := do
  Codec.object ["pluginId"] j
  let pluginId ← j.getObjValAs? String "pluginId"
  return match validateWorkflowPluginManifest pluginId with | .ok () => obj [("ok", .null)] | .error e => obj [("error", manifestErrorCodec.encode e)]
private def resolveWorkflowPluginIdHandler (j : Json) : Except String Json := do
  Codec.object ["id"] j
  let id ← j.getObjValAs? String "id"
  return match resolveWorkflowPluginId id with | .ok x => obj [("ok", toJson x)] | .error e => obj [("error", manifestErrorCodec.encode e)]
private def authorizeAppleOpHandler (j : Json) : Except String Json := do
  Codec.object ["role", "op"] j
  let role ← appleRoleCodec.decode (← j.getObjVal? "role")
  let op ← appleOpKindCodec.decode (← j.getObjVal? "op")
  return toJson (authorizeAppleOp role op)
private def decideAppleWriteRetryHandler (j : Json) : Except String Json := do
  Codec.object ["f", "st"] j
  let f ← appleWriteFailureCodec.decode (← j.getObjVal? "f")
  let st ← appleWriteStateCodec.decode (← j.getObjVal? "st")
  return appleWriteDecisionCodec.encode (decideAppleWriteRetry f st)
private def appleRetryDelayHandler (j : Json) : Except String Json := do
  Codec.object ["initial", "attempt"] j
  let initial ← Codec.u64 (← j.getObjVal? "initial")
  let attempt ← Codec.u64 (← j.getObjVal? "attempt")
  return Codec.encodeU64 (appleRetryDelay initial attempt)
-- The platform and role gates follow their stated predicates; retries require a proven
-- pre-dispatch transient failure, and exponential delay is capped at 60.
def entries : List OracleEntry := [
  ⟨"Plugins.SocialWebApple.ApplePlatformGate", "evaluatePlatformGate", ``NokoSpec.Plugins.SocialWebApple.ApplePlatformGate.evaluatePlatformGate, evaluatePlatformGateHandler, [(obj [("os", v "macos"), ("cap", v "eventKit")], v "allowed"), (obj [("os", v "linux"), ("cap", v "eventKit")], v "platformUnavailable")]⟩,
  ⟨"Plugins.SocialWebApple.ApplePlatformGate", "isAppleWorkflowId", ``NokoSpec.Plugins.SocialWebApple.ApplePlatformGate.isAppleWorkflowId, isAppleWorkflowIdHandler, [(obj [("id", toJson "noko/apple-x")], toJson true), (obj [("id", toJson "other")], toJson false)]⟩,
  ⟨"Plugins.SocialWebApple.ApplePlatformGate", "validateWorkflowPluginManifest", ``NokoSpec.Plugins.SocialWebApple.ApplePlatformGate.validateWorkflowPluginManifest, validateWorkflowPluginManifestHandler, [(obj [("pluginId", toJson "other")], obj [("ok", .null)]), (obj [("pluginId", toJson "apple")], obj [("error", v "excludedByD16")])]⟩,
  ⟨"Plugins.SocialWebApple.ApplePlatformGate", "resolveWorkflowPluginId", ``NokoSpec.Plugins.SocialWebApple.ApplePlatformGate.resolveWorkflowPluginId, resolveWorkflowPluginIdHandler, [(obj [("id", toJson "other")], obj [("ok", toJson "other")]), (obj [("id", toJson "noko/apple-x")], obj [("error", v "excludedByD16")])]⟩,
  ⟨"Plugins.SocialWebApple.ApplePlatformGate", "authorizeAppleOp", ``NokoSpec.Plugins.SocialWebApple.ApplePlatformGate.authorizeAppleOp, authorizeAppleOpHandler, [(obj [("role", v "full"), ("op", v "mutation")], toJson true), (obj [("role", v "reader"), ("op", v "mutation")], toJson false)]⟩,
  ⟨"Plugins.SocialWebApple.ApplePlatformGate", "decideAppleWriteRetry", ``NokoSpec.Plugins.SocialWebApple.ApplePlatformGate.decideAppleWriteRetry, decideAppleWriteRetryHandler, [(obj [("f", obj [("definitelyNotDispatched", toJson true), ("transient", toJson true)]), ("st", obj [("retries", toJson "0"), ("maxRetries", toJson "1"), ("deadlineExceeded", toJson false)])], v "retry"), (obj [("f", obj [("definitelyNotDispatched", toJson false), ("transient", toJson true)]), ("st", obj [("retries", toJson "0"), ("maxRetries", toJson "1"), ("deadlineExceeded", toJson false)])], v "stopUnknown")]⟩,
  ⟨"Plugins.SocialWebApple.ApplePlatformGate", "appleRetryDelay", ``NokoSpec.Plugins.SocialWebApple.ApplePlatformGate.appleRetryDelay, appleRetryDelayHandler, [(obj [("initial", toJson "10"), ("attempt", toJson "1")], toJson "20"), (obj [("initial", toJson "10"), ("attempt", toJson "8")], toJson "60")]⟩,
]
end Oracle.Groups.PluginsSWA.ApplePlatformGate
