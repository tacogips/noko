import Oracle.Groups.Foundation.Codecs
namespace Oracle.Groups.Foundation.Httpx
open Lean Oracle NokoSpec.Foundation.Httpx
def encodeStage : Stage → Json
  | .none => toJson "none" | .dns => toJson "dns" | .connect => toJson "connect"
  | .tls => toJson "tls" | .requestWriting => toJson "requestWriting"
  | .requestWritten => toJson "requestWritten" | .response => toJson "response"
def decodeStage (j : Json) : Except String Stage := do
  let v : String ← fromJson? j
  match v with
  | "none" => pure .none | "dns" => pure .dns | "connect" => pure .connect
  | "tls" => pure .tls | "requestWriting" => pure .requestWriting
  | "requestWritten" => pure .requestWritten | "response" => pure .response
  | _ => throw "unknown stage"
def decodeEvent (j : Json) : Except String Event := do
  let kind ← j.getObjValAs? String "kind"
  match kind with
  | "attemptStart" => Codec.object ["kind"] j *> pure .attemptStart
  | "dnsStart" => Codec.object ["kind"] j *> pure .dnsStart
  | "dnsDone" => do Codec.object ["kind", "ok"] j; return .dnsDone (← j.getObjValAs? Bool "ok")
  | "connectStart" => Codec.object ["kind"] j *> pure .connectStart
  | "connectDone" => do Codec.object ["kind", "ok"] j; return .connectDone (← j.getObjValAs? Bool "ok")
  | "tlsStart" => Codec.object ["kind"] j *> pure .tlsStart
  | "tlsDone" => Codec.object ["kind"] j *> pure .tlsDone
  | "tlsFailed" => Codec.object ["kind"] j *> pure .tlsFailed
  | "connHandedOver" => do Codec.object ["kind", "reused"] j; return .connHandedOver (← j.getObjValAs? Bool "reused")
  | "wroteHeaders" => Codec.object ["kind"] j *> pure .wroteHeaders
  | "wroteRequest" => do Codec.object ["kind", "ok"] j; return .wroteRequest (← j.getObjValAs? Bool "ok")
  | "gotFirstResponseByte" => Codec.object ["kind"] j *> pure .gotFirstResponseByte
  | _ => throw "unknown event"
def decodeErr (j : Json) : Except String ErrInfo := do
  Codec.object ["isContext", "isDNS"] j
  return ⟨← j.getObjValAs? Bool "isContext", ← j.getObjValAs? Bool "isDNS"⟩
def decodeFailure (j : Json) : Except String Failure := do
  Codec.object ["stage", "lastStage", "bytesWritten", "reused", "status"] j
  return ⟨← decodeStage (← j.getObjVal? "stage"), ← decodeStage (← j.getObjVal? "lastStage"),
    ← j.getObjValAs? Bool "bytesWritten", ← j.getObjValAs? Bool "reused", ← Codec.optional Codec.i64 (← j.getObjVal? "status")⟩
def encodeFailure (f : Failure) : Json := Json.mkObj
  [("stage", encodeStage f.stage), ("lastStage", encodeStage f.lastStage), ("bytesWritten", toJson f.bytesWritten),
   ("reused", toJson f.reused), ("status", Codec.encodeOptional Codec.encodeI64 f.status)]
def decodeAttempt (j : Json) : Except String Attempt := do
  Codec.object ["stage", "reused"] j
  return ⟨← decodeStage (← j.getObjVal? "stage"), ← j.getObjValAs? Bool "reused"⟩
def encodeAttempt (a : Attempt) : Json := Json.mkObj [("stage", encodeStage a.stage), ("reused", toJson a.reused)]
def decodeTracker (j : Json) : Except String Tracker := do
  Codec.object ["cur", "best", "preCanceled", "observerAttached", "everHandedOver", "preHandoffFailureObserved", "https"] j
  return ⟨← decodeAttempt (← j.getObjVal? "cur"), ← decodeStage (← j.getObjVal? "best"),
    ← j.getObjValAs? Bool "preCanceled", ← j.getObjValAs? Bool "observerAttached", ← j.getObjValAs? Bool "everHandedOver",
    ← j.getObjValAs? Bool "preHandoffFailureObserved", ← j.getObjValAs? Bool "https"⟩
def encodeTracker (t : Tracker) : Json := Json.mkObj
  [("cur", encodeAttempt t.cur), ("best", encodeStage t.best), ("preCanceled", toJson t.preCanceled),
   ("observerAttached", toJson t.observerAttached), ("everHandedOver", toJson t.everHandedOver),
   ("preHandoffFailureObserved", toJson t.preHandoffFailureObserved), ("https", toJson t.https)]
def decodeHeaders (j : Json) : Except String (List (String × String)) := Codec.list (fun pair => do
  let xs ← pair.getArr?
  if xs.size != 2 then throw "expected header pair"
  return (← fromJson? xs[0]!, ← fromJson? xs[1]!)) j
def encodeHeaders (hs : List (String × String)) : Json := Codec.encodeList (fun (k,v) => toJson [k,v]) hs
def decodeRules (j : Json) : Except String RedirectRules := do
  Codec.object ["hosts", "sameHostOnly", "keepCredentialsOnSameHost", "resendBody", "sensitiveHeaders", "maxRedirects"] j
  return ⟨← j.getObjValAs? (List String) "hosts", ← j.getObjValAs? Bool "sameHostOnly",
    ← j.getObjValAs? Bool "keepCredentialsOnSameHost", ← j.getObjValAs? Bool "resendBody",
    ← j.getObjValAs? (List String) "sensitiveHeaders", ← Codec.u64 (← j.getObjVal? "maxRedirects")⟩
def decodeRequest (j : Json) : Except String RedirectRequest := do
  Codec.object ["originHost", "scheme", "hasUserinfo", "targetHost", "status", "carriesBody", "hopCount", "headers"] j
  return ⟨← j.getObjValAs? String "originHost", ← j.getObjValAs? String "scheme", ← j.getObjValAs? Bool "hasUserinfo",
    ← j.getObjValAs? String "targetHost", ← Codec.u64 (← j.getObjVal? "status"), ← j.getObjValAs? Bool "carriesBody",
    ← Codec.u64 (← j.getObjVal? "hopCount"), ← decodeHeaders (← j.getObjVal? "headers")⟩
def encodeDecision : RedirectDecision → Json
  | .refuse => Json.mkObj [("kind", toJson "refuse")]
  | .follow hs => Json.mkObj [("kind", toJson "follow"), ("headers", encodeHeaders hs)]
end Oracle.Groups.Foundation.Httpx
