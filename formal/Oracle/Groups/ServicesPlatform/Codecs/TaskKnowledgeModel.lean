import Oracle.Entry
namespace Oracle.Groups.ServicesPlatform.TaskKnowledgeModel
open Lean Oracle NokoSpec.Services.TaskKnowledgeModel

def indexCodec : Codec.ObjectCodec IndexSyncState :=
  Codec.struct [⟨"sqliteLatestSeq", fun x => OracleEncode.encode x.sqliteLatestSeq⟩,
    ⟨"indexCommittedSeq", fun x => OracleEncode.encode x.indexCommittedSeq⟩,
    ⟨"watermarkSeq", fun x => OracleEncode.encode x.watermarkSeq⟩] fun j => do
    return ⟨← Codec.field OracleDecode.decode "sqliteLatestSeq" j,
      ← Codec.field OracleDecode.decode "indexCommittedSeq" j,
      ← Codec.field OracleDecode.decode "watermarkSeq" j⟩

def edgeCodec : Codec.ObjectCodec Edge :=
  Codec.struct [⟨"parent", fun x => OracleEncode.encode x.parent⟩,
    ⟨"child", fun x => OracleEncode.encode x.child⟩] fun j => do
    return ⟨← Codec.field OracleDecode.decode "parent" j, ← Codec.field OracleDecode.decode "child" j⟩
def docCodec : Codec.ObjectCodec CanonicalDoc :=
  Codec.struct [⟨"docId", fun x => OracleEncode.encode x.docId⟩,
    ⟨"canonicalTopicId", fun x => OracleEncode.encode x.canonicalTopicId⟩,
    ⟨"deleted", fun x => toJson x.deleted⟩] fun j => do
    return ⟨← Codec.field OracleDecode.decode "docId" j,
      ← Codec.field OracleDecode.decode "canonicalTopicId" j, ← j.getObjValAs? Bool "deleted"⟩

def jevCodec : Codec.ObjectCodec JevScoredItem :=
  Codec.struct [⟨"docId", fun x => OracleEncode.encode x.docId⟩,
    ⟨"scoreMilli", fun x => OracleEncode.encode x.scoreMilli⟩] fun j => do
    return ⟨← Codec.field OracleDecode.decode "docId" j, ← Codec.field OracleDecode.decode "scoreMilli" j⟩
def provenanceCodec : Codec.ObjectCodec Provenance :=
  Codec.variant (fun x => match x with
    | .human => ("human", Json.mkObj []) | .ai => ("ai", Json.mkObj [])
    | .system => ("system", Json.mkObj [])) [
    ⟨"human", [], fun _ => pure .human⟩, ⟨"ai", [], fun _ => pure .ai⟩,
    ⟨"system", [], fun _ => pure .system⟩]
def categoryCodec : Codec.ObjectCodec NoteCategory :=
  Codec.variant (fun x => match x with
    | .chatLog => ("chatLog", Json.mkObj [])
    | .knowledge id => ("knowledge", Json.mkObj [("catId", Codec.encodeU64 id)])) [
    ⟨"chatLog", [], fun _ => pure .chatLog⟩,
    ⟨"knowledge", ["catId"], fun j => do return .knowledge (← Codec.field OracleDecode.decode "catId" j)⟩]
def mutationCodec : Codec.ObjectCodec NoteMutationKind :=
  Codec.variant (fun x => match x with
    | .updateBody => ("updateBody", Json.mkObj []) | .upsertReplace => ("upsertReplace", Json.mkObj [])
    | .deleteNote => ("deleteNote", Json.mkObj [])
    | .reclassify c => ("reclassify", Json.mkObj [("newCat", categoryCodec.encode c)])) [
    ⟨"updateBody", [], fun _ => pure .updateBody⟩, ⟨"upsertReplace", [], fun _ => pure .upsertReplace⟩,
    ⟨"deleteNote", [], fun _ => pure .deleteNote⟩,
    ⟨"reclassify", ["newCat"], fun j => do return .reclassify (← categoryCodec.decode (← j.getObjVal? "newCat"))⟩]
def noteCodec : Codec.ObjectCodec KnowledgeNote :=
  Codec.struct [⟨"noteId", fun x => OracleEncode.encode x.noteId⟩,
    ⟨"ownerTopicId", fun x => OracleEncode.encode x.ownerTopicId⟩,
    ⟨"category", fun x => categoryCodec.encode x.category⟩,
    ⟨"provenance", fun x => provenanceCodec.encode x.provenance⟩,
    ⟨"readOnly", fun x => toJson x.readOnly⟩, ⟨"revision", fun x => OracleEncode.encode x.revision⟩] fun j => do
    return ⟨← Codec.field OracleDecode.decode "noteId" j, ← Codec.field OracleDecode.decode "ownerTopicId" j,
      ← categoryCodec.decode (← j.getObjVal? "category"), ← provenanceCodec.decode (← j.getObjVal? "provenance"),
      ← j.getObjValAs? Bool "readOnly", ← Codec.field OracleDecode.decode "revision" j⟩
end Oracle.Groups.ServicesPlatform.TaskKnowledgeModel
