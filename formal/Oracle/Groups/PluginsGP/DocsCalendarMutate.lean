import Oracle.Groups.PluginsGP.Codecs.DocsCalendarMutate
namespace Oracle.Groups.PluginsGP.DocsCalendarMutate
open Lean Oracle NokoSpec.Plugins.Google.DocsCalendarMutate
private def obj := Json.mkObj
private def s := Json.str
private def b (x : Bool) := toJson x
private def v (k : String) := obj [("kind", s k), ("fields", obj [])]
private def url (scheme : String) := obj [("scheme", s scheme), ("host", s "www.googleapis.com"), ("hasPort", b false), ("hasUserinfo", b false), ("hasFragment", b false)]
private def docAllowsHandler (j : Json) : Except String Json := do
  Codec.object ["a", "b"] j
  let a : DocRole ← OracleDecode.decode (← j.getObjVal? "a")
  let b : DocCommandKind ← OracleDecode.decode (← j.getObjVal? "b")
  return OracleEncode.encode (NokoSpec.Plugins.Google.DocsCalendarMutate.docAllows a b)
private def validUploadUrlHandler (j : Json) : Except String Json := do
  Codec.object ["u"] j
  let u : UploadUrl ← OracleDecode.decode (← j.getObjVal? "u")
  return OracleEncode.encode (NokoSpec.Plugins.Google.DocsCalendarMutate.validUploadUrl u)
private def analyticsMapFailureHandler (j : Json) : Except String Json := do
  Codec.object ["isGet", "didRefresh", "dispatchOutcome", "httpStatus", "responseState"] j
  let isGet : Bool ← OracleDecode.decode (← j.getObjVal? "isGet")
  let didRefresh : Bool ← OracleDecode.decode (← j.getObjVal? "didRefresh")
  let dispatchOutcome : NokoSpec.Foundation.Httpx.Outcome ← OracleDecode.decode (← j.getObjVal? "dispatchOutcome")
  let httpStatus : Option Nat ← OracleDecode.decode (← j.getObjVal? "httpStatus")
  let responseState : ResponseCompletion ← OracleDecode.decode (← j.getObjVal? "responseState")
  return OracleEncode.encode (NokoSpec.Plugins.Google.DocsCalendarMutate.analyticsMapFailure isGet didRefresh dispatchOutcome httpStatus responseState)
private def deleteConfirmValidHandler (j : Json) : Except String Json := do
  Codec.object ["confirm", "targetResource"] j
  let confirm : String ← OracleDecode.decode (← j.getObjVal? "confirm")
  let targetResource : String ← OracleDecode.decode (← j.getObjVal? "targetResource")
  return OracleEncode.encode (NokoSpec.Plugins.Google.DocsCalendarMutate.deleteConfirmValid confirm targetResource)
private def rawApiTokenUseHandler (j : Json) : Except String Json := do
  Codec.object ["a", "b"] j
  let a : HttpMethod ← OracleDecode.decode (← j.getObjVal? "a")
  let b : AccessHint ← OracleDecode.decode (← j.getObjVal? "b")
  return OracleEncode.encode (NokoSpec.Plugins.Google.DocsCalendarMutate.rawApiTokenUse a b)
private def calModeAllowsRawHandler (j : Json) : Except String Json := do
  Codec.object ["mode", "method", "access"] j
  let mode : CalendarMode ← OracleDecode.decode (← j.getObjVal? "mode")
  let method : HttpMethod ← OracleDecode.decode (← j.getObjVal? "method")
  let access : AccessHint ← OracleDecode.decode (← j.getObjVal? "access")
  return OracleEncode.encode (NokoSpec.Plugins.Google.DocsCalendarMutate.calModeAllowsRaw mode method access)
private def calIsTerminalCauseHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a : CalTransportCause ← OracleDecode.decode (← j.getObjVal? "a")
  return OracleEncode.encode (NokoSpec.Plugins.Google.DocsCalendarMutate.calIsTerminalCause a)
private def uploadChunkStepHandler (j : Json) : Except String Json := do
  Codec.object ["sessionUrl", "st", "chunkEnd", "resp"] j
  let sessionUrl : UploadUrl ← OracleDecode.decode (← j.getObjVal? "sessionUrl")
  let st : UploadState ← OracleDecode.decode (← j.getObjVal? "st")
  let chunkEnd : Nat ← OracleDecode.decode (← j.getObjVal? "chunkEnd")
  let resp : ChunkResponse ← OracleDecode.decode (← j.getObjVal? "resp")
  return OracleEncode.encode (NokoSpec.Plugins.Google.DocsCalendarMutate.uploadChunkStep sessionUrl st chunkEnd resp)
private def calTransportAllowedHandler (j : Json) : Except String Json := do
  Codec.object ["f", "cause"] j
  let f : NokoSpec.Foundation.Httpx.Failure ← OracleDecode.decode (← j.getObjVal? "f")
  let cause : CalTransportCause ← OracleDecode.decode (← j.getObjVal? "cause")
  return OracleEncode.encode (NokoSpec.Plugins.Google.DocsCalendarMutate.calTransportAllowed f cause)
private def calWriteRetryHandler (j : Json) : Except String Json := do
  Codec.object ["f", "cause", "isRateLimit403", "retryAfterSec", "attempt", "maxRetries"] j
  let f : NokoSpec.Foundation.Httpx.Failure ← OracleDecode.decode (← j.getObjVal? "f")
  let cause : CalTransportCause ← OracleDecode.decode (← j.getObjVal? "cause")
  let isRateLimit403 : Bool ← OracleDecode.decode (← j.getObjVal? "isRateLimit403")
  let retryAfterSec : Option Nat ← OracleDecode.decode (← j.getObjVal? "retryAfterSec")
  let attempt : Nat ← OracleDecode.decode (← j.getObjVal? "attempt")
  let maxRetries : Nat ← OracleDecode.decode (← j.getObjVal? "maxRetries")
  return OracleEncode.encode (NokoSpec.Plugins.Google.DocsCalendarMutate.calWriteRetry f cause isRateLimit403 retryAfterSec attempt maxRetries)
private def failure (stage : String) (status : Json) := obj [("stage", v stage), ("lastStage", v stage), ("bytesWritten", b false), ("reused", b false), ("status", status)]
private def state := obj [("offset", s "0"), ("total", s "10"), ("stalledCount", s "0")]
private def result (kind : String) (offset : String) := obj [("status", v kind), ("nextOffset", s offset), ("nextStalled", s "0"), ("resend", b false)]
-- Derived from the spec: role gates, HTTPS validation, dispatch uncertainty, confirmation and terminal cause branches.
-- A full chunk completes; an early success is uncertain. DNS before dispatch permits retry,
-- while a 5xx after a write has an unknown outcome.
def entries : List OracleEntry := [
  ⟨"Plugins.Google.DocsCalendarMutate", "uploadChunkStep", ``NokoSpec.Plugins.Google.DocsCalendarMutate.uploadChunkStep, uploadChunkStepHandler, [(obj [("sessionUrl", url "https"), ("st", state), ("chunkEnd", s "10"), ("resp", v "http2xx")], result "completed" "10"), (obj [("sessionUrl", url "https"), ("st", obj [("offset", s "0"), ("total", s "262145"), ("stalledCount", s "0")]), ("chunkEnd", s "262144"), ("resp", v "http2xx")], result "outcomeUnknown" "0")]⟩,
  ⟨"Plugins.Google.DocsCalendarMutate", "calTransportAllowed", ``NokoSpec.Plugins.Google.DocsCalendarMutate.calTransportAllowed, calTransportAllowedHandler, [(obj [("f", failure "dns" .null), ("cause", v "noSuchHost")], b true), (obj [("f", failure "dns" .null), ("cause", v "timeout")], b false)]⟩,
  ⟨"Plugins.Google.DocsCalendarMutate", "calWriteRetry", ``NokoSpec.Plugins.Google.DocsCalendarMutate.calWriteRetry, calWriteRetryHandler, [(obj [("f", failure "dns" .null), ("cause", v "noSuchHost"), ("isRateLimit403", b false), ("retryAfterSec", .null), ("attempt", s "0"), ("maxRetries", s "1")], v "retry"), (obj [("f", failure "response" (s "500")), ("cause", v "other"), ("isRateLimit403", b false), ("retryAfterSec", .null), ("attempt", s "0"), ("maxRetries", s "1")], v "outcomeUnknown")]⟩,
  ⟨"Plugins.Google.DocsCalendarMutate", "docAllows", ``NokoSpec.Plugins.Google.DocsCalendarMutate.docAllows, docAllowsHandler, [(obj [("a", v "reader"), ("b", v "readCmd")], b true), (obj [("a", v "reader"), ("b", v "writeCmd")], b false)]⟩,
  ⟨"Plugins.Google.DocsCalendarMutate", "validUploadUrl", ``NokoSpec.Plugins.Google.DocsCalendarMutate.validUploadUrl, validUploadUrlHandler, [(obj [("u", url "https")], b true), (obj [("u", url "http")], b false)]⟩,
  ⟨"Plugins.Google.DocsCalendarMutate", "analyticsMapFailure", ``NokoSpec.Plugins.Google.DocsCalendarMutate.analyticsMapFailure, analyticsMapFailureHandler, [(obj [("isGet", b false), ("didRefresh", b false), ("dispatchOutcome", v "unknown"), ("httpStatus", .null), ("responseState", v "complete")], obj [("code", v "transportFailed"), ("outcomeUnknown", b true), ("resend", b false)]), (obj [("isGet", b true), ("didRefresh", b true), ("dispatchOutcome", v "unknown"), ("httpStatus", s "401"), ("responseState", v "complete")], obj [("code", v "authFailed"), ("outcomeUnknown", b false), ("resend", b false)])]⟩,
  ⟨"Plugins.Google.DocsCalendarMutate", "deleteConfirmValid", ``NokoSpec.Plugins.Google.DocsCalendarMutate.deleteConfirmValid, deleteConfirmValidHandler, [(obj [("confirm", s "x"), ("targetResource", s "x")], b true), (obj [("confirm", s ""), ("targetResource", s "x")], b false)]⟩,
  ⟨"Plugins.Google.DocsCalendarMutate", "rawApiTokenUse", ``NokoSpec.Plugins.Google.DocsCalendarMutate.rawApiTokenUse, rawApiTokenUseHandler, [(obj [("a", v "get"), ("b", v "auto")], v "read"), (obj [("a", v "post"), ("b", v "read")], v "write")]⟩,
  ⟨"Plugins.Google.DocsCalendarMutate", "calModeAllowsRaw", ``NokoSpec.Plugins.Google.DocsCalendarMutate.calModeAllowsRaw, calModeAllowsRawHandler, [(obj [("mode", v "reader"), ("method", v "get"), ("access", v "read")], b true), (obj [("mode", v "reader"), ("method", v "post"), ("access", v "read")], b false)]⟩,
  ⟨"Plugins.Google.DocsCalendarMutate", "calIsTerminalCause", ``NokoSpec.Plugins.Google.DocsCalendarMutate.calIsTerminalCause, calIsTerminalCauseHandler, [(obj [("a", v "timeout")], b true), (obj [("a", v "noSuchHost")], b false)]⟩,
]
end Oracle.Groups.PluginsGP.DocsCalendarMutate
