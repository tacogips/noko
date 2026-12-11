import Oracle.Codec.Combinators
import Oracle.Entry
namespace Oracle.Groups.PluginsGP.DocsCalendarMutate
open Lean Oracle NokoSpec.Plugins.Google.DocsCalendarMutate
def docRoleCodec : Codec.ObjectCodec DocRole := Codec.variant
  (fun x => (match x with | .reader => "reader" | .writer => "writer", Json.mkObj []))
  [⟨"reader", [], fun _ => pure .reader⟩, ⟨"writer", [], fun _ => pure .writer⟩]
instance : OracleEncode DocRole := ⟨docRoleCodec.encode⟩
instance : OracleDecode DocRole := ⟨docRoleCodec.decode⟩
instance : NotOption DocRole := ⟨True.intro⟩
def docCommandKindCodec : Codec.ObjectCodec DocCommandKind := Codec.variant
  (fun x => (match x with | .metaCmd => "metaCmd" | .readCmd => "readCmd" | .writeCmd => "writeCmd", Json.mkObj []))
  [⟨"metaCmd", [], fun _ => pure .metaCmd⟩, ⟨"readCmd", [], fun _ => pure .readCmd⟩, ⟨"writeCmd", [], fun _ => pure .writeCmd⟩]
instance : OracleEncode DocCommandKind := ⟨docCommandKindCodec.encode⟩
instance : OracleDecode DocCommandKind := ⟨docCommandKindCodec.decode⟩
instance : NotOption DocCommandKind := ⟨True.intro⟩
def analyticsErrCodeCodec : Codec.ObjectCodec AnalyticsErrCode := Codec.variant
  (fun x => (match x with | .transportFailed => "transportFailed" | .fileOperationFailed => "fileOperationFailed" | .authFailed => "authFailed" | .rateLimited => "rateLimited" | .upstreamUnavailable => "upstreamUnavailable" | .providerRejected => "providerRejected" | .refreshAndResend => "refreshAndResend", Json.mkObj []))
  [⟨"transportFailed", [], fun _ => pure .transportFailed⟩, ⟨"fileOperationFailed", [], fun _ => pure .fileOperationFailed⟩, ⟨"authFailed", [], fun _ => pure .authFailed⟩, ⟨"rateLimited", [], fun _ => pure .rateLimited⟩, ⟨"upstreamUnavailable", [], fun _ => pure .upstreamUnavailable⟩, ⟨"providerRejected", [], fun _ => pure .providerRejected⟩, ⟨"refreshAndResend", [], fun _ => pure .refreshAndResend⟩]
instance : OracleEncode AnalyticsErrCode := ⟨analyticsErrCodeCodec.encode⟩
instance : OracleDecode AnalyticsErrCode := ⟨analyticsErrCodeCodec.decode⟩
instance : NotOption AnalyticsErrCode := ⟨True.intro⟩
def responseCompletionCodec : Codec.ObjectCodec ResponseCompletion := Codec.variant
  (fun x => (match x with | .complete => "complete" | .incompleteSinkIO => "incompleteSinkIO" | .incompleteCancelled => "incompleteCancelled" | .incompleteBodyIO => "incompleteBodyIO", Json.mkObj []))
  [⟨"complete", [], fun _ => pure .complete⟩, ⟨"incompleteSinkIO", [], fun _ => pure .incompleteSinkIO⟩, ⟨"incompleteCancelled", [], fun _ => pure .incompleteCancelled⟩, ⟨"incompleteBodyIO", [], fun _ => pure .incompleteBodyIO⟩]
instance : OracleEncode ResponseCompletion := ⟨responseCompletionCodec.encode⟩
instance : OracleDecode ResponseCompletion := ⟨responseCompletionCodec.decode⟩
instance : NotOption ResponseCompletion := ⟨True.intro⟩
def calendarModeCodec : Codec.ObjectCodec CalendarMode := Codec.variant
  (fun x => (match x with | .reader => "reader" | .writer => "writer", Json.mkObj []))
  [⟨"reader", [], fun _ => pure .reader⟩, ⟨"writer", [], fun _ => pure .writer⟩]
instance : OracleEncode CalendarMode := ⟨calendarModeCodec.encode⟩
instance : OracleDecode CalendarMode := ⟨calendarModeCodec.decode⟩
instance : NotOption CalendarMode := ⟨True.intro⟩
def httpMethodCodec : Codec.ObjectCodec HttpMethod := Codec.variant
  (fun x => (match x with | .get => "get" | .post => "post" | .put => "put" | .patch => "patch" | .delete => "delete", Json.mkObj []))
  [⟨"get", [], fun _ => pure .get⟩, ⟨"post", [], fun _ => pure .post⟩, ⟨"put", [], fun _ => pure .put⟩, ⟨"patch", [], fun _ => pure .patch⟩, ⟨"delete", [], fun _ => pure .delete⟩]
instance : OracleEncode HttpMethod := ⟨httpMethodCodec.encode⟩
instance : OracleDecode HttpMethod := ⟨httpMethodCodec.decode⟩
instance : NotOption HttpMethod := ⟨True.intro⟩
def accessHintCodec : Codec.ObjectCodec AccessHint := Codec.variant
  (fun x => (match x with | .auto => "auto" | .read => "read" | .write => "write", Json.mkObj []))
  [⟨"auto", [], fun _ => pure .auto⟩, ⟨"read", [], fun _ => pure .read⟩, ⟨"write", [], fun _ => pure .write⟩]
instance : OracleEncode AccessHint := ⟨accessHintCodec.encode⟩
instance : OracleDecode AccessHint := ⟨accessHintCodec.decode⟩
instance : NotOption AccessHint := ⟨True.intro⟩
def tokenUseCodec : Codec.ObjectCodec TokenUse := Codec.variant
  (fun x => (match x with | .read => "read" | .write => "write", Json.mkObj []))
  [⟨"read", [], fun _ => pure .read⟩, ⟨"write", [], fun _ => pure .write⟩]
instance : OracleEncode TokenUse := ⟨tokenUseCodec.encode⟩
instance : OracleDecode TokenUse := ⟨tokenUseCodec.decode⟩
instance : NotOption TokenUse := ⟨True.intro⟩
def calTransportCauseCodec : Codec.ObjectCodec CalTransportCause := Codec.variant
  (fun x => (match x with | .noSuchHost => "noSuchHost" | .dnsTemporary => "dnsTemporary" | .connectionRefused => "connectionRefused" | .networkUnreachable => "networkUnreachable" | .canceled => "canceled" | .timeout => "timeout" | .reset => "reset" | .other => "other", Json.mkObj []))
  [⟨"noSuchHost", [], fun _ => pure .noSuchHost⟩, ⟨"dnsTemporary", [], fun _ => pure .dnsTemporary⟩, ⟨"connectionRefused", [], fun _ => pure .connectionRefused⟩, ⟨"networkUnreachable", [], fun _ => pure .networkUnreachable⟩, ⟨"canceled", [], fun _ => pure .canceled⟩, ⟨"timeout", [], fun _ => pure .timeout⟩, ⟨"reset", [], fun _ => pure .reset⟩, ⟨"other", [], fun _ => pure .other⟩]
instance : OracleEncode CalTransportCause := ⟨calTransportCauseCodec.encode⟩
instance : OracleDecode CalTransportCause := ⟨calTransportCauseCodec.decode⟩
instance : NotOption CalTransportCause := ⟨True.intro⟩
def calRetryDecisionCodec : Codec.ObjectCodec CalRetryDecision := Codec.variant
  (fun x => (match x with | .retry => "retry" | .stop => "stop" | .outcomeUnknown => "outcomeUnknown", Json.mkObj []))
  [⟨"retry", [], fun _ => pure .retry⟩, ⟨"stop", [], fun _ => pure .stop⟩, ⟨"outcomeUnknown", [], fun _ => pure .outcomeUnknown⟩]
instance : OracleEncode CalRetryDecision := ⟨calRetryDecisionCodec.encode⟩
instance : OracleDecode CalRetryDecision := ⟨calRetryDecisionCodec.decode⟩
instance : NotOption CalRetryDecision := ⟨True.intro⟩
def uploadStepStatusCodec : Codec.ObjectCodec UploadStepStatus := Codec.variant
  (fun x => (match x with | .completed => "completed" | .continueNext => "continueNext" | .retryZeroProgress => "retryZeroProgress" | .providerError => "providerError" | .outcomeUnknown => "outcomeUnknown", Json.mkObj []))
  [⟨"completed", [], fun _ => pure .completed⟩, ⟨"continueNext", [], fun _ => pure .continueNext⟩, ⟨"retryZeroProgress", [], fun _ => pure .retryZeroProgress⟩, ⟨"providerError", [], fun _ => pure .providerError⟩, ⟨"outcomeUnknown", [], fun _ => pure .outcomeUnknown⟩]
instance : OracleEncode UploadStepStatus := ⟨uploadStepStatusCodec.encode⟩
instance : OracleDecode UploadStepStatus := ⟨uploadStepStatusCodec.decode⟩
instance : NotOption UploadStepStatus := ⟨True.intro⟩
def outcomeCodec : Codec.ObjectCodec NokoSpec.Foundation.Httpx.Outcome := Codec.variant
  (fun x => (match x with | .notDispatched => "notDispatched" | .rejected => "rejected" | .unknown => "unknown", Json.mkObj []))
  [⟨"notDispatched", [], fun _ => pure .notDispatched⟩, ⟨"rejected", [], fun _ => pure .rejected⟩, ⟨"unknown", [], fun _ => pure .unknown⟩]
instance : OracleEncode NokoSpec.Foundation.Httpx.Outcome := ⟨outcomeCodec.encode⟩
instance : OracleDecode NokoSpec.Foundation.Httpx.Outcome := ⟨outcomeCodec.decode⟩
instance : NotOption NokoSpec.Foundation.Httpx.Outcome := ⟨True.intro⟩
def uploadUrlCodec : Codec.ObjectCodec UploadUrl := Codec.struct
  [⟨"scheme", fun x => OracleEncode.encode x.scheme⟩, ⟨"host", fun x => OracleEncode.encode x.host⟩, ⟨"hasPort", fun x => OracleEncode.encode x.hasPort⟩, ⟨"hasUserinfo", fun x => OracleEncode.encode x.hasUserinfo⟩, ⟨"hasFragment", fun x => OracleEncode.encode x.hasFragment⟩]
  (fun j => do return ⟨← OracleDecode.decode (← j.getObjVal? "scheme"), ← OracleDecode.decode (← j.getObjVal? "host"), ← OracleDecode.decode (← j.getObjVal? "hasPort"), ← OracleDecode.decode (← j.getObjVal? "hasUserinfo"), ← OracleDecode.decode (← j.getObjVal? "hasFragment")⟩)
instance : OracleEncode UploadUrl := ⟨uploadUrlCodec.encode⟩
instance : OracleDecode UploadUrl := ⟨uploadUrlCodec.decode⟩
instance : NotOption UploadUrl := ⟨True.intro⟩
def uploadStateCodec : Codec.ObjectCodec UploadState := Codec.struct
  [⟨"offset", fun x => OracleEncode.encode x.offset⟩, ⟨"total", fun x => OracleEncode.encode x.total⟩, ⟨"stalledCount", fun x => OracleEncode.encode x.stalledCount⟩]
  (fun j => do return ⟨← OracleDecode.decode (← j.getObjVal? "offset"), ← OracleDecode.decode (← j.getObjVal? "total"), ← OracleDecode.decode (← j.getObjVal? "stalledCount")⟩)
instance : OracleEncode UploadState := ⟨uploadStateCodec.encode⟩
instance : OracleDecode UploadState := ⟨uploadStateCodec.decode⟩
instance : NotOption UploadState := ⟨True.intro⟩
def uploadStepResultCodec : Codec.ObjectCodec UploadStepResult := Codec.struct
  [⟨"status", fun x => OracleEncode.encode x.status⟩, ⟨"nextOffset", fun x => OracleEncode.encode x.nextOffset⟩, ⟨"nextStalled", fun x => OracleEncode.encode x.nextStalled⟩, ⟨"resend", fun x => OracleEncode.encode x.resend⟩]
  (fun j => do return ⟨← OracleDecode.decode (← j.getObjVal? "status"), ← OracleDecode.decode (← j.getObjVal? "nextOffset"), ← OracleDecode.decode (← j.getObjVal? "nextStalled"), ← OracleDecode.decode (← j.getObjVal? "resend")⟩)
instance : OracleEncode UploadStepResult := ⟨uploadStepResultCodec.encode⟩
instance : OracleDecode UploadStepResult := ⟨uploadStepResultCodec.decode⟩
instance : NotOption UploadStepResult := ⟨True.intro⟩
def analyticsFailureResultCodec : Codec.ObjectCodec AnalyticsFailureResult := Codec.struct
  [⟨"code", fun x => OracleEncode.encode x.code⟩, ⟨"outcomeUnknown", fun x => OracleEncode.encode x.outcomeUnknown⟩, ⟨"resend", fun x => OracleEncode.encode x.resend⟩]
  (fun j => do return ⟨← OracleDecode.decode (← j.getObjVal? "code"), ← OracleDecode.decode (← j.getObjVal? "outcomeUnknown"), ← OracleDecode.decode (← j.getObjVal? "resend")⟩)
instance : OracleEncode AnalyticsFailureResult := ⟨analyticsFailureResultCodec.encode⟩
instance : OracleDecode AnalyticsFailureResult := ⟨analyticsFailureResultCodec.decode⟩
instance : NotOption AnalyticsFailureResult := ⟨True.intro⟩
def stageCodec : Codec.ObjectCodec NokoSpec.Foundation.Httpx.Stage := Codec.variant
  (fun x => (match x with | .none => "none" | .dns => "dns" | .connect => "connect" | .tls => "tls" | .requestWriting => "requestWriting" | .requestWritten => "requestWritten" | .response => "response", Json.mkObj []))
  [⟨"none", [], fun _ => pure .none⟩, ⟨"dns", [], fun _ => pure .dns⟩, ⟨"connect", [], fun _ => pure .connect⟩, ⟨"tls", [], fun _ => pure .tls⟩, ⟨"requestWriting", [], fun _ => pure .requestWriting⟩, ⟨"requestWritten", [], fun _ => pure .requestWritten⟩, ⟨"response", [], fun _ => pure .response⟩]
instance : OracleEncode NokoSpec.Foundation.Httpx.Stage := ⟨stageCodec.encode⟩
instance : OracleDecode NokoSpec.Foundation.Httpx.Stage := ⟨stageCodec.decode⟩
def failureCodec : Codec.ObjectCodec NokoSpec.Foundation.Httpx.Failure := Codec.struct
  [⟨"stage", fun x => OracleEncode.encode x.stage⟩, ⟨"lastStage", fun x => OracleEncode.encode x.lastStage⟩, ⟨"bytesWritten", fun x => OracleEncode.encode x.bytesWritten⟩, ⟨"reused", fun x => OracleEncode.encode x.reused⟩, ⟨"status", fun x => OracleEncode.encode x.status⟩]
  (fun j => do return ⟨← OracleDecode.decode (← j.getObjVal? "stage"), ← OracleDecode.decode (← j.getObjVal? "lastStage"), ← OracleDecode.decode (← j.getObjVal? "bytesWritten"), ← OracleDecode.decode (← j.getObjVal? "reused"), ← OracleDecode.decode (← j.getObjVal? "status")⟩)
instance : OracleEncode NokoSpec.Foundation.Httpx.Failure := ⟨failureCodec.encode⟩
instance : OracleDecode NokoSpec.Foundation.Httpx.Failure := ⟨failureCodec.decode⟩
def rangeCodec : Codec.ObjectCodec RangeHeader := Codec.variant
  (fun x => match x with
    | .absent => ("absent", Json.mkObj [])
    | .malformed => ("malformed", Json.mkObj [])
    | .present n => ("present", Json.mkObj [("lastByte", OracleEncode.encode n)]))
  [⟨"absent", [], fun _ => pure .absent⟩, ⟨"malformed", [], fun _ => pure .malformed⟩,
   ⟨"present", ["lastByte"], fun j => return .present (← OracleDecode.decode (← j.getObjVal? "lastByte"))⟩]
instance : OracleEncode RangeHeader := ⟨rangeCodec.encode⟩
instance : OracleDecode RangeHeader := ⟨rangeCodec.decode⟩
def chunkCodec : Codec.ObjectCodec ChunkResponse := Codec.variant
  (fun x => match x with
    | .http2xx => ("http2xx", Json.mkObj [])
    | .http308 loc range => ("http308", Json.mkObj [("location", OracleEncode.encode loc), ("range", OracleEncode.encode range)])
    | .http3xxOther => ("http3xxOther", Json.mkObj [])
    | .http4xx => ("http4xx", Json.mkObj [])
    | .http5xx => ("http5xx", Json.mkObj [])
    | .transportFailed n => ("transportFailed", Json.mkObj [("notDispatched", toJson n)]))
  [⟨"http2xx", [], fun _ => pure .http2xx⟩,
   ⟨"http308", ["location", "range"], fun j => return .http308 (← OracleDecode.decode (← j.getObjVal? "location")) (← OracleDecode.decode (← j.getObjVal? "range"))⟩,
   ⟨"http3xxOther", [], fun _ => pure .http3xxOther⟩, ⟨"http4xx", [], fun _ => pure .http4xx⟩,
   ⟨"http5xx", [], fun _ => pure .http5xx⟩,
   ⟨"transportFailed", ["notDispatched"], fun j => return .transportFailed (← j.getObjValAs? Bool "notDispatched")⟩]
instance : OracleEncode ChunkResponse := ⟨chunkCodec.encode⟩
instance : OracleDecode ChunkResponse := ⟨chunkCodec.decode⟩
end Oracle.Groups.PluginsGP.DocsCalendarMutate
