import Oracle.Codec.Combinators
import Oracle.Entry
import Oracle.Groups.Foundation.Codecs.Httpx
namespace Oracle.Groups.PluginsGP.WrikeTier
open Lean Oracle NokoSpec.Plugins.Productivity.WrikeTier
def WrikeTierCodec : Codec.ObjectCodec WrikeTier := Codec.variant
  (fun x => (match x with | .reader => "reader" | .writer => "writer" | .admin => "admin", Json.mkObj []))
  [⟨"reader", [], fun _ => pure .reader⟩, ⟨"writer", [], fun _ => pure .writer⟩, ⟨"admin", [], fun _ => pure .admin⟩]
instance : OracleEncode WrikeTier := ⟨WrikeTierCodec.encode⟩
instance : OracleDecode WrikeTier := ⟨WrikeTierCodec.decode⟩
instance : NotOption WrikeTier := ⟨True.intro⟩
def WrikeCrateCodec : Codec.ObjectCodec WrikeCrate := Codec.variant
  (fun x => (match x with | .core => "core" | .read => "read" | .write => "write" | .admin => "admin" | .cli => "cli", Json.mkObj []))
  [⟨"core", [], fun _ => pure .core⟩, ⟨"read", [], fun _ => pure .read⟩, ⟨"write", [], fun _ => pure .write⟩, ⟨"admin", [], fun _ => pure .admin⟩, ⟨"cli", [], fun _ => pure .cli⟩]
instance : OracleEncode WrikeCrate := ⟨WrikeCrateCodec.encode⟩
instance : OracleDecode WrikeCrate := ⟨WrikeCrateCodec.decode⟩
instance : NotOption WrikeCrate := ⟨True.intro⟩
def WrikeRetryOutcomeCodec : Codec.ObjectCodec WrikeRetryOutcome := Codec.variant
  (fun x => (match x with | .retry => "retry" | .refreshOnce => "refreshOnce" | .stop => "stop" | .outcomeUnknown => "outcomeUnknown", Json.mkObj []))
  [⟨"retry", [], fun _ => pure .retry⟩, ⟨"refreshOnce", [], fun _ => pure .refreshOnce⟩, ⟨"stop", [], fun _ => pure .stop⟩, ⟨"outcomeUnknown", [], fun _ => pure .outcomeUnknown⟩]
instance : OracleEncode WrikeRetryOutcome := ⟨WrikeRetryOutcomeCodec.encode⟩
instance : OracleDecode WrikeRetryOutcome := ⟨WrikeRetryOutcomeCodec.decode⟩
instance : NotOption WrikeRetryOutcome := ⟨True.intro⟩
def ReconcileOutcomeCodec : Codec.ObjectCodec ReconcileOutcome := Codec.variant
  (fun x => (match x with | .delivered => "delivered" | .remainUncertain => "remainUncertain" | .conflictDuplicate => "conflictDuplicate", Json.mkObj []))
  [⟨"delivered", [], fun _ => pure .delivered⟩, ⟨"remainUncertain", [], fun _ => pure .remainUncertain⟩, ⟨"conflictDuplicate", [], fun _ => pure .conflictDuplicate⟩]
instance : OracleEncode ReconcileOutcome := ⟨ReconcileOutcomeCodec.encode⟩
instance : OracleDecode ReconcileOutcome := ⟨ReconcileOutcomeCodec.decode⟩
instance : NotOption ReconcileOutcome := ⟨True.intro⟩
def WrikeRedirectReqCodec : Codec.ObjectCodec WrikeRedirectReq := Codec.struct
  [⟨"isGet", fun x => OracleEncode.encode x.isGet⟩, ⟨"originHost", fun x => OracleEncode.encode x.originHost⟩, ⟨"scheme", fun x => OracleEncode.encode x.scheme⟩, ⟨"targetHost", fun x => OracleEncode.encode x.targetHost⟩, ⟨"port", fun x => OracleEncode.encode x.port⟩, ⟨"hasUserinfo", fun x => OracleEncode.encode x.hasUserinfo⟩, ⟨"hopCount", fun x => OracleEncode.encode x.hopCount⟩, ⟨"headers", fun x => OracleEncode.encode x.headers⟩]
  (fun j => do return ⟨← OracleDecode.decode (← j.getObjVal? "isGet"), ← OracleDecode.decode (← j.getObjVal? "originHost"), ← OracleDecode.decode (← j.getObjVal? "scheme"), ← OracleDecode.decode (← j.getObjVal? "targetHost"), ← OracleDecode.decode (← j.getObjVal? "port"), ← OracleDecode.decode (← j.getObjVal? "hasUserinfo"), ← OracleDecode.decode (← j.getObjVal? "hopCount"), ← OracleDecode.decode (← j.getObjVal? "headers")⟩)
instance : OracleEncode WrikeRedirectReq := ⟨WrikeRedirectReqCodec.encode⟩
instance : OracleDecode WrikeRedirectReq := ⟨WrikeRedirectReqCodec.decode⟩
instance : NotOption WrikeRedirectReq := ⟨True.intro⟩
def ReconcileInputCodec : Codec.ObjectCodec ReconcileInput := Codec.struct
  [⟨"pagesScanned", fun x => OracleEncode.encode x.pagesScanned⟩, ⟨"truncated", fun x => OracleEncode.encode x.truncated⟩, ⟨"repeatedCursor", fun x => OracleEncode.encode x.repeatedCursor⟩, ⟨"correlationMatches", fun x => OracleEncode.encode x.correlationMatches⟩]
  (fun j => do return ⟨← OracleDecode.decode (← j.getObjVal? "pagesScanned"), ← OracleDecode.decode (← j.getObjVal? "truncated"), ← OracleDecode.decode (← j.getObjVal? "repeatedCursor"), ← OracleDecode.decode (← j.getObjVal? "correlationMatches")⟩)
instance : OracleEncode ReconcileInput := ⟨ReconcileInputCodec.encode⟩
instance : OracleDecode ReconcileInput := ⟨ReconcileInputCodec.decode⟩
instance : NotOption ReconcileInput := ⟨True.intro⟩
end Oracle.Groups.PluginsGP.WrikeTier
