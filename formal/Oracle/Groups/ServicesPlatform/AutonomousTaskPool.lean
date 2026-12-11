import Oracle.Entry
import NokoSpec.Services.AutonomousTaskPool
namespace Oracle.Groups.ServicesPlatform.AutonomousTaskPool
open Lean Oracle NokoSpec.Services.AutonomousTaskPool
private def profile (j : Json) : Except String PoolProfile := do
  match ← j.getStr? with
  | "economy" => return .economy
  | "throughput" => return .throughput
  | _ => throw "invalid pool profile"
private def handler (j : Json) : Except String Json := do
  let host ← Codec.u64 (← j.getObjVal? "hostMax")
  let req ← Codec.u64 (← j.getObjVal? "requestedMax")
  let hp ← profile (← j.getObjVal? "hostProfile")
  let rp ← profile (← j.getObjVal? "requestProfile")
  return Codec.encodeU64 (resolveEffectiveMaxSlots host req hp rp)
private def args (hp rp : String) := Json.mkObj [("hostMax", toJson ("8" : String)), ("requestedMax", toJson ("4" : String)), ("hostProfile", toJson hp), ("requestProfile", toJson rp)]
def entries : List OracleEntry := [
  ⟨"Services.AutonomousTaskPool", "resolveEffectiveMaxSlots", ``resolveEffectiveMaxSlots, handler,
    [(args "economy" "throughput", toJson ("1" : String)), (args "throughput" "throughput", toJson ("4" : String))]⟩]
end Oracle.Groups.ServicesPlatform.AutonomousTaskPool
