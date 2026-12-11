import Oracle.Codec.Combinators
import Oracle.Entry
import Oracle.Groups.Foundation.Codecs.Httpx
namespace Oracle.Groups.PluginsGP.GmailTier
open Lean Oracle NokoSpec.Plugins.Google.GmailTier
def gmailModeCodec : Codec.ObjectCodec GmailMode := Codec.variant
  (fun x => (match x with | .reader => "reader" | .draft => "draft" | .sender => "sender" | .threads => "threads" | .messageBox => "messageBox", Json.mkObj []))
  [⟨"reader", [], fun _ => pure .reader⟩, ⟨"draft", [], fun _ => pure .draft⟩, ⟨"sender", [], fun _ => pure .sender⟩, ⟨"threads", [], fun _ => pure .threads⟩, ⟨"messageBox", [], fun _ => pure .messageBox⟩]
instance : OracleEncode GmailMode := ⟨gmailModeCodec.encode⟩
instance : OracleDecode GmailMode := ⟨gmailModeCodec.decode⟩
instance : NotOption GmailMode := ⟨True.intro⟩
def gmailOpKindCodec : Codec.ObjectCodec GmailOpKind := Codec.variant
  (fun x => (match x with | .readQuery => "readQuery" | .collectDigest => "collectDigest" | .draftMut => "draftMut" | .sendMut => "sendMut" | .mailboxMut => "mailboxMut" | .ingestMut => "ingestMut", Json.mkObj []))
  [⟨"readQuery", [], fun _ => pure .readQuery⟩, ⟨"collectDigest", [], fun _ => pure .collectDigest⟩, ⟨"draftMut", [], fun _ => pure .draftMut⟩, ⟨"sendMut", [], fun _ => pure .sendMut⟩, ⟨"mailboxMut", [], fun _ => pure .mailboxMut⟩, ⟨"ingestMut", [], fun _ => pure .ingestMut⟩]
instance : OracleEncode GmailOpKind := ⟨gmailOpKindCodec.encode⟩
instance : OracleDecode GmailOpKind := ⟨gmailOpKindCodec.decode⟩
instance : NotOption GmailOpKind := ⟨True.intro⟩
def gmailCrateCodec : Codec.ObjectCodec GmailCrate := Codec.variant
  (fun x => (match x with | .core => "core" | .read => "read" | .outbound => "outbound" | .draft => "draft" | .send => "send" | .mailbox => "mailbox" | .ingest => "ingest" | .cli => "cli", Json.mkObj []))
  [⟨"core", [], fun _ => pure .core⟩, ⟨"read", [], fun _ => pure .read⟩, ⟨"outbound", [], fun _ => pure .outbound⟩, ⟨"draft", [], fun _ => pure .draft⟩, ⟨"send", [], fun _ => pure .send⟩, ⟨"mailbox", [], fun _ => pure .mailbox⟩, ⟨"ingest", [], fun _ => pure .ingest⟩, ⟨"cli", [], fun _ => pure .cli⟩]
instance : OracleEncode GmailCrate := ⟨gmailCrateCodec.encode⟩
instance : OracleDecode GmailCrate := ⟨gmailCrateCodec.decode⟩
instance : NotOption GmailCrate := ⟨True.intro⟩
def preflightOutcomeCodec : Codec.ObjectCodec PreflightOutcome := Codec.variant
  (fun x => (match x with | .ok => "ok" | .validationError => "validationError" | .capabilityDenied => "capabilityDenied" | .resourceLimit => "resourceLimit", Json.mkObj []))
  [⟨"ok", [], fun _ => pure .ok⟩, ⟨"validationError", [], fun _ => pure .validationError⟩, ⟨"capabilityDenied", [], fun _ => pure .capabilityDenied⟩, ⟨"resourceLimit", [], fun _ => pure .resourceLimit⟩]
instance : OracleEncode PreflightOutcome := ⟨preflightOutcomeCodec.encode⟩
instance : OracleDecode PreflightOutcome := ⟨preflightOutcomeCodec.decode⟩
instance : NotOption PreflightOutcome := ⟨True.intro⟩
def transportCauseCodec : Codec.ObjectCodec TransportCause := Codec.variant
  (fun x => (match x with | .noSuchHost => "noSuchHost" | .dnsTemporary => "dnsTemporary" | .connectionRefused => "connectionRefused" | .networkUnreachable => "networkUnreachable" | .canceled => "canceled" | .timeout => "timeout" | .reset => "reset" | .other => "other", Json.mkObj []))
  [⟨"noSuchHost", [], fun _ => pure .noSuchHost⟩, ⟨"dnsTemporary", [], fun _ => pure .dnsTemporary⟩, ⟨"connectionRefused", [], fun _ => pure .connectionRefused⟩, ⟨"networkUnreachable", [], fun _ => pure .networkUnreachable⟩, ⟨"canceled", [], fun _ => pure .canceled⟩, ⟨"timeout", [], fun _ => pure .timeout⟩, ⟨"reset", [], fun _ => pure .reset⟩, ⟨"other", [], fun _ => pure .other⟩]
instance : OracleEncode TransportCause := ⟨transportCauseCodec.encode⟩
instance : OracleDecode TransportCause := ⟨transportCauseCodec.decode⟩
instance : NotOption TransportCause := ⟨True.intro⟩
def mutationDecisionCodec : Codec.ObjectCodec MutationDecision := Codec.variant
  (fun x => (match x with | .retry => "retry" | .stop => "stop" | .outcomeUnknown => "outcomeUnknown", Json.mkObj []))
  [⟨"retry", [], fun _ => pure .retry⟩, ⟨"stop", [], fun _ => pure .stop⟩, ⟨"outcomeUnknown", [], fun _ => pure .outcomeUnknown⟩]
instance : OracleEncode MutationDecision := ⟨mutationDecisionCodec.encode⟩
instance : OracleDecode MutationDecision := ⟨mutationDecisionCodec.decode⟩
instance : NotOption MutationDecision := ⟨True.intro⟩
def txnOpCodec : Codec.ObjectCodec TxnOp := Codec.variant
  (fun x => (match x with | .replace => "replace" | .revoke => "revoke", Json.mkObj []))
  [⟨"replace", [], fun _ => pure .replace⟩, ⟨"revoke", [], fun _ => pure .revoke⟩]
instance : OracleEncode TxnOp := ⟨txnOpCodec.encode⟩
instance : OracleDecode TxnOp := ⟨txnOpCodec.decode⟩
instance : NotOption TxnOp := ⟨True.intro⟩
def txnPhaseCodec : Codec.ObjectCodec TxnPhase := Codec.variant
  (fun x => (match x with | .idle => "idle" | .staged => "staged" | .journaled => "journaled" | .applied => "applied" | .cleaned => "cleaned", Json.mkObj []))
  [⟨"idle", [], fun _ => pure .idle⟩, ⟨"staged", [], fun _ => pure .staged⟩, ⟨"journaled", [], fun _ => pure .journaled⟩, ⟨"applied", [], fun _ => pure .applied⟩, ⟨"cleaned", [], fun _ => pure .cleaned⟩]
instance : OracleEncode TxnPhase := ⟨txnPhaseCodec.encode⟩
instance : OracleDecode TxnPhase := ⟨txnPhaseCodec.decode⟩
instance : NotOption TxnPhase := ⟨True.intro⟩
def tokenValCodec : Codec.ObjectCodec TokenVal := Codec.variant
  (fun x => (match x with | .old => "old" | .new => "new" | .absent => "absent", Json.mkObj []))
  [⟨"old", [], fun _ => pure .old⟩, ⟨"new", [], fun _ => pure .new⟩, ⟨"absent", [], fun _ => pure .absent⟩]
instance : OracleEncode TokenVal := ⟨tokenValCodec.encode⟩
instance : OracleDecode TokenVal := ⟨tokenValCodec.decode⟩
instance : NotOption TokenVal := ⟨True.intro⟩
def txnStateCodec : Codec.ObjectCodec TxnState := Codec.struct
  [⟨"op", fun x => OracleEncode.encode x.op⟩, ⟨"phase", fun x => OracleEncode.encode x.phase⟩,
   ⟨"live", fun x => OracleEncode.encode x.live⟩, ⟨"backup", fun x => OracleEncode.encode x.backup⟩]
  (fun j => do return ⟨← OracleDecode.decode (← j.getObjVal? "op"), ← OracleDecode.decode (← j.getObjVal? "phase"), ← OracleDecode.decode (← j.getObjVal? "live"), ← OracleDecode.decode (← j.getObjVal? "backup")⟩)
instance : OracleEncode TxnState := ⟨txnStateCodec.encode⟩
instance : OracleDecode TxnState := ⟨txnStateCodec.decode⟩
end Oracle.Groups.PluginsGP.GmailTier
