import Oracle.Entry

namespace Oracle
open Lean

def decodePolicy (j : Json) : Except String NokoSpec.Foundation.Retry.Policy := do
  Codec.object ["maxAttempts", "baseMs", "maxDelayMs", "maxElapsedMs", "maxExponent"] j
  return ⟨← decodeNat64 (← j.getObjVal? "maxAttempts"),
    ← decodeNat64 (← j.getObjVal? "baseMs"),
    ← Codec.optional decodeNat64 (← j.getObjVal? "maxDelayMs"),
    ← Codec.optional decodeNat64 (← j.getObjVal? "maxElapsedMs"),
    ← decodeNat64 (← j.getObjVal? "maxExponent")⟩

def decodeJitter (j : Json) : Except String NokoSpec.Foundation.Retry.Jitter := do
  Codec.enum (fun tag j => match tag with
  | "none" => do Codec.object ["kind"] j; pure .none
  | "deterministic" => do
    Codec.object ["kind", "fractionBps"] j
    return .deterministic (← decodeNat64 (← j.getObjVal? "fractionBps"))
  | "uniform" => do
    Codec.object ["kind", "factorBps"] j
    return .uniform (← decodeNat64 (← j.getObjVal? "factorBps"))
  | _ => throw "unknown jitter kind") j
open NokoSpec.Foundation.CliArgs

def cliTokenCodec : Codec.ObjectCodec Token := Codec.variant
  (fun x => match x with
    | .longFlag n => ("longFlag", Json.mkObj [("name", toJson n)])
    | .shortFlag n => ("shortFlag", Json.mkObj [("name", toJson n)])
    | .attachedValue f v => ("attachedValue", Json.mkObj [("flag", toJson f), ("value", toJson v)])
    | .terminator => ("terminator", Json.mkObj [])
    | .positional v => ("positional", Json.mkObj [("value", toJson v)]))
  [⟨"longFlag", ["name"], fun j => .longFlag <$> j.getObjValAs? String "name"⟩,
   ⟨"shortFlag", ["name"], fun j => .shortFlag <$> j.getObjValAs? String "name"⟩,
   ⟨"attachedValue", ["flag", "value"], fun j => do
     return .attachedValue (← j.getObjValAs? String "flag") (← j.getObjValAs? String "value")⟩,
   ⟨"terminator", [], fun _ => pure .terminator⟩,
   ⟨"positional", ["value"], fun j => .positional <$> j.getObjValAs? String "value"⟩]
end Oracle
