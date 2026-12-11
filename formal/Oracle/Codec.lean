import Lean
import Oracle.Codec.Combinators

namespace Oracle.Codec
open Lean

def u64 (j : Json) : Except String Nat := do
  let s : String ← fromJson? j
  match s.toNat? with
  | some n =>
    if toString n == s && n < 18446744073709551616 then pure n
    else throw "expected canonical u64 string"
  | none => throw "expected canonical u64 string"

def i64 (j : Json) : Except String Int := do
  let s : String ← fromJson? j
  match s.toInt? with
  | some n =>
    if toString n == s && n ≥ -9223372036854775808 && n ≤ 9223372036854775807 then pure n
    else throw "expected canonical i64 string"
  | none => throw "expected canonical i64 string"

def optional (decode : Json → Except String α) (j : Json) : Except String (Option α) :=
  match j with
  | .null => .ok none
  | _ => some <$> decode j

def list (decode : Json → Except String α) (j : Json) : Except String (List α) := do
  let xs ← j.getArr?
  xs.toList.mapM decode

/-- Require exactly the keys of a canonical object. -/
def object (keys : List String) (j : Json) : Except String Unit := do
  let obj ← j.getObj?
  let actual := obj.toList.map Prod.fst
  if actual.length != keys.length || actual.any (fun k => !keys.contains k) then
    throw "unexpected or missing object field"

def encodeU64 (n : Nat) : Json := toJson (toString n)
def encodeI64 (n : Int) : Json := toJson (toString n)
def encodeOptional (encode : α → Json) : Option α → Json
  | none => .null
  | some a => encode a
def encodeList (encode : α → Json) (xs : List α) : Json :=
  .arr (xs.map encode).toArray
def encodeObject (fields : List (String × Json)) : Json := Json.mkObj fields
def encodeEnum (tag : String) (fields : List (String × Json)) : Json :=
  encodeObject (("kind", toJson tag) :: fields)
def encodeSortedMap (encode : α → Json) (xs : List (String × α)) : Json :=
  encodeList (fun (k, v) => .arr #[toJson k, encode v]) xs

/-- Read a named field from a JSON structure. -/
def field (decode : Json → Except String α) (name : String) (j : Json) : Except String α := do
  decode (← j.getObjVal? name)

/-- Decode a tagged enum by passing its discriminant and object to a caller. -/
def enum (decode : String → Json → Except String α) (j : Json) : Except String α := do
  let tag : String ← j.getObjValAs? String "kind"
  decode tag j

/-- Maps use an array of key/value pairs to preserve order and detect duplicates. -/
def sortedMap (decode : Json → Except String α) (j : Json) : Except String (List (String × α)) := do
  let entries ← j.getArr?
  let mut previous : Option String := none
  let mut result := []
  for entry in entries do
    let pair ← entry.getArr?
    if pair.size != 2 then throw "expected map entry pair"
    let key : String ← fromJson? pair[0]!
    if let some prev := previous then
      if !(prev < key) then throw "map keys must be strictly sorted"
    let value ← decode pair[1]!
    result := (key, value) :: result
    previous := some key
  return result.reverse

end Oracle.Codec
