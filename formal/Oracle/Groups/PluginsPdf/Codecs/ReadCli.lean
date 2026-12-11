import Oracle.Codec.Instances

namespace Oracle.Groups.PluginsPdf.ReadCli
open Lean Oracle

def decodeKey (j : Json) : Except String String := do
  Codec.object ["key"] j
  j.getObjValAs? String "key"

def decodeKeys (j : Json) : Except String (List String) := do
  Codec.object ["keys"] j
  Codec.list fromJson? (← j.getObjVal? "keys")

end Oracle.Groups.PluginsPdf.ReadCli

namespace Oracle.Groups.PluginsPdf.ReadCli
open Lean Oracle

def decodeWorkerBytes (j : Json) : Except String (List Nat) := do
  Codec.object ["bytes"] j
  Codec.list (fun item => do
    let n ← fromJson? item
    if n < 256 then pure n else throw "byte out of range") (← j.getObjVal? "bytes")

def decodeWorkerKind (j : Json) : Except String String := do
  Codec.object ["kind"] j
  j.getObjValAs? String "kind"

end Oracle.Groups.PluginsPdf.ReadCli

namespace Oracle.Groups.PluginsPdf.ReadCli
open Lean Oracle

def decodeWorkerEncoded (j : Json) : Except String String := do
  Codec.object ["encoded"] j
  j.getObjValAs? String "encoded"

end Oracle.Groups.PluginsPdf.ReadCli
