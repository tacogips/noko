import Oracle.Groups.Foundation.Codecs.Httpx
namespace Oracle.Groups.Foundation.Httpx
open Lean Oracle NokoSpec.Foundation.Httpx
private def obj := Json.mkObj
private def s := Json.str
private def rankHandler (j : Json) : Except String Json := do
  Codec.object ["stage"] j
  return Codec.encodeU64 (Stage.rank (← decodeStage (← j.getObjVal? "stage")))
private def maxHandler (j : Json) : Except String Json := do
  Codec.object ["a", "b"] j
  let a ← decodeStage (← j.getObjVal? "a")
  let b ← decodeStage (← j.getObjVal? "b")
  return encodeStage (Stage.max a b)
private def minHandler (j : Json) : Except String Json := do
  Codec.object ["a", "b"] j
  let a ← decodeStage (← j.getObjVal? "a")
  let b ← decodeStage (← j.getObjVal? "b")
  return encodeStage (minStage a b)
private def hookHandler (j : Json) : Except String Json := do
  Codec.object ["e"] j
  return encodeStage (hookStage (← decodeEvent (← j.getObjVal? "e")))
private def evidenceHandler (j : Json) : Except String Json := do
  Codec.object ["e", "previous"] j
  let e ← decodeEvent (← j.getObjVal? "e")
  let previous ← j.getObjValAs? Bool "previous"
  return toJson (updateFailureEvidence e previous)
private def event (name : String) := obj [("kind", s name)]
private def fallbackHandler (j : Json) : Except String Json := do
  Codec.object ["https", "err"] j
  let https ← j.getObjValAs? Bool "https"
  let err ← Codec.optional decodeErr (← j.getObjVal? "err")
  return encodeStage (fallbackStage https err)
private def outcomeHandler (j : Json) : Except String Json := do
  Codec.object ["f"] j
  let f ← decodeFailure (← j.getObjVal? "f")
  return s (match f.outcome with | .notDispatched => "notDispatched" | .rejected => "rejected" | .unknown => "unknown")
private def dispatchedHandler (j : Json) : Except String Json := do
  Codec.object ["f"] j
  return toJson (Failure.notDispatched (← decodeFailure (← j.getObjVal? "f")))
private def retryHandler (j : Json) : Except String Json := do
  Codec.object ["f", "safeMethod"] j
  let f ← decodeFailure (← j.getObjVal? "f")
  let safe ← j.getObjValAs? Bool "safeMethod"
  return s (match writeRetryDecision f safe with | .retry => "retry" | .stop => "stop" | .unknown => "unknown")
private def stepHandler (j : Json) : Except String Json := do
  Codec.object ["t", "e"] j
  let t ← decodeTracker (← j.getObjVal? "t")
  let e ← decodeEvent (← j.getObjVal? "e")
  return encodeTracker (t.step e)
private def runHandler (j : Json) : Except String Json := do
  Codec.object ["t", "events"] j
  let t ← decodeTracker (← j.getObjVal? "t")
  let events ← Codec.list decodeEvent (← j.getObjVal? "events")
  return encodeTracker (t.run events)
private def classifyHandler (j : Json) : Except String Json := do
  Codec.object ["t", "resp", "err"] j
  let t ← decodeTracker (← j.getObjVal? "t")
  let resp ← Codec.optional Codec.i64 (← j.getObjVal? "resp")
  let err ← Codec.optional decodeErr (← j.getObjVal? "err")
  return encodeFailure (classify t resp err)
private def stripHandler (j : Json) : Except String Json := do
  Codec.object ["sensitive", "headers"] j
  let sensitive ← j.getObjValAs? (List String) "sensitive"
  let hs ← decodeHeaders (← j.getObjVal? "headers")
  return encodeHeaders (stripRedirectHeaders sensitive hs)
private def refuseHandler (j : Json) : Except String Json := do
  Codec.object ["req"] j
  return encodeDecision (refuseRedirects (← decodeRequest (← j.getObjVal? "req")))
private def followHandler (j : Json) : Except String Json := do
  Codec.object ["rules", "req"] j
  let rules ← decodeRules (← j.getObjVal? "rules")
  let req ← decodeRequest (← j.getObjVal? "req")
  return encodeDecision (followRedirects rules req)
private def hostsHandler (j : Json) : Except String Json := do
  Codec.object ["hosts", "req"] j
  let hosts ← j.getObjValAs? (List String) "hosts"
  let req ← decodeRequest (← j.getObjVal? "req")
  return encodeDecision (allowHosts hosts req)
private def failure (stage : String) (bytes : Bool) (status : Json) := obj
  [("stage", s stage), ("lastStage", s "none"), ("bytesWritten", toJson bytes), ("reused", toJson false), ("status", status)]
private def tracker (stage : String) (failed : Bool) := obj
  [("cur", obj [("stage", s stage), ("reused", toJson false)]), ("best", s stage),
   ("preCanceled", toJson false), ("observerAttached", toJson false), ("everHandedOver", toJson false),
   ("preHandoffFailureObserved", toJson failed), ("https", toJson false)]
private def req (scheme : String) := obj [("originHost", s "a"), ("scheme", s scheme), ("hasUserinfo", toJson false),
  ("targetHost", s "b"), ("status", s "302"), ("carriesBody", toJson false), ("hopCount", s "0"), ("headers", toJson ([] : List Json))]
private def rules := obj [("hosts", toJson ([] : List String)), ("sameHostOnly", toJson false),
  ("keepCredentialsOnSameHost", toJson false), ("resendBody", toJson false),
  ("sensitiveHeaders", toJson ([] : List String)), ("maxRedirects", s "10")]
private def follow := obj [("kind", s "follow"), ("headers", toJson ([] : List Json))]
private def refuse := obj [("kind", s "refuse")]
-- Rank orders none through response as 0 through 6; max and min select by rank.
-- Attempt start resets evidence, while a TLS failure records it.
def entries : List OracleEntry := [
  -- Without an error fallback is none; a DNS error reports DNS regardless of HTTPS.
  ⟨"Foundation.Httpx", "fallbackStage", ``NokoSpec.Foundation.Httpx.fallbackStage, fallbackHandler,
    [(obj [("https", toJson false), ("err", .null)], s "none"),
     (obj [("https", toJson true), ("err", obj [("isContext", toJson false), ("isDNS", toJson true)])], s "dns")]⟩,
  -- No bytes and no response at DNS is not dispatched; a response is rejected.
  ⟨"Foundation.Httpx", "Failure.outcome", ``NokoSpec.Foundation.Httpx.Failure.outcome, outcomeHandler,
    [(obj [("f", failure "none" false .null)], s "notDispatched"), (obj [("f", failure "response" true (s "400"))], s "rejected")]⟩,
  ⟨"Foundation.Httpx", "Failure.notDispatched", ``NokoSpec.Foundation.Httpx.Failure.notDispatched, dispatchedHandler,
    [(obj [("f", failure "none" false .null)], toJson true), (obj [("f", failure "response" true (s "400"))], toJson false)]⟩,
  -- A safe unwritten request can retry; written bytes produce an unknown outcome.
  ⟨"Foundation.Httpx", "writeRetryDecision", ``NokoSpec.Foundation.Httpx.writeRetryDecision, retryHandler,
    [(obj [("f", failure "none" false .null), ("safeMethod", toJson true)], s "retry"),
     (obj [("f", failure "response" true (s "400")), ("safeMethod", toJson true)], s "unknown")]⟩,
  -- Attempt start resets the current stage; TLS failure advances both stages and records failure.
  ⟨"Foundation.Httpx", "Tracker.step", ``NokoSpec.Foundation.Httpx.Tracker.step, stepHandler,
    [(obj [("t", tracker "none" false), ("e", event "attemptStart")], tracker "none" false),
     (obj [("t", tracker "none" false), ("e", event "tlsFailed")], tracker "tls" true)]⟩,
  ⟨"Foundation.Httpx", "Tracker.run", ``NokoSpec.Foundation.Httpx.Tracker.run, runHandler,
    [(obj [("t", tracker "none" false), ("events", toJson ([] : List Json))], tracker "none" false),
     (obj [("t", tracker "none" false), ("events", toJson [event "tlsFailed"])], tracker "tls" true)]⟩,
  -- No observer evidence leaves bytesWritten true; a response sets stage response.
  ⟨"Foundation.Httpx", "classify", ``NokoSpec.Foundation.Httpx.classify, classifyHandler,
    [(obj [("t", tracker "none" false), ("resp", .null), ("err", .null)], failure "none" true .null),
     (obj [("t", tracker "none" false), ("resp", s "200"), ("err", .null)], failure "response" true (s "200"))]⟩,
  -- Header filtering is case insensitive and always removes authorization.
  ⟨"Foundation.Httpx", "stripRedirectHeaders", ``NokoSpec.Foundation.Httpx.stripRedirectHeaders, stripHandler,
    [(obj [("sensitive", toJson ([] : List String)), ("headers", toJson ([] : List Json))], toJson ([] : List Json)),
     (obj [("sensitive", toJson ([] : List String)), ("headers", toJson [toJson [s "Authorization", s "secret"], toJson [s "Accept", s "json"]])], toJson [toJson [s "Accept", s "json"]])]⟩,
  -- Refusal ignores the request. HTTP fails the HTTPS requirement; HTTPS follows here.
  ⟨"Foundation.Httpx", "refuseRedirects", ``NokoSpec.Foundation.Httpx.refuseRedirects, refuseHandler,
    [(obj [("req", req "http")], refuse), (obj [("req", req "https")], refuse)]⟩,
  ⟨"Foundation.Httpx", "followRedirects", ``NokoSpec.Foundation.Httpx.followRedirects, followHandler,
    [(obj [("rules", rules), ("req", req "http")], refuse), (obj [("rules", rules), ("req", req "https")], follow)]⟩,
  -- The target b is refused by an empty allowlist and accepted when b is listed.
  ⟨"Foundation.Httpx", "allowHosts", ``NokoSpec.Foundation.Httpx.allowHosts, hostsHandler,
    [(obj [("hosts", toJson ([] : List String)), ("req", req "https")], refuse),
     (obj [("hosts", toJson (["b"] : List String)), ("req", req "https")], follow)]⟩,
  ⟨"Foundation.Httpx", "Stage.rank", ``NokoSpec.Foundation.Httpx.Stage.rank, rankHandler,
    [(obj [("stage", s "none")], s "0"), (obj [("stage", s "response")], s "6")]⟩,
  ⟨"Foundation.Httpx", "Stage.max", ``NokoSpec.Foundation.Httpx.Stage.max, maxHandler,
    [(obj [("a", s "none"), ("b", s "none")], s "none"), (obj [("a", s "dns"), ("b", s "tls")], s "tls")]⟩,
  ⟨"Foundation.Httpx", "minStage", ``NokoSpec.Foundation.Httpx.minStage, minHandler,
    [(obj [("a", s "none"), ("b", s "none")], s "none"), (obj [("a", s "dns"), ("b", s "tls")], s "dns")]⟩,
  ⟨"Foundation.Httpx", "hookStage", ``NokoSpec.Foundation.Httpx.hookStage, hookHandler,
    [(obj [("e", event "attemptStart")], s "none"), (obj [("e", event "tlsFailed")], s "tls")]⟩,
  ⟨"Foundation.Httpx", "updateFailureEvidence", ``NokoSpec.Foundation.Httpx.updateFailureEvidence, evidenceHandler,
    [(obj [("e", event "attemptStart"), ("previous", toJson true)], toJson false),
     (obj [("e", event "tlsFailed"), ("previous", toJson false)], toJson true)]⟩]
end Oracle.Groups.Foundation.Httpx
