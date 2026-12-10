import Oracle.Entry
import Oracle.Groups.AgentsProtocol.Codecs.AgentRpcAdmission

namespace Oracle.Groups.AgentsProtocol.AgentRpcAdmission
open Lean Oracle NokoSpec.Agents.AgentRpcAdmission
private def obj := Json.mkObj
private def handler (j : Json) : Except String Json := do
  Codec.object ["request"] j
  return toJson (admit (← decodeRequest (← j.getObjVal? "request")))
private def permissionHandler (j : Json) : Except String Json := do
  Codec.object ["granted"] j
  let result := opencodePermission (← j.getObjValAs? Bool "granted")
  return toJson (match result with | .deny => "deny" | .allowOnce => "allowOnce" | .allowAlways => "allowAlways")
private def cancelHandler (j : Json) : Except String Json := do
  Codec.object ["elapsed", "grace"] j
  return toJson (cancelTerminal (← Codec.field Codec.u64 "elapsed" j) (← Codec.field Codec.u64 "grace" j))
private def sample (verified live credential : Bool) (model : String)
    (granted tools approved : List String) : Json := obj [("request", obj [
  ("driver", obj [("kind", toJson "pi"), ("fields", obj [])]),
  ("launcherVerified", toJson verified),
  ("model", toJson model), ("grantedModels", toJson granted),
  ("liveGrant", toJson live), ("credentialPresent", toJson credential),
  ("tools", toJson tools), ("approvedTools", toJson approved)])]
def entries : List OracleEntry := [
  ⟨"Agents.AgentRpcAdmission", "admit", ``admit, handler,
    [(sample true false false "pi" [] [] [], toJson true),
     (sample false false false "pi" [] [] [], toJson false),
     (sample true false true "pi" [] [] [], toJson false),
     (sample true false false "pi" [] ["shell"] [], toJson false),
     (sample true false false "provider/unknown" ["provider/approved"] [] [], toJson false)]⟩,
  ⟨"Agents.AgentRpcAdmission", "opencodePermission", ``opencodePermission, permissionHandler,
    [(obj [("granted", toJson false)], toJson "deny"),
     (obj [("granted", toJson true)], toJson "allowOnce")]⟩,
  ⟨"Agents.AgentRpcAdmission", "cancelTerminal", ``cancelTerminal, cancelHandler,
    [(obj [("elapsed", Codec.encodeU64 3), ("grace", Codec.encodeU64 3)], toJson true),
     (obj [("elapsed", Codec.encodeU64 2), ("grace", Codec.encodeU64 3)], toJson false)]⟩]
end Oracle.Groups.AgentsProtocol.AgentRpcAdmission
