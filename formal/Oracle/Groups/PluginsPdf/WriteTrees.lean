import Oracle.Entry
import Oracle.Groups.PluginsPdf.Codecs.WriteTrees

namespace Oracle.Groups.PluginsPdf.WriteTrees
open Lean Oracle NokoSpec.Plugins.Pdf

private def promoteHandler (j : Json) : Except String Json := do
  Codec.object ["removed", "tree"] j
  let removed : List Nat ← OracleDecode.decode (← j.getObjVal? "removed")
  let tree ← decodeOutline 9 (← j.getObjVal? "tree")
  return .arr (encodeOutlines (promoteOutline removed tree)).toArray

private def relinkHandler (j : Json) : Except String Json := do
  Codec.object ["parent", "trees"] j
  let parent : Option Nat ← OracleDecode.decode (← j.getObjVal? "parent")
  let trees ← Codec.list (decodeOutline 9) (← j.getObjVal? "trees")
  return .arr ((relink parent trees).map fun link => Json.mkObj [
    ("id", Codec.encodeU64 link.id), ("parent", OracleEncode.encode link.parent),
    ("first", OracleEncode.encode link.first), ("last", OracleEncode.encode link.last),
    ("prev", OracleEncode.encode link.prev), ("next", OracleEncode.encode link.next),
    ("count", toJson (toString link.count))]).toArray

private def decodeBytes (j : Json) : Except String (List UInt8) := OracleDecode.decode j
private def encodeBytes (v : List UInt8) : Json := OracleEncode.encode v

private def pruneNameHandler (j : Json) : Except String Json := do
  Codec.object ["removed", "tree"] j
  let removed : List Nat ← OracleDecode.decode (← j.getObjVal? "removed")
  let tree ← decodeTree decodeBytes 9 (← j.getObjVal? "tree")
  return match pruneNameTree removed tree with
    | none => .null | some t => encodeTree encodeBytes t

private def pruneNumberHandler (j : Json) : Except String Json := do
  Codec.object ["removed", "tree"] j
  let removed : List Nat ← OracleDecode.decode (← j.getObjVal? "removed")
  let tree ← decodeTree Codec.u64 9 (← j.getObjVal? "tree")
  return match pruneNumberTree removed tree with
    | none => .null | some t => encodeTree Codec.encodeU64 t

private def nameLimitsHandler (j : Json) : Except String Json := do
  Codec.object ["tree"] j
  let tree ← decodeTree decodeBytes 9 (← j.getObjVal? "tree")
  return encodeLimitedTree encodeBytes (recomputeNameLimits tree)

private def numberLimitsHandler (j : Json) : Except String Json := do
  Codec.object ["tree"] j
  let tree ← decodeTree Codec.u64 9 (← j.getObjVal? "tree")
  return encodeLimitedTree Codec.encodeU64 (recomputeNumberLimits tree)

private def namePairs : List (List UInt8 × Nat) := [([65], 1), ([90], 2)]
private def numberPairs : List (Nat × Nat) := [(4, 1), (9, 2)]
private def nameTree := encodeTree encodeBytes (.leaf namePairs)
private def numberTree := encodeTree Codec.encodeU64 (.leaf numberPairs)
private def nameKept := encodeTree encodeBytes (.leaf [([90], 2)])
private def numberKept := encodeTree Codec.encodeU64 (.leaf [(9, 2)])
private def nameLimited := encodeLimitedTree encodeBytes (.leaf none namePairs)
private def numberLimited := encodeLimitedTree Codec.encodeU64 (.leaf none numberPairs)
private def child := Json.mkObj [("id", toJson "2"), ("dest", .null), ("closed", toJson false),
  ("children", toJson (#[] : Array Json))]
private def tree := Json.mkObj [("id", toJson "1"), ("dest", toJson "3"), ("closed", toJson true),
  ("children", toJson #[child])]
private def linkedTree := Json.mkObj [("id", toJson "1"), ("parent", .null),
  ("first", toJson "2"), ("last", toJson "2"), ("prev", .null), ("next", .null),
  ("count", toJson "-1")]
private def linkedChild := Json.mkObj [("id", toJson "2"), ("parent", toJson "1"),
  ("first", .null), ("last", .null), ("prev", .null), ("next", .null),
  ("count", toJson "0")]
private def removedOne := OracleEncode.encode ([1] : List Nat)

def entries : List OracleEntry := [
  ⟨"Plugins.Pdf.WriteTrees", "relink", ``NokoSpec.Plugins.Pdf.relink, relinkHandler,
    [(Json.mkObj [("parent", .null), ("trees", toJson #[tree])], toJson #[linkedTree, linkedChild])]⟩,
  ⟨"Plugins.Pdf.WriteTrees", "pruneNameTree", ``NokoSpec.Plugins.Pdf.pruneNameTree, pruneNameHandler,
    [(Json.mkObj [("removed", removedOne), ("tree", nameTree)], nameKept)]⟩,
  ⟨"Plugins.Pdf.WriteTrees", "pruneNumberTree", ``NokoSpec.Plugins.Pdf.pruneNumberTree, pruneNumberHandler,
    [(Json.mkObj [("removed", removedOne), ("tree", numberTree)], numberKept)]⟩,
  ⟨"Plugins.Pdf.WriteTrees", "recomputeNameLimits", ``NokoSpec.Plugins.Pdf.recomputeNameLimits, nameLimitsHandler,
    [(Json.mkObj [("tree", nameTree)], nameLimited)]⟩,
  ⟨"Plugins.Pdf.WriteTrees", "recomputeNumberLimits", ``NokoSpec.Plugins.Pdf.recomputeNumberLimits, numberLimitsHandler,
    [(Json.mkObj [("tree", numberTree)], numberLimited)]⟩,
  ⟨"Plugins.Pdf.WriteTrees", "promoteOutline", ``NokoSpec.Plugins.Pdf.promoteOutline, promoteHandler,
    [(Json.mkObj [("removed", OracleEncode.encode ([3] : List Nat)), ("tree", tree)], toJson #[child])]⟩]

end Oracle.Groups.PluginsPdf.WriteTrees
