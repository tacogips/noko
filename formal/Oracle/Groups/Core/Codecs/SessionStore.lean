import Oracle.Groups.Core.Codecs
import Oracle.Codec.Combinators

namespace Oracle.Groups.Core.SessionStore
open Lean Oracle NokoSpec.Core.SessionStore

def statusCodec : Codec.ObjectCodec SessionStatus := Codec.variant
  (fun x => (match x with
    | .created => "created" | .running => "running" | .suspended => "suspended"
    | .completed => "completed" | .failed => "failed" | .cancelled => "cancelled", Json.mkObj []))
  [⟨"created", [], fun _ => pure .created⟩, ⟨"running", [], fun _ => pure .running⟩,
   ⟨"suspended", [], fun _ => pure .suspended⟩, ⟨"completed", [], fun _ => pure .completed⟩,
   ⟨"failed", [], fun _ => pure .failed⟩, ⟨"cancelled", [], fun _ => pure .cancelled⟩]

def evidenceCodec : Codec.ObjectCodec GitRecoveryEvidence := Codec.variant
  (fun x => (match x with | .checkedNoEffect => "checkedNoEffect" | .attributedCommit => "attributedCommit" | .uncertain => "uncertain", Json.mkObj []))
  [⟨"checkedNoEffect", [], fun _ => pure .checkedNoEffect⟩,
   ⟨"attributedCommit", [], fun _ => pure .attributedCommit⟩, ⟨"uncertain", [], fun _ => pure .uncertain⟩]

def settlementCodec : Codec.ObjectCodec GitRecoverySettlement := Codec.variant
  (fun x => (match x with | .retainAttempt => "retainAttempt" | .settleNoEffect => "settleNoEffect" | .settleCommit => "settleCommit", Json.mkObj []))
  [⟨"retainAttempt", [], fun _ => pure .retainAttempt⟩,
   ⟨"settleNoEffect", [], fun _ => pure .settleNoEffect⟩, ⟨"settleCommit", [], fun _ => pure .settleCommit⟩]

def diskCodec : Codec.ObjectCodec DiskFiles := Codec.struct
  [⟨"mainDbPresent", fun x => toJson x.mainDbPresent⟩, ⟨"walPresent", fun x => toJson x.walPresent⟩,
   ⟨"shmPresent", fun x => toJson x.shmPresent⟩, ⟨"walCommittedIntact", fun x => toJson x.walCommittedIntact⟩]
  (fun j => do return ⟨← j.getObjValAs? Bool "mainDbPresent", ← j.getObjValAs? Bool "walPresent",
    ← j.getObjValAs? Bool "shmPresent", ← j.getObjValAs? Bool "walCommittedIntact"⟩)
def rowCodec : Codec.ObjectCodec SessionRow := Codec.struct
  [⟨"running", fun x => toJson x.running⟩, ⟨"pinned", fun x => toJson x.pinned⟩,
   ⟨"references", fun x => toJson (x.references.map Codec.encodeU64)⟩]
  (fun j => do return ⟨← j.getObjValAs? Bool "running", ← j.getObjValAs? Bool "pinned",
    ← Codec.list Codec.u64 (← j.getObjVal? "references")⟩)

def familyDecisionCodec : Codec.ObjectCodec FamilyDeleteDecision := Codec.variant
  (fun x => (match x with
    | .allowed => "allowed"
    | .blockedRunning => "blockedRunning"
    | .blockedPinned => "blockedPinned" | .blockedExternalRef => "blockedExternalRef", Json.mkObj []))
  [⟨"allowed", [], fun _ => pure .allowed⟩, ⟨"blockedRunning", [], fun _ => pure .blockedRunning⟩,
   ⟨"blockedPinned", [], fun _ => pure .blockedPinned⟩, ⟨"blockedExternalRef", [], fun _ => pure .blockedExternalRef⟩]
def gitBindingCodec : Codec.ObjectCodec GitRecoveryBinding := Codec.struct
  [⟨"owner", fun x => toJson x.owner⟩, ⟨"rootRun", fun x => toJson x.rootRun⟩,
   ⟨"revision", fun x => toJson x.revision⟩, ⟨"execution", fun x => toJson x.execution⟩,
   ⟨"capability", fun x => toJson x.capability⟩]
  (fun j => do return ⟨← j.getObjValAs? String "owner", ← j.getObjValAs? String "rootRun",
    ← j.getObjValAs? String "revision", ← j.getObjValAs? String "execution", ← j.getObjValAs? String "capability"⟩)
def dispatchCodec : Codec.ObjectCodec DispatchBinding := Codec.struct
  [⟨"session", fun x => toJson x.session⟩, ⟨"owner", fun x => toJson x.owner⟩,
   ⟨"execution", fun x => toJson x.execution⟩, ⟨"generation", fun x => toJson x.generation⟩]
  (fun j => do return ⟨← j.getObjValAs? String "session", ← j.getObjValAs? String "owner",
    ← j.getObjValAs? String "execution", ← j.getObjValAs? String "generation"⟩)
def authorityCodec : Codec.ObjectCodec DiscardAuthority := Codec.struct
  [⟨"exclusiveDirectoryControl", fun x => toJson x.exclusiveDirectoryControl⟩, ⟨"holdsSchemaLock", fun x => toJson x.holdsSchemaLock⟩,
   ⟨"privateOwnerRoot", fun x => toJson x.privateOwnerRoot⟩, ⟨"dbEntryVerified", fun x => toJson x.dbEntryVerified⟩,
   ⟨"sidecarsVerified", fun x => toJson x.sidecarsVerified⟩]
  (fun j => do return ⟨← j.getObjValAs? Bool "exclusiveDirectoryControl", ← j.getObjValAs? Bool "holdsSchemaLock",
    ← j.getObjValAs? Bool "privateOwnerRoot", ← j.getObjValAs? Bool "dbEntryVerified", ← j.getObjValAs? Bool "sidecarsVerified"⟩)
def faultsCodec : Codec.ObjectCodec RemovalFaults := Codec.struct
  [⟨"mainUnlinkFails", fun x => toJson x.mainUnlinkFails⟩, ⟨"walUnlinkFails", fun x => toJson x.walUnlinkFails⟩,
   ⟨"shmUnlinkFails", fun x => toJson x.shmUnlinkFails⟩]
  (fun j => do return ⟨← j.getObjValAs? Bool "mainUnlinkFails", ← j.getObjValAs? Bool "walUnlinkFails", ← j.getObjValAs? Bool "shmUnlinkFails"⟩)
def outcomeCodec : Codec.ObjectCodec DiscardOutcome := Codec.variant
  (fun x => match x with
    | .noOp => ("noOp", Json.mkObj []) | .discarded => ("discarded", Json.mkObj [])
    | .failed b => ("failed", Json.mkObj [("isPartial", toJson b)]))
  [⟨"noOp", [], fun _ => pure .noOp⟩, ⟨"discarded", [], fun _ => pure .discarded⟩,
   ⟨"failed", ["isPartial"], fun j => return .failed (← j.getObjValAs? Bool "isPartial")⟩]
def failureCodec : Codec.ObjectCodec FailureKind := Codec.variant
  (fun x => (match x with | .stalled => "stalled" | .cancelled => "cancelled" | .other => "other", Json.mkObj []))
  [⟨"stalled", [], fun _ => pure .stalled⟩, ⟨"cancelled", [], fun _ => pure .cancelled⟩, ⟨"other", [], fun _ => pure .other⟩]
def snapshotCodec : Codec.ObjectCodec SnapshotMeta := Codec.struct
  [⟨"status", fun x => statusCodec.encode x.status⟩, ⟨"failureKind", fun x => Codec.encodeOptional failureCodec.encode x.failureKind⟩,
   ⟨"updatedAt", fun x => Codec.encodeU64 x.updatedAt⟩]
  (fun j => do return ⟨← statusCodec.decode (← j.getObjVal? "status"), ← Codec.optional failureCodec.decode (← j.getObjVal? "failureKind"), ← Codec.u64 (← j.getObjVal? "updatedAt")⟩)
def terminalDecisionCodec : Codec.ObjectCodec TerminalWriteDecision := Codec.variant
  (fun x => (match x with | .allowed => "allowed" | .cancellationPending => "cancellationPending" | .terminalSnapshotConflict => "terminalSnapshotConflict", Json.mkObj []))
  [⟨"allowed", [], fun _ => pure .allowed⟩, ⟨"cancellationPending", [], fun _ => pure .cancellationPending⟩,
   ⟨"terminalSnapshotConflict", [], fun _ => pure .terminalSnapshotConflict⟩]
end Oracle.Groups.Core.SessionStore
