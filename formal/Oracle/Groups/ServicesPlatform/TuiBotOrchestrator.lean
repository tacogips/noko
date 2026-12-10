import Oracle.Entry
import NokoSpec.Services.TuiBotOrchestrator
namespace Oracle.Groups.ServicesPlatform.TuiBotOrchestrator
open Lean Oracle NokoSpec.Services.TuiBotOrchestrator
private def decodeCaps (j : Json) : Except String SandboxCaps := do
  return ⟨← j.getObjValAs? Bool "allowWorkspaceWrite", ← j.getObjValAs? Bool "allowNetwork", ← j.getObjValAs? Bool "allowMutatingPlugins"⟩
private def encodeCaps (c : SandboxCaps) : Json := Json.mkObj [("allowWorkspaceWrite", toJson c.allowWorkspaceWrite), ("allowNetwork", toJson c.allowNetwork), ("allowMutatingPlugins", toJson c.allowMutatingPlugins)]
private def handler (j : Json) : Except String Json := do
  return encodeCaps (intersectCaps (← decodeCaps (← j.getObjVal? "ceiling")) (← decodeCaps (← j.getObjVal? "requested")))
private def caps (w n p : Bool) := Json.mkObj [("allowWorkspaceWrite", toJson w), ("allowNetwork", toJson n), ("allowMutatingPlugins", toJson p)]
def entries : List OracleEntry := [
  ⟨"Services.TuiBotOrchestrator", "intersectCaps", ``intersectCaps, handler,
    [(Json.mkObj [("ceiling", caps true false true), ("requested", caps false true true)], caps false false true),
     (Json.mkObj [("ceiling", caps true true true), ("requested", caps true true true)], caps true true true)]⟩]
end Oracle.Groups.ServicesPlatform.TuiBotOrchestrator
