import Oracle.Table
import Oracle.StrictJson

namespace Oracle
open Lean

def respond (line : String) : Json := Id.run do
  let parsed := StrictJson.parse line
  let id := match parsed with
    | .ok req =>
      match req.getObjValAs? Nat "id" with
      | .ok n => if n < 18446744073709551616 then req.getObjValD "id" else Json.null
      | .error _ => Json.null
    | .error _ => Json.null
  let result : Except String Json := do
    let req ← parsed
    let requestId : Nat ← req.getObjValAs? Nat "id"
    if requestId ≥ 18446744073709551616 then throw "id out of range"
    let moduleName : String ← req.getObjValAs? String "module"
    let functionName : String ← req.getObjValAs? String "fn"
    if !(registry.any fun entry => entry.1 == moduleName) then throw "unknown module"
    if !(registry.contains (moduleName, functionName)) then throw "unknown function"
    let args ← req.getObjVal? "args"
    dispatch moduleName functionName args
  match result with
  | .ok value => return Json.mkObj [("id", id), ("ok", toJson true), ("result", value)]
  | .error err => return Json.mkObj [("id", id), ("ok", toJson false), ("error", toJson err)]
end Oracle
