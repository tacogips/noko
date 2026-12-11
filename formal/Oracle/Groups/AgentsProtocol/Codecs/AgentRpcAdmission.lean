import Oracle.Codec
import NokoSpec.Agents.AgentRpcAdmission

namespace Oracle.Groups.AgentsProtocol.AgentRpcAdmission
open Lean Oracle NokoSpec.Agents.AgentRpcAdmission

def driverCodec : Codec.ObjectCodec Driver := Codec.variant
  (fun v => match v with
    | .openCode => ("openCode", Json.mkObj [])
    | .pi => ("pi", Json.mkObj []))
  [⟨"openCode", [], fun _ => pure .openCode⟩, ⟨"pi", [], fun _ => pure .pi⟩]

def decodeRequest (j : Json) : Except String Request := do
  Codec.object ["driver", "launcherVerified", "model", "grantedModels",
    "liveGrant", "credentialPresent", "tools", "approvedTools"] j
  return ⟨← driverCodec.decode (← j.getObjVal? "driver"),
    ← j.getObjValAs? Bool "launcherVerified",
    ← j.getObjValAs? String "model", ← j.getObjValAs? (List String) "grantedModels",
    ← j.getObjValAs? Bool "liveGrant", ← j.getObjValAs? Bool "credentialPresent",
    ← j.getObjValAs? (List String) "tools", ← j.getObjValAs? (List String) "approvedTools"⟩
end Oracle.Groups.AgentsProtocol.AgentRpcAdmission
