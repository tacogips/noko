import Oracle.Entry
import Oracle.Groups.AgentsProtocol.Codecs.TypeSafeDecision

namespace Oracle.Groups.AgentsProtocol.TypeSafeDecision
open Lean Oracle NokoSpec.Agents.TypeSafeDecision
private def obj := Json.mkObj
private def variant (kind : String) : Json := obj [("kind", toJson kind), ("fields", obj [])]
private def typed (id kind : String) : Json := toJson [toJson id, variant kind]
private def handler (j : Json) : Except String Json := do
  Codec.object ["questions", "answers"] j
  let q ← Codec.list decodeTypedId (← j.getObjVal? "questions")
  let a ← Codec.list decodeTypedId (← j.getObjVal? "answers")
  return toJson (accepts q a)
-- One matching ID and kind satisfies the gate; a different kind fails membership.
def entries : List OracleEntry := [
  ⟨"Agents.TypeSafeDecision", "accepts", ``NokoSpec.Agents.TypeSafeDecision.accepts, handler,
   [(obj [("questions", toJson [typed "q" "choice"]), ("answers", toJson [typed "q" "choice"])], toJson true),
    (obj [("questions", toJson [typed "q" "choice"]), ("answers", toJson [typed "q" "score"])], toJson false)]⟩]
end Oracle.Groups.AgentsProtocol.TypeSafeDecision
