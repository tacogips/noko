import Oracle.Groups.PluginsGP.Codecs.GmailTier
namespace Oracle.Groups.PluginsGP.GmailTier
open Lean Oracle NokoSpec.Plugins.Google.GmailTier NokoSpec.Foundation.Httpx
private def obj := Json.mkObj
private def v (k : String) := obj [("kind", toJson k), ("fields", obj [])]
private def b {α : Type} [ToJson α] (x : α) := toJson x
private def n (x : String) := Json.str x
private def failure (stage : String) (status : Json) := obj [("stage", b stage), ("lastStage", b stage), ("bytesWritten", b false), ("reused", b false), ("status", status)]
private def txn (op phase live : String) (backup : Json) := obj [("op", v op), ("phase", v phase), ("live", v live), ("backup", backup)]
private def linkedCratesHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a : GmailMode ← OracleDecode.decode (← j.getObjVal? "a")
  return OracleEncode.encode (NokoSpec.Plugins.Google.GmailTier.linkedCrates a)
private def requiredCrateHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a : GmailOpKind ← OracleDecode.decode (← j.getObjVal? "a")
  return OracleEncode.encode (NokoSpec.Plugins.Google.GmailTier.requiredCrate a)
private def modeAllowsHandler (j : Json) : Except String Json := do
  Codec.object ["m", "op"] j
  let m : GmailMode ← OracleDecode.decode (← j.getObjVal? "m")
  let op : GmailOpKind ← OracleDecode.decode (← j.getObjVal? "op")
  return OracleEncode.encode (NokoSpec.Plugins.Google.GmailTier.modeAllows m op)
private def PreflightOutcome_exitCodeHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a : PreflightOutcome ← OracleDecode.decode (← j.getObjVal? "a")
  return OracleEncode.encode (NokoSpec.Plugins.Google.GmailTier.PreflightOutcome.exitCode a)
private def preflightDecisionHandler (j : Json) : Except String Json := do
  Codec.object ["syntaxValid", "mode", "rootOps", "estimatedRequests"] j
  let syntaxValid : Bool ← OracleDecode.decode (← j.getObjVal? "syntaxValid")
  let mode : GmailMode ← OracleDecode.decode (← j.getObjVal? "mode")
  let rootOps : List GmailOpKind ← OracleDecode.decode (← j.getObjVal? "rootOps")
  let estimatedRequests : Nat ← OracleDecode.decode (← j.getObjVal? "estimatedRequests")
  return OracleEncode.encode (NokoSpec.Plugins.Google.GmailTier.preflightDecision syntaxValid mode rootOps estimatedRequests)
private def isTerminalCauseHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a : TransportCause ← OracleDecode.decode (← j.getObjVal? "a")
  return OracleEncode.encode (NokoSpec.Plugins.Google.GmailTier.isTerminalCause a)
private def writeFailedBeforeConnectionHandler (j : Json) : Except String Json := do
  Codec.object ["f", "cause"] j
  let f : Failure ← Oracle.Groups.Foundation.Httpx.decodeFailure (← j.getObjVal? "f")
  let cause : TransportCause ← OracleDecode.decode (← j.getObjVal? "cause")
  return OracleEncode.encode (NokoSpec.Plugins.Google.GmailTier.writeFailedBeforeConnection f cause)
private def mutationRetryDecisionHandler (j : Json) : Except String Json := do
  Codec.object ["f", "cause", "isRateLimit403", "retryAfterSec", "attempt", "maxRetries"] j
  let f : Failure ← Oracle.Groups.Foundation.Httpx.decodeFailure (← j.getObjVal? "f")
  let cause : TransportCause ← OracleDecode.decode (← j.getObjVal? "cause")
  let isRateLimit403 : Bool ← OracleDecode.decode (← j.getObjVal? "isRateLimit403")
  let retryAfterSec : Option Nat ← OracleDecode.decode (← j.getObjVal? "retryAfterSec")
  let attempt : Nat ← OracleDecode.decode (← j.getObjVal? "attempt")
  let maxRetries : Nat ← OracleDecode.decode (← j.getObjVal? "maxRetries")
  return OracleEncode.encode (NokoSpec.Plugins.Google.GmailTier.mutationRetryDecision f cause isRateLimit403 retryAfterSec attempt maxRetries)
private def recoverTxnHandler (j : Json) : Except String Json := do
  Codec.object ["s"] j
  let s : TxnState ← OracleDecode.decode (← j.getObjVal? "s")
  return OracleEncode.encode (NokoSpec.Plugins.Google.GmailTier.recoverTxn s)
-- Spec derivations: reader links core/read/cli; messageBox adds ingest. Read and
-- send operations require their respective crates, so sender permits send and reader
-- denies it. OK exits 0 and capability denial exits 5. The 1000 budget is allowed;
-- an unauthorized operation takes precedence over an exceeded budget. Timeout is
-- terminal, DNS failure is not; reset cannot be a pre-connection retry. A 429 with
-- a 60-second delay retries with attempts left, whereas 503 has unknown outcome.
-- Applied replacement installs the new token; staged revocation rolls back to old.
def entries : List OracleEntry := [
  ⟨"Plugins.Google.GmailTier", "linkedCrates", ``NokoSpec.Plugins.Google.GmailTier.linkedCrates, linkedCratesHandler, [(obj [("a", v "reader")], b [v "core", v "read", v "cli"]), (obj [("a", v "messageBox")], b [v "core", v "read", v "ingest", v "cli"])]⟩,
  ⟨"Plugins.Google.GmailTier", "requiredCrate", ``NokoSpec.Plugins.Google.GmailTier.requiredCrate, requiredCrateHandler, [(obj [("a", v "readQuery")], v "read"), (obj [("a", v "sendMut")], v "send")]⟩,
  ⟨"Plugins.Google.GmailTier", "modeAllows", ``NokoSpec.Plugins.Google.GmailTier.modeAllows, modeAllowsHandler, [(obj [("m", v "sender"), ("op", v "sendMut")], b true), (obj [("m", v "reader"), ("op", v "sendMut")], b false)]⟩,
  ⟨"Plugins.Google.GmailTier", "PreflightOutcome.exitCode", ``NokoSpec.Plugins.Google.GmailTier.PreflightOutcome.exitCode, PreflightOutcome_exitCodeHandler, [(obj [("a", v "ok")], n "0"), (obj [("a", v "capabilityDenied")], n "5")]⟩,
  ⟨"Plugins.Google.GmailTier", "preflightDecision", ``NokoSpec.Plugins.Google.GmailTier.preflightDecision, preflightDecisionHandler, [(obj [("syntaxValid", b true), ("mode", v "reader"), ("rootOps", b [v "readQuery"]), ("estimatedRequests", n "1000")], v "ok"), (obj [("syntaxValid", b true), ("mode", v "reader"), ("rootOps", b [v "sendMut"]), ("estimatedRequests", n "1001")], v "capabilityDenied")]⟩,
  ⟨"Plugins.Google.GmailTier", "isTerminalCause", ``NokoSpec.Plugins.Google.GmailTier.isTerminalCause, isTerminalCauseHandler, [(obj [("a", v "timeout")], b true), (obj [("a", v "noSuchHost")], b false)]⟩,
  ⟨"Plugins.Google.GmailTier", "writeFailedBeforeConnection", ``NokoSpec.Plugins.Google.GmailTier.writeFailedBeforeConnection, writeFailedBeforeConnectionHandler, [(obj [("f", failure "dns" .null), ("cause", v "noSuchHost")], b true), (obj [("f", failure "dns" .null), ("cause", v "reset")], b false)]⟩,
  ⟨"Plugins.Google.GmailTier", "mutationRetryDecision", ``NokoSpec.Plugins.Google.GmailTier.mutationRetryDecision, mutationRetryDecisionHandler, [(obj [("f", failure "response" (n "429")), ("cause", v "other"), ("isRateLimit403", b false), ("retryAfterSec", n "60"), ("attempt", n "0"), ("maxRetries", n "3")], v "retry"), (obj [("f", failure "response" (n "503")), ("cause", v "other"), ("isRateLimit403", b false), ("retryAfterSec", .null), ("attempt", n "0"), ("maxRetries", n "3")], v "outcomeUnknown")]⟩,
  ⟨"Plugins.Google.GmailTier", "recoverTxn", ``NokoSpec.Plugins.Google.GmailTier.recoverTxn, recoverTxnHandler, [(obj [("s", txn "replace" "applied" "old" (v "old"))], txn "replace" "idle" "new" .null), (obj [("s", txn "revoke" "staged" "absent" .null)], txn "revoke" "idle" "old" .null)]⟩,
]
end Oracle.Groups.PluginsGP.GmailTier
