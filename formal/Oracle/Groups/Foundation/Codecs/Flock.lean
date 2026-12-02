import Oracle.Groups.Foundation.Codecs
namespace Oracle.Groups.Foundation.Flock
open Lean Oracle NokoSpec.Foundation.Flock

def decodeHolder (j : Json) : Except String HolderEntry := do
  Codec.object ["holder", "depth"] j
  return ⟨← Codec.u64 (← j.getObjVal? "holder"), ← Codec.u64 (← j.getObjVal? "depth")⟩
def encodeHolder (h : HolderEntry) : Json := Json.mkObj
  [("holder", Codec.encodeU64 h.holder), ("depth", Codec.encodeU64 h.depth)]
def decodeHolders (j : Json) : Except String (List HolderEntry) := Codec.list decodeHolder j
def encodeHolders (hs : List HolderEntry) : Json := Codec.encodeList encodeHolder hs
def decodeIds (j : Json) : Except String (List Nat) := Codec.list Codec.u64 j
def decodeMode (j : Json) : Except String LockMode := do
  let v : String ← fromJson? j
  match v with
  | "exclusive" => pure .exclusive
  | "shared" => pure .shared
  | _ => throw "unknown lock mode"
def encodeMode : LockMode → Json
  | .exclusive => toJson "exclusive"
  | .shared => toJson "shared"
def decodeEntry (j : Json) : Except String LockEntry := do
  Codec.object ["mode", "osLocked", "holders"] j
  return ⟨← decodeMode (← j.getObjVal? "mode"), ← j.getObjValAs? Bool "osLocked", ← decodeHolders (← j.getObjVal? "holders")⟩
def encodeEntry (e : LockEntry) : Json := Json.mkObj
  [("mode", encodeMode e.mode), ("osLocked", toJson e.osLocked), ("holders", encodeHolders e.holders)]
def decodeRegistry (j : Json) : Except String Registry := Codec.list (fun p => do
  let xs ← p.getArr?
  if xs.size != 2 then throw "expected pair"
  return (← fromJson? xs[0]!, ← decodeEntry xs[1]!)) j
def encodeRegistry (r : Registry) : Json := Codec.encodeList (fun (k, v) => toJson [toJson k, encodeEntry v]) r
end Oracle.Groups.Foundation.Flock
