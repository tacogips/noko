import Oracle.Entry
import Oracle.Codec.Combinators
namespace Oracle.Groups.Runtime.DirTxnAtomicity
open Lean Oracle NokoSpec.Runtime.DirTxnAtomicity

def phaseCodec : Codec.ObjectCodec TxnPhase := Codec.variant (fun x =>
  (match x with | .preparing => "preparing" | .prepared => "prepared" | .committing => "committing" | .liveMoved => "liveMoved" | .published => "published" | .committed => "committed" | .failed => "failed" | .recovered => "recovered", Json.mkObj []))
  [⟨"preparing", [], fun _ => pure .preparing⟩, ⟨"prepared", [], fun _ => pure .prepared⟩,
   ⟨"committing", [], fun _ => pure .committing⟩, ⟨"liveMoved", [], fun _ => pure .liveMoved⟩,
   ⟨"published", [], fun _ => pure .published⟩, ⟨"committed", [], fun _ => pure .committed⟩,
   ⟨"failed", [], fun _ => pure .failed⟩, ⟨"recovered", [], fun _ => pure .recovered⟩]
def markerCodec : Codec.ObjectCodec MarkerState := Codec.variant (fun x =>
  match x with
  | .absent => ("absent", Json.mkObj []) | .complete => ("complete", Json.mkObj [])
  | .sidecarOnly b => ("sidecarOnly", Json.mkObj [("digestMatchesOwner", toJson b)])
  | .recordOnly => ("recordOnly", Json.mkObj []) | .nonRegular => ("nonRegular", Json.mkObj []))
  [⟨"absent", [], fun _ => pure .absent⟩, ⟨"complete", [], fun _ => pure .complete⟩,
   ⟨"sidecarOnly", ["digestMatchesOwner"], fun j => do return .sidecarOnly (← j.getObjValAs? Bool "digestMatchesOwner")⟩,
   ⟨"recordOnly", [], fun _ => pure .recordOnly⟩, ⟨"nonRegular", [], fun _ => pure .nonRegular⟩]
def contentCodec : Codec.ObjectCodec DirContent := Codec.variant (fun x =>
  (match x with | .absent => "absent" | .before => "before" | .after => "after" | .corrupt => "corrupt", Json.mkObj []))
  [⟨"absent", [], fun _ => pure .absent⟩, ⟨"before", [], fun _ => pure .before⟩, ⟨"after", [], fun _ => pure .after⟩, ⟨"corrupt", [], fun _ => pure .corrupt⟩]
def actionCodec : Codec.ObjectCodec RecoveryAction := Codec.variant (fun x =>
  (match x with | .noOp => "noOp" | .rollbackPreCommit => "rollbackPreCommit" | .restoreRollback => "restoreRollback" | .rollForward => "rollForward" | .cleanupCommitted => "cleanupCommitted" | .cleanupFailed => "cleanupFailed" | .cleanupRecovered => "cleanupRecovered" | .ambiguousNoAction => "ambiguousNoAction", Json.mkObj []))
  [⟨"noOp", [], fun _ => pure .noOp⟩, ⟨"rollbackPreCommit", [], fun _ => pure .rollbackPreCommit⟩, ⟨"restoreRollback", [], fun _ => pure .restoreRollback⟩, ⟨"rollForward", [], fun _ => pure .rollForward⟩, ⟨"cleanupCommitted", [], fun _ => pure .cleanupCommitted⟩, ⟨"cleanupFailed", [], fun _ => pure .cleanupFailed⟩, ⟨"cleanupRecovered", [], fun _ => pure .cleanupRecovered⟩, ⟨"ambiguousNoAction", [], fun _ => pure .ambiguousNoAction⟩]
def mutableCodec : Codec.ObjectCodec MutablePhase := Codec.variant (fun x =>
  (match x with | .prepared => "prepared" | .movingOriginal => "movingOriginal" | .originalBackedUp => "originalBackedUp" | .publishingReplacement => "publishingReplacement" | .replacementPublished => "replacementPublished", Json.mkObj []))
  [⟨"prepared", [], fun _ => pure .prepared⟩, ⟨"movingOriginal", [], fun _ => pure .movingOriginal⟩, ⟨"originalBackedUp", [], fun _ => pure .originalBackedUp⟩, ⟨"publishingReplacement", [], fun _ => pure .publishingReplacement⟩, ⟨"replacementPublished", [], fun _ => pure .replacementPublished⟩]
def consolidationCodec : Codec.ObjectCodec ConsolidationPhase := Codec.variant (fun x =>
  (match x with | .prepared => "prepared" | .replacementPublished => "replacementPublished" | .retiringSources => "retiringSources" | .committed => "committed", Json.mkObj []))
  [⟨"prepared", [], fun _ => pure .prepared⟩, ⟨"replacementPublished", [], fun _ => pure .replacementPublished⟩, ⟨"retiringSources", [], fun _ => pure .retiringSources⟩, ⟨"committed", [], fun _ => pure .committed⟩]
def registryCodec : Codec.ObjectCodec RegistryRecovery := Codec.variant (fun x =>
  (match x with | .discard => "discard" | .restore => "restore" | .finish => "finish" | .ambiguous => "ambiguous", Json.mkObj []))
  [⟨"discard", [], fun _ => pure .discard⟩, ⟨"restore", [], fun _ => pure .restore⟩, ⟨"finish", [], fun _ => pure .finish⟩, ⟨"ambiguous", [], fun _ => pure .ambiguous⟩]
def diskCodec : Codec.ObjectCodec DiskState := Codec.struct
  [⟨"live", fun x => contentCodec.encode x.live⟩, ⟨"rollback", fun x => contentCodec.encode x.rollback⟩, ⟨"staging", fun x => contentCodec.encode x.staging⟩, ⟨"stableMarker", fun x => markerCodec.encode x.stableMarker⟩, ⟨"activeMarker", fun x => markerCodec.encode x.activeMarker⟩]
  (fun j => do return ⟨← contentCodec.decode (← j.getObjVal? "live"), ← contentCodec.decode (← j.getObjVal? "rollback"), ← contentCodec.decode (← j.getObjVal? "staging"), ← markerCodec.decode (← j.getObjVal? "stableMarker"), ← markerCodec.decode (← j.getObjVal? "activeMarker")⟩)
def generationCodec : Codec.ObjectCodec GenerationRecord := Codec.struct
  [⟨"sequence", fun x => Codec.encodeU64 x.sequence⟩, ⟨"phase", fun x => phaseCodec.encode x.phase⟩,
   ⟨"verification", fun x => Codec.encodeOptional toJson x.verification⟩,
   ⟨"diagnostics", fun x => Codec.encodeList toJson x.diagnostics⟩]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "sequence"), ← phaseCodec.decode (← j.getObjVal? "phase"),
    ← Codec.optional fromJson? (← j.getObjVal? "verification"), ← Codec.list fromJson? (← j.getObjVal? "diagnostics")⟩)
end Oracle.Groups.Runtime.DirTxnAtomicity
