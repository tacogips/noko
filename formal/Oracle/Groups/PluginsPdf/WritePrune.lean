import Oracle.Entry
import Oracle.Groups.PluginsPdf.Codecs.WritePrune

namespace Oracle.Groups.PluginsPdf.WritePrune
open Lean Oracle NokoSpec.Plugins.Pdf

private def reachableHandler (j : Json) : Except String Json := do
  Codec.object ["doc", "root"] j
  let doc ← decodeDoc (← j.getObjVal? "doc")
  let root ← Codec.u64 (← j.getObjVal? "root")
  return OracleEncode.encode (reachable doc root)

private def avoidingHandler (j : Json) : Except String Json := do
  Codec.object ["doc", "root", "removed"] j
  let doc ← decodeDoc (← j.getObjVal? "doc")
  let root ← Codec.u64 (← j.getObjVal? "root")
  let removed : List Nat ← OracleDecode.decode (← j.getObjVal? "removed")
  return OracleEncode.encode (reachAvoiding doc root removed)

private def targetRemovedHandler (j : Json) : Except String Json := do
  Codec.object ["env", "removed", "fuel", "dest"] j
  let env ← decodeDestinationEnv (← j.getObjVal? "env")
  let removed : List Nat ← OracleDecode.decode (← j.getObjVal? "removed")
  let fuel ← Codec.u64 (← j.getObjVal? "fuel")
  let dest ← decodeDestination (← j.getObjVal? "dest")
  return toJson (targetRemoved env removed fuel dest)

private def fileKeptHandler (j : Json) : Except String Json := do
  Codec.object ["doc", "removed", "file"] j
  let doc ← decodeDoc (← j.getObjVal? "doc")
  let removed : List Nat ← OracleDecode.decode (← j.getObjVal? "removed")
  let file ← Codec.u64 (← j.getObjVal? "file")
  return toJson (fileKept doc removed file)

private def fieldParentsHandler (j : Json) : Except String Json := do
  Codec.object ["doc", "fuel", "removed"] j
  let doc ← decodeDoc (← j.getObjVal? "doc")
  let fuel ← Codec.u64 (← j.getObjVal? "fuel")
  let removed : List Nat ← OracleDecode.decode (← j.getObjVal? "removed")
  return OracleEncode.encode (pruneFieldParents doc fuel removed)

private def gcHandler (j : Json) : Except String Json := do
  Codec.object ["doc"] j
  return encodeDoc (gc (← decodeDoc (← j.getObjVal? "doc")))

private def structForbiddenHandler (j : Json) : Except String Json := do
  Codec.object ["doc", "structureRoot"] j
  let doc ← decodeDoc (← j.getObjVal? "doc")
  let root ← Codec.u64 (← j.getObjVal? "structureRoot")
  return OracleEncode.encode (structForbidden doc root)

private def pruneStructHandler (j : Json) : Except String Json := do
  Codec.object ["doc", "removed"] j
  let doc ← decodeDoc (← j.getObjVal? "doc")
  let removed : List Nat ← OracleDecode.decode (← j.getObjVal? "removed")
  return match pruneStruct doc removed with
    | none => .null
    | some result => encodeDoc result

private def encodeResult : Except PdfErr (Doc × List Warning) → Json
  | .error .usage => Json.mkObj [("error", toJson "usage")]
  | .error .unsupported => Json.mkObj [("error", toJson "unsupported")]
  | .ok (doc, warnings) => Json.mkObj [("doc", encodeDoc doc),
      ("warnings", toJson (!warnings.isEmpty))]

private def prunePagesHandler (j : Json) : Except String Json := do
  Codec.object ["doc", "removed"] j
  let doc ← decodeDoc (← j.getObjVal? "doc")
  let removed : List Nat ← OracleDecode.decode (← j.getObjVal? "removed")
  return encodeResult (prunePages doc removed)

/-- Match the product loader's page-tree validation before invoking page operations.
A repeated node or a path deeper than 64 is invalid, including shared Kids. -/
private def validPageWalk (doc : Doc) : Nat → List (Nat × Nat) → List Nat → Bool
  | 0, pending, _ => pending.isEmpty
  | fuel + 1, pending, seen =>
    match pending with
    | [] => true
    | (id, depth) :: rest =>
      if depth > 64 || seen.contains id then false
      else if doc.nodes.contains (id, .page) then validPageWalk doc fuel rest (id :: seen)
      else if doc.nodes.contains (id, .pagesNode) then
        let kids := doc.edges.filterMap fun (u, label, v) =>
          if u == id && label == .kids then some (v, depth + 1) else none
        validPageWalk doc fuel (kids ++ rest) (id :: seen)
      else false

private def validPageTree (doc : Doc) : Bool :=
  let roots := doc.edges.filterMap fun (u, label, v) =>
    if u == doc.root && (label == .pages || label == .kids) then some (v, 0) else none
  validPageWalk doc (doc.nodes.length + 1) roots []

private def deletePagesHandler (j : Json) : Except String Json := do
  Codec.object ["doc", "indices"] j
  let doc ← decodeDoc (← j.getObjVal? "doc")
  let indices : List Nat ← OracleDecode.decode (← j.getObjVal? "indices")
  if validPageTree doc then return encodeResult (deletePages doc indices)
  else return Json.mkObj [("error", toJson "invalidPdf")]

private def extractPagesHandler (j : Json) : Except String Json := do
  Codec.object ["doc", "indices"] j
  let doc ← decodeDoc (← j.getObjVal? "doc")
  let indices : List Nat ← OracleDecode.decode (← j.getObjVal? "indices")
  if validPageTree doc then return encodeResult (extractPages doc indices)
  else return Json.mkObj [("error", toJson "invalidPdf")]

private def pageMapHandler (j : Json) : Except String Json := do
  Codec.object ["kept"] j
  let kept : List Nat ← OracleDecode.decode (← j.getObjVal? "kept")
  return OracleEncode.encode (pageMap kept)

private def doc := Json.mkObj [("nodes", toJson #[toJson #[toJson "1", toJson "catalog"]]),
  ("edges", toJson (#[] : Array Json)), ("root", toJson "1")]

-- A kept page and a removed page share an attachment.  Unlike the minimal
-- catalog example, this exercises traversal and the existential file rule.
private def sharedFileDoc : Doc :=
  ⟨[(1, .catalog), (2, .page), (3, .page), (4, .fileSpec)],
   [(1, .kids, 2), (1, .kids, 3), (2, .af, 4), (3, .af, 4)], 1⟩

def entries : List OracleEntry := [
  ⟨"Plugins.Pdf.WritePrune", "pruneStruct", ``NokoSpec.Plugins.Pdf.pruneStruct, pruneStructHandler,
    [(Json.mkObj [("doc", doc), ("removed", toJson (#[] : Array Json))], doc)]⟩,
  ⟨"Plugins.Pdf.WritePrune", "prunePages", ``NokoSpec.Plugins.Pdf.prunePages, prunePagesHandler,
    [(Json.mkObj [("doc", doc), ("removed", toJson (#[] : Array Json))],
      Json.mkObj [("doc", doc), ("warnings", toJson false)])]⟩,
  ⟨"Plugins.Pdf.WritePrune", "deletePages", ``NokoSpec.Plugins.Pdf.deletePages, deletePagesHandler,
    [(Json.mkObj [("doc", doc), ("indices", toJson (#[] : Array Json))],
      Json.mkObj [("error", toJson "usage")])]⟩,
  ⟨"Plugins.Pdf.WritePrune", "extractPages", ``NokoSpec.Plugins.Pdf.extractPages, extractPagesHandler,
    [(Json.mkObj [("doc", doc), ("indices", toJson (#[] : Array Json))],
      Json.mkObj [("error", toJson "usage")])]⟩,
  ⟨"Plugins.Pdf.WritePrune", "structForbidden", ``NokoSpec.Plugins.Pdf.structForbidden, structForbiddenHandler,
    [(Json.mkObj [("doc", doc), ("structureRoot", toJson "1")], toJson #[toJson "1"]) ]⟩,
  ⟨"Plugins.Pdf.WritePrune", "targetRemoved", ``NokoSpec.Plugins.Pdf.targetRemoved, targetRemovedHandler,
    [(Json.mkObj [("env", Json.mkObj [("names", toJson (#[] : Array Json)), ("objects", toJson (#[] : Array Json))]),
      ("removed", toJson #[toJson "1"]), ("fuel", toJson "128"),
      ("dest", Json.mkObj [("kind", toJson "page"), ("value", toJson "1")])], toJson true)]⟩,
  ⟨"Plugins.Pdf.WritePrune", "gc", ``NokoSpec.Plugins.Pdf.gc, gcHandler,
    [(Json.mkObj [("doc", doc)], doc)]⟩,
  ⟨"Plugins.Pdf.WritePrune", "fileKept", ``NokoSpec.Plugins.Pdf.fileKept, fileKeptHandler,
    [(Json.mkObj [("doc", doc), ("removed", toJson (#[] : Array Json)), ("file", toJson "1")], toJson false),
     (Json.mkObj [("doc", encodeDoc sharedFileDoc), ("removed", OracleEncode.encode ([3] : List Nat)),
       ("file", Codec.encodeU64 4)], toJson true)]⟩,
  ⟨"Plugins.Pdf.WritePrune", "pruneFieldParents", ``NokoSpec.Plugins.Pdf.pruneFieldParents, fieldParentsHandler,
    [(Json.mkObj [("doc", doc), ("fuel", toJson "1"), ("removed", toJson (#[] : Array Json))], toJson (#[] : Array Json))]⟩,
  ⟨"Plugins.Pdf.WritePrune", "pageMap", ``NokoSpec.Plugins.Pdf.pageMap, pageMapHandler,
    [(Json.mkObj [("kept", toJson #[toJson "1"])], toJson #[toJson #[toJson "1", toJson "1"]])]⟩,
  ⟨"Plugins.Pdf.WritePrune", "reachable", ``NokoSpec.Plugins.Pdf.reachable, reachableHandler,
    [(Json.mkObj [("doc", doc), ("root", toJson "1")], toJson #[toJson "1"]) ]⟩,
  ⟨"Plugins.Pdf.WritePrune", "reachAvoiding", ``NokoSpec.Plugins.Pdf.reachAvoiding, avoidingHandler,
    [(Json.mkObj [("doc", doc), ("root", toJson "1"), ("removed", toJson #[toJson "1"])], toJson (#[] : Array Json))]⟩
]
end Oracle.Groups.PluginsPdf.WritePrune
