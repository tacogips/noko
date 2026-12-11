import Oracle.Entry
import Oracle.Codec.Combinators
namespace Oracle.Groups.Runtime.RetentionPolicy
open Lean Oracle NokoSpec.Runtime.RetentionPolicy

def statusCodec : Codec.ObjectCodec SessionStatus := Codec.variant (fun s =>
  (match s with | .created => "created" | .running => "running" | .suspended => "suspended" | .completed => "completed" | .failed => "failed" | .cancelled => "cancelled", Json.mkObj []))
  [⟨"created", [], fun _ => pure .created⟩, ⟨"running", [], fun _ => pure .running⟩,
   ⟨"suspended", [], fun _ => pure .suspended⟩, ⟨"completed", [], fun _ => pure .completed⟩,
   ⟨"failed", [], fun _ => pure .failed⟩, ⟨"cancelled", [], fun _ => pure .cancelled⟩]

def policyCodec : Codec.ObjectCodec RetentionPolicy := Codec.struct
  [⟨"maxAge", fun p => Codec.encodeOptional Codec.encodeU64 p.maxAge⟩,
   ⟨"maxBytes", fun p => Codec.encodeOptional Codec.encodeU64 p.maxBytes⟩,
   ⟨"familyLimit", fun p => Codec.encodeU64 p.familyLimit⟩]
  (fun j => do return ⟨← Codec.optional Codec.u64 (← j.getObjVal? "maxAge"),
    ← Codec.optional Codec.u64 (← j.getObjVal? "maxBytes"), ← Codec.u64 (← j.getObjVal? "familyLimit")⟩)

def tombstoneCodec : Codec.ObjectCodec Tombstone := Codec.struct
  [⟨"sessionId", fun t => toJson t.sessionId⟩, ⟨"artifactRoot", fun t => toJson t.artifactRoot⟩,
   ⟨"memoryRoot", fun t => toJson t.memoryRoot⟩, ⟨"cleanupPending", fun t => toJson t.cleanupPending⟩]
  (fun j => do return ⟨← j.getObjValAs? String "sessionId", ← j.getObjValAs? String "artifactRoot",
    ← j.getObjValAs? String "memoryRoot", ← j.getObjValAs? Bool "cleanupPending"⟩)

def messageCodec : Codec.ObjectCodec MessageTombstone := Codec.struct
  [⟨"sessionId", fun t => toJson t.sessionId⟩]
  (fun j => do return ⟨← j.getObjValAs? String "sessionId"⟩)

def logKindCodec : Codec.ObjectCodec LogEntryKind := Codec.variant (fun k =>
  (match k with | .regular => "regular" | .symlink => "symlink" | .directory => "directory" | .other => "other", Json.mkObj []))
  [⟨"regular", [], fun _ => pure .regular⟩, ⟨"symlink", [], fun _ => pure .symlink⟩,
   ⟨"directory", [], fun _ => pure .directory⟩, ⟨"other", [], fun _ => pure .other⟩]
def logCodec : Codec.ObjectCodec LogEntry := Codec.struct
  [⟨"name", fun x => toJson x.name⟩, ⟨"kind", fun x => logKindCodec.encode x.kind⟩,
   ⟨"hidden", fun x => toJson x.hidden⟩, ⟨"device", fun x => Codec.encodeU64 x.device⟩,
   ⟨"inode", fun x => Codec.encodeU64 x.inode⟩, ⟨"size", fun x => Codec.encodeU64 x.size⟩,
   ⟨"modifiedAt", fun x => Codec.encodeU64 x.modifiedAt⟩]
  (fun j => do return ⟨← j.getObjValAs? String "name", ← logKindCodec.decode (← j.getObjVal? "kind"),
    ← j.getObjValAs? Bool "hidden", ← Codec.u64 (← j.getObjVal? "device"),
    ← Codec.u64 (← j.getObjVal? "inode"), ← Codec.u64 (← j.getObjVal? "size"),
    ← Codec.u64 (← j.getObjVal? "modifiedAt")⟩)

def familyCodec : Codec.ObjectCodec SessionFamily := Codec.struct
  [⟨"rootId", fun x => toJson x.rootId⟩, ⟨"memberIds", fun x => toJson x.memberIds⟩,
   ⟨"memberStatuses", fun x => Codec.encodeList statusCodec.encode x.memberStatuses⟩,
   ⟨"updatedAt", fun x => Codec.encodeOptional Codec.encodeU64 x.updatedAt⟩,
   ⟨"bytes", fun x => Codec.encodeU64 x.bytes⟩, ⟨"hasActiveLease", fun x => toJson x.hasActiveLease⟩,
   ⟨"hasActiveTask", fun x => toJson x.hasActiveTask⟩, ⟨"hasPendingHandover", fun x => toJson x.hasPendingHandover⟩,
   ⟨"isPinned", fun x => toJson x.isPinned⟩, ⟨"inKeptWorkflow", fun x => toJson x.inKeptWorkflow⟩,
   ⟨"lineageValid", fun x => toJson x.lineageValid⟩, ⟨"rootInScope", fun x => toJson x.rootInScope⟩]
  (fun j => do return ⟨← j.getObjValAs? String "rootId", ← j.getObjValAs? (List String) "memberIds",
    ← Codec.list statusCodec.decode (← j.getObjVal? "memberStatuses"), ← Codec.optional Codec.u64 (← j.getObjVal? "updatedAt"),
    ← Codec.u64 (← j.getObjVal? "bytes"), ← j.getObjValAs? Bool "hasActiveLease", ← j.getObjValAs? Bool "hasActiveTask",
    ← j.getObjValAs? Bool "hasPendingHandover", ← j.getObjValAs? Bool "isPinned", ← j.getObjValAs? Bool "inKeptWorkflow",
    ← j.getObjValAs? Bool "lineageValid", ← j.getObjValAs? Bool "rootInScope"⟩)

def rowCodec : Codec.ObjectCodec SessionWriteRow := Codec.variant (fun r =>
  let one (k v : String) := (k, Json.mkObj [("id", toJson v)])
  let two (k a b : String) := (k, Json.mkObj [("a", toJson a), ("b", toJson b)])
  match r with
  | .runtimeSnapshot x => one "runtimeSnapshot" x | .cliSession x => one "cliSession" x
  | .workflowMessage x => one "workflowMessage" x | .messagePayloadIndex x => one "messagePayloadIndex" x
  | .runtimePayload x => one "runtimePayload" x | .runtimePayloadRef x => one "runtimePayloadRef" x
  | .runtimeExecution a b => two "runtimeExecution" a b | .nestedInvocation a b => two "nestedInvocation" a b)
  [⟨"runtimeSnapshot", ["id"], fun j => do return .runtimeSnapshot (← j.getObjValAs? String "id")⟩,
   ⟨"cliSession", ["id"], fun j => do return .cliSession (← j.getObjValAs? String "id")⟩,
   ⟨"workflowMessage", ["id"], fun j => do return .workflowMessage (← j.getObjValAs? String "id")⟩,
   ⟨"messagePayloadIndex", ["id"], fun j => do return .messagePayloadIndex (← j.getObjValAs? String "id")⟩,
   ⟨"runtimePayload", ["id"], fun j => do return .runtimePayload (← j.getObjValAs? String "id")⟩,
   ⟨"runtimePayloadRef", ["id"], fun j => do return .runtimePayloadRef (← j.getObjValAs? String "id")⟩,
   ⟨"runtimeExecution", ["a", "b"], fun j => do return .runtimeExecution (← j.getObjValAs? String "a") (← j.getObjValAs? String "b")⟩,
   ⟨"nestedInvocation", ["a", "b"], fun j => do return .nestedInvocation (← j.getObjValAs? String "a") (← j.getObjValAs? String "b")⟩]

partial def encodeTree (t : DescendantTree) : Json :=
  let wrap (k : String) (fields : List (String × Json)) := Json.mkObj [("kind", toJson k), ("fields", Json.mkObj fields)]
  match t with
  | .file n => wrap "file" [("mtime", Codec.encodeU64 n)]
  | .unreadable => wrap "unreadable" []
  | .dir xs => wrap "dir" [("children", Codec.encodeList encodeTree xs)]
partial def decodeTree (j : Json) : Except String DescendantTree := do
  Codec.object ["kind", "fields"] j
  let k ← j.getObjValAs? String "kind"
  let fields ← j.getObjVal? "fields"
  match k with
  | "file" => do Codec.object ["mtime"] fields; return .file (← Codec.u64 (← fields.getObjVal? "mtime"))
  | "unreadable" => do Codec.object [] fields; return .unreadable
  | "dir" => do Codec.object ["children"] fields; return .dir (← Codec.list decodeTree (← fields.getObjVal? "children"))
  | _ => throw "unknown descendant tree kind"
def treeCodec : Codec.ObjectCodec DescendantTree := ⟨encodeTree, decodeTree⟩
end Oracle.Groups.Runtime.RetentionPolicy
