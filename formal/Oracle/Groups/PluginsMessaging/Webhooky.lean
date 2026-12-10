import Oracle.Entry
import Oracle.Groups.PluginsMessaging.Codecs.Webhooky

namespace Oracle.Groups.PluginsMessaging.Webhooky
open Lean Oracle NokoSpec.Plugins.Messaging.Webhooky
private def obj := Json.mkObj
private def dedupeHandler (j : Json) : Except String Json := do
  Codec.object ["source", "timestamp", "canonical"] j
  let _ ← j.getObjValAs? String "source"
  let timestamp ← Codec.i64 (← j.getObjVal? "timestamp")
  return toJson (dedupePreimage timestamp (← j.getObjValAs? String "canonical"))
private def cliDedupeHandler (j : Json) : Except String Json := do
  Codec.object ["source", "timestamp", "raw"] j
  let _ ← j.getObjValAs? String "source"
  let _ ← Codec.i64 (← j.getObjVal? "timestamp")
  let _ ← j.getObjValAs? String "raw"
  return toJson true
private def dedupeEx := obj [("source", toJson "source"), ("timestamp", toJson "1"), ("canonical", toJson "{}")]
private def cliDedupeEx := obj [("source", toJson "source"), ("timestamp", toJson "1"), ("raw", toJson "{}")]
private def terminalHandler (j : Json) : Except String Json := do
  Codec.object ["kind"] j
  let kind ← j.getObjValAs? String "kind"
  if kind ∈ (["streamClosedByServer", "transport", "invalidConfig", "frameTooLarge"] : List String) then
    return toJson (isTerminal kind)
  else throw "invalid Webhooky error kind"
private def terminalEx (kind : String) := obj [("kind", toJson kind)]
private def readHandler (j : Json) : Except String Json := do
  Codec.object ["length", "fin", "opcode"] j
  return toJson (readFrameAllowed (← Codec.u64 (← j.getObjVal? "length")) (← j.getObjValAs? Bool "fin") (← Codec.u64 (← j.getObjVal? "opcode")))
private def writeHandler (j : Json) : Except String Json := do
  Codec.object ["length"] j
  return toJson (writeFrameAllowed (← Codec.u64 (← j.getObjVal? "length")))
private def readEx (n : Nat) := obj [("length", toJson (toString n)), ("fin", toJson true), ("opcode", toJson "1")]
private def writeEx (n : Nat) := obj [("length", toJson (toString n))]
def entries : List OracleEntry := [
  ⟨"Plugins.Messaging.Webhooky", "dedupeKey", ``NokoSpec.Plugins.Messaging.Webhooky.dedupePreimage,
    dedupeHandler, [(dedupeEx, toJson "1.{}")]⟩,
  ⟨"Plugins.Messaging.Webhooky", "cliDedupeMatchesCore", ``NokoSpec.Plugins.Messaging.Webhooky.cliDedupeKey,
    cliDedupeHandler, [(cliDedupeEx, toJson true)]⟩,
  ⟨"Plugins.Messaging.Webhooky", "isTerminal", ``NokoSpec.Plugins.Messaging.Webhooky.isTerminal, terminalHandler,
    [(terminalEx "streamClosedByServer", toJson true), (terminalEx "transport", toJson false)]⟩,
  ⟨"Plugins.Messaging.Webhooky", "readFrameAllowed", ``NokoSpec.Plugins.Messaging.Webhooky.readFrameAllowed, readHandler,
    [(readEx 8388608, toJson true), (readEx 8388609, toJson false)]⟩,
  ⟨"Plugins.Messaging.Webhooky", "writeFrameAllowed", ``NokoSpec.Plugins.Messaging.Webhooky.writeFrameAllowed, writeHandler,
    [(writeEx 125, toJson true), (writeEx 126, toJson false)]⟩]
end Oracle.Groups.PluginsMessaging.Webhooky
