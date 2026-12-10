import Oracle.Codec.Instances
import NokoSpec.Plugins.Pdf.WriteTrees

namespace Oracle.Groups.PluginsPdf.WriteTrees
open Lean Oracle NokoSpec.Plugins.Pdf

/-- Explicit depth limits keep decoding total on hostile input. -/
def decodeOutline : Nat → Json → Except String OutlineTree
  | 0, _ => throw "outline depth exceeded"
  | fuel + 1, j => do
    Codec.object ["id", "dest", "closed", "children"] j
    let id ← Codec.u64 (← j.getObjVal? "id")
    let dest : Option Nat ← OracleDecode.decode (← j.getObjVal? "dest")
    let closed ← j.getObjValAs? Bool "closed"
    let children ← Codec.list (decodeOutline fuel) (← j.getObjVal? "children")
    return .item id dest closed children

mutual
  def encodeOutline : OutlineTree → Json
    | .item id dest closed children => Json.mkObj [
      ("id", Codec.encodeU64 id), ("dest", OracleEncode.encode dest),
      ("closed", toJson closed), ("children", .arr (encodeOutlines children).toArray)]
  def encodeOutlines : List OutlineTree → List Json
    | [] => []
    | t :: ts => encodeOutline t :: encodeOutlines ts
end

def decodeTree (decodeKey : Json → Except String Key) : Nat → Json → Except String (KeyTree Key)
  | 0, _ => throw "tree depth exceeded"
  | fuel + 1, j => do
    let kind ← j.getObjValAs? String "kind"
    if kind == "leaf" then
      Codec.object ["kind", "pairs"] j
      let pairs ← Codec.list (fun p => do
        let xs ← p.getArr?
        if xs.size != 2 then throw "expected pair"
        return (← decodeKey xs[0]!, ← Codec.u64 xs[1]!)) (← j.getObjVal? "pairs")
      return .leaf pairs
    else if kind == "branch" then
      Codec.object ["kind", "children"] j
      return .branch (← Codec.list (decodeTree decodeKey fuel) (← j.getObjVal? "children"))
    else throw "unknown tree kind"

mutual
  def encodeTree (encodeKey : Key → Json) : KeyTree Key → Json
    | .leaf pairs => Json.mkObj [("kind", toJson "leaf"), ("pairs", .arr (pairs.toArray.map fun (k, v) => .arr #[encodeKey k, Codec.encodeU64 v]))]
    | .branch children => Json.mkObj [("kind", toJson "branch"), ("children", .arr (encodeTrees encodeKey children).toArray)]
  def encodeTrees (encodeKey : Key → Json) : List (KeyTree Key) → List Json
    | [] => []
    | t :: ts => encodeTree encodeKey t :: encodeTrees encodeKey ts
end

mutual
  def encodeLimitedTree (encodeKey : Key → Json) : LimitedTree Key → Json
    | .leaf limits pairs => Json.mkObj [("kind", toJson "leaf"), ("limits", encodeLimits encodeKey limits),
        ("pairs", .arr (pairs.toArray.map fun (k, v) => .arr #[encodeKey k, Codec.encodeU64 v]))]
    | .branch limits children => Json.mkObj [("kind", toJson "branch"), ("limits", encodeLimits encodeKey limits),
        ("children", .arr (encodeLimitedTrees encodeKey children).toArray)]
  def encodeLimitedTrees (encodeKey : Key → Json) : List (LimitedTree Key) → List Json
    | [] => []
    | t :: ts => encodeLimitedTree encodeKey t :: encodeLimitedTrees encodeKey ts
  def encodeLimits (encodeKey : Key → Json) : Option (Key × Key) → Json
    | none => .null
    | some (a, b) => .arr #[encodeKey a, encodeKey b]
end

end Oracle.Groups.PluginsPdf.WriteTrees
