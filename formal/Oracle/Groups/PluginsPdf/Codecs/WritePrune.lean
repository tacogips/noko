import Oracle.Codec.Instances
import NokoSpec.Plugins.Pdf.WritePages

namespace Oracle.Groups.PluginsPdf.WritePrune
open Lean Oracle NokoSpec.Plugins.Pdf

private def nodeKind (s : String) : Except String NodeKind :=
  match s with
  | "catalog" => pure .catalog | "pagesNode" => pure .pagesNode | "page" => pure .page
  | "annotWidget" => pure .annotWidget | "annotFile" => pure .annotFile
  | "annotLink" => pure .annotLink | "field" => pure .field | "fileSpec" => pure .fileSpec
  | "structElem" => pure .structElem | "structRoot" => pure .structRoot
  | "outlineRoot" => pure .outlineRoot | "outlineItem" => pure .outlineItem
  | "nameNode" => pure .nameNode | "numberNode" => pure .numberNode
  | "gotoAction" => pure .gotoAction | "other" => pure .other
  | _ => if s.startsWith "destinationName:" then
      pure (.destinationName (s.drop 16).toString)
    else throw "unknown node kind"

private def label (s : String) : Except String Label :=
  match s with
  | "kids" => pure .kids | "parent" => pure .parent | "annots" => pure .annots
  | "af" => pure .af | "fs" => pure .fs | "p" => pure .p | "pg" => pure .pg
  | "k" => pure .k | "obj" => pure .obj | "se" => pure .se | "dest" => pure .dest
  | "a" => pure .a | "first" => pure .first | "last" => pure .last
  | "next" => pure .next | "prev" => pure .prev | "names" => pure .names
  | "dests" => pure .dests | "parentTree" => pure .parentTree | "acroForm" => pure .acroForm
  | "fields" => pure .fields | "other" => pure .other
  | "xfa" => pure .xfa | "needsRendering" => pure .needsRendering
  | "directAf" => pure .directAf | "directFs" => pure .directFs
  | "idTree" => pure .idTree | "refIndex" => pure .refIndex
  | "malformedK" => pure .malformedK
  | "pages" => pure .pages | "resources" => pure .resources
  | "mediaBox" => pure .mediaBox | "cropBox" => pure .cropBox
  | "rotate" => pure .rotate | "openAction" => pure .openAction
  | _ => throw "unknown edge label"

private def decodeNode (j : Json) : Except String (Nat × NodeKind) := do
  let xs ← j.getArr?
  if xs.size != 2 then throw "expected node pair"
  return (← Codec.u64 xs[0]!, ← nodeKind (← fromJson? xs[1]!))

private def decodeEdge (j : Json) : Except String (Nat × Label × Nat) := do
  let xs ← j.getArr?
  if xs.size != 3 then throw "expected edge triple"
  return (← Codec.u64 xs[0]!, ← label (← fromJson? xs[1]!), ← Codec.u64 xs[2]!)

def decodeDoc (j : Json) : Except String Doc := do
  Codec.object ["nodes", "edges", "root"] j
  return ⟨← Codec.list decodeNode (← j.getObjVal? "nodes"),
    ← Codec.list decodeEdge (← j.getObjVal? "edges"), ← Codec.u64 (← j.getObjVal? "root")⟩

def decodeDestination (j : Json) : Except String Destination := do
  Codec.object ["kind", "value"] j
  let kind ← j.getObjValAs? String "kind"
  let value ← j.getObjVal? "value"
  match kind with
  | "name" => return .name (← fromJson? value)
  | "page" => return .page (← Codec.u64 value)
  | "reference" => return .reference (← Codec.u64 value)
  | "dict" => return .dict (← Codec.u64 value)
  | _ => throw "unknown destination kind"

private def decodeNameEntry (j : Json) : Except String (String × Destination) := do
  let xs ← j.getArr?
  if xs.size != 2 then throw "expected name pair"
  return (← fromJson? xs[0]!, ← decodeDestination xs[1]!)

private def decodeObjectEntry (j : Json) : Except String (Nat × Destination) := do
  let xs ← j.getArr?
  if xs.size != 2 then throw "expected object pair"
  return (← Codec.u64 xs[0]!, ← decodeDestination xs[1]!)

def decodeDestinationEnv (j : Json) : Except String DestinationEnv := do
  Codec.object ["names", "objects"] j
  return ⟨← Codec.list decodeNameEntry (← j.getObjVal? "names"),
    ← Codec.list decodeObjectEntry (← j.getObjVal? "objects")⟩

private def nodeName : NodeKind → String
  | .catalog => "catalog" | .pagesNode => "pagesNode" | .page => "page"
  | .annotWidget => "annotWidget" | .annotFile => "annotFile" | .annotLink => "annotLink"
  | .field => "field" | .fileSpec => "fileSpec" | .structElem => "structElem"
  | .structRoot => "structRoot" | .outlineRoot => "outlineRoot" | .outlineItem => "outlineItem"
  | .nameNode => "nameNode" | .numberNode => "numberNode"
  | .gotoAction => "gotoAction" | .other => "other"
  | .destinationName key => "destinationName:" ++ key

private def labelName : Label → String
  | .kids => "kids" | .parent => "parent" | .annots => "annots" | .af => "af"
  | .fs => "fs" | .p => "p" | .pg => "pg" | .k => "k" | .obj => "obj"
  | .se => "se" | .dest => "dest" | .a => "a" | .first => "first" | .last => "last"
  | .next => "next" | .prev => "prev" | .names => "names" | .dests => "dests"
  | .parentTree => "parentTree" | .acroForm => "acroForm" | .fields => "fields" | .other => "other"
  | .xfa => "xfa" | .needsRendering => "needsRendering"
  | .directAf => "directAf" | .directFs => "directFs"
  | .idTree => "idTree" | .refIndex => "refIndex" | .malformedK => "malformedK"
  | .pages => "pages" | .resources => "resources" | .mediaBox => "mediaBox"
  | .cropBox => "cropBox" | .rotate => "rotate" | .openAction => "openAction"

def encodeDoc (d : Doc) : Json := Json.mkObj [
  ("nodes", .arr (d.nodes.toArray.map fun (id, kind) => .arr #[Codec.encodeU64 id, toJson (nodeName kind)])),
  ("edges", .arr (d.edges.toArray.map fun (source, kind, target) => .arr #[Codec.encodeU64 source, toJson (labelName kind), Codec.encodeU64 target])),
  ("root", Codec.encodeU64 d.root)]

end Oracle.Groups.PluginsPdf.WritePrune
