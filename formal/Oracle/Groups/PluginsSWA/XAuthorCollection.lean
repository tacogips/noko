import Oracle.Entry
import Oracle.Groups.PluginsSWA.Codecs.XAuthorCollection
namespace Oracle.Groups.PluginsSWA.XAuthorCollection
open Lean Oracle NokoSpec.Plugins.SocialWebApple.XAuthorCollection
private def obj := Json.mkObj
private def gateHandler (j : Json) : Except String Json := do
  Codec.object ["gate"] j
  return toJson (canSearch (← gateCodec.decode (← j.getObjVal? "gate")))
private def coverageHandler (j : Json) : Except String Json := do
  Codec.object ["request", "covered", "utcDayStart"] j
  let request ← windowCodec.decode (← j.getObjVal? "request")
  let covered ← windowCodec.decode (← j.getObjVal? "covered")
  let day ← Codec.u64 (← j.getObjVal? "utcDayStart")
  return match reusableCoverage request covered day with | none => .null | some w => windowCodec.encode w
private def savedHandler (j : Json) : Except String Json := do
  Codec.object ["previous", "highWater", "finished", "failed"] j
  let previous : Option String ← fromJson? (← j.getObjVal? "previous")
  let highWater : Option String ← fromJson? (← j.getObjVal? "highWater")
  let finished ← j.getObjValAs? Bool "finished"
  let failed ← j.getObjValAs? Bool "failed"
  return toJson (savedSince previous highWater finished failed)
private def gate (d : Bool) := obj [("ownerVerified", toJson true), ("cursorPreflight", toJson true), ("budgetAvailable", toJson true), ("deadlineAvailable", toJson d)]
private def window (a b : String) := obj [("start", toJson a), ("stop", toJson b)]
-- All four gates must pass; intersection [10,13) is empty when the day starts at 10.
-- Only a finished, successful scan advances the saved watermark.
def entries : List OracleEntry := [
  ⟨"Plugins.SocialWebApple.XAuthorCollection", "canSearch", ``NokoSpec.Plugins.SocialWebApple.XAuthorCollection.canSearch, gateHandler, [(obj [("gate", gate true)], toJson true), (obj [("gate", gate false)], toJson false)]⟩,
  ⟨"Plugins.SocialWebApple.XAuthorCollection", "reusableCoverage", ``NokoSpec.Plugins.SocialWebApple.XAuthorCollection.reusableCoverage, coverageHandler, [(obj [("request", window "10" "20"), ("covered", window "5" "15"), ("utcDayStart", toJson "13")], window "10" "13"), (obj [("request", window "10" "20"), ("covered", window "5" "15"), ("utcDayStart", toJson "10")], .null)]⟩,
  ⟨"Plugins.SocialWebApple.XAuthorCollection", "savedSince", ``NokoSpec.Plugins.SocialWebApple.XAuthorCollection.savedSince, savedHandler, [(obj [("previous", toJson (some "old")), ("highWater", toJson (some "new")), ("finished", toJson true), ("failed", toJson false)], toJson (some "new")), (obj [("previous", toJson (some "old")), ("highWater", toJson (some "new")), ("finished", toJson true), ("failed", toJson true)], toJson (some "old"))]⟩]
end Oracle.Groups.PluginsSWA.XAuthorCollection
