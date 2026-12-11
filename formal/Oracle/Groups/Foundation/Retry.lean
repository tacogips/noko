import Oracle.Groups.Foundation.Codecs.Retry
import Oracle.Groups.Foundation.Eval
namespace Oracle.Groups.Foundation.Retry
open Lean Oracle NokoSpec.Foundation.Retry
private def obj := Json.mkObj
private def s := Json.str
private def nextHandler (j : Json) : Except String Json := do
  Codec.object ["j", "p", "attempt", "idempotent", "verdict", "elapsedMs"] j
  let jitter ← decodeJitter (← j.getObjVal? "j")
  let policy ← decodePolicy (← j.getObjVal? "p")
  let attempt ← Codec.u64 (← j.getObjVal? "attempt")
  let idempotent ← j.getObjValAs? Bool "idempotent"
  let verdict ← decodeVerdict (← j.getObjVal? "verdict")
  let elapsed ← Codec.u64 (← j.getObjVal? "elapsedMs")
  let (delay, reason) := evalNext jitter policy attempt idempotent verdict elapsed
  return toJson [Codec.encodeU64 delay, encodeReason reason]
private def loopHandler (j : Json) : Except String Json := do
  Codec.object ["j", "p", "idempotent", "script", "fuel", "attempt"] j
  let jitter ← decodeJitter (← j.getObjVal? "j")
  let policy ← decodePolicy (← j.getObjVal? "p")
  let idem ← j.getObjValAs? Bool "idempotent"
  let (steps, d) ← decodeFiniteScript (← j.getObjVal? "script")
  unless terminalStep d do throw "domain: default step must stop the loop"
  let fuel ← Codec.u64 (← j.getObjVal? "fuel")
  let attempt ← Codec.u64 (← j.getObjVal? "attempt")
  return encodeStats (evalRunLoopFinite jitter policy idem steps d fuel attempt)
private def runHandler (j : Json) : Except String Json := do
  Codec.object ["j", "p", "idempotent", "preCanceled", "script"] j
  let jitter ← decodeJitter (← j.getObjVal? "j")
  let policy ← decodePolicy (← j.getObjVal? "p")
  let idem ← j.getObjValAs? Bool "idempotent"
  let canceled ← j.getObjValAs? Bool "preCanceled"
  let (steps, d) ← decodeFiniteScript (← j.getObjVal? "script")
  unless terminalStep d do throw "domain: default step must stop the loop"
  return encodeStats (evalRunFinite jitter policy idem canceled steps d)
private def policy := obj [("maxAttempts", s "3"), ("baseMs", s "10"), ("maxDelayMs", .null), ("maxElapsedMs", .null), ("maxExponent", s "0")]
private def args (attempt : String) (retryable : Bool) := obj [("j", obj [("kind", s "none")]), ("p", policy), ("attempt", s attempt), ("idempotent", toJson true), ("verdict", obj [("retryable", toJson retryable), ("retryAfterMs", .null)]), ("elapsedMs", s "0")]
private def nextArgs (p : Json) (idempotent : Bool) (ra : Json) (elapsed : String) :=
  obj [("j", obj [("kind", s "none")]), ("p", p), ("attempt", s "0"),
    ("idempotent", toJson idempotent), ("verdict", obj [("retryable", toJson true), ("retryAfterMs", ra)]),
    ("elapsedMs", s elapsed)]
private def policyWith (attempts : String) (cap elapsed : Json) :=
  obj [("maxAttempts", s attempts), ("baseMs", s "10"), ("maxDelayMs", cap),
    ("maxElapsedMs", elapsed), ("maxExponent", s "0")]
private def step (success canceled : Bool) := obj [("succeeded", toJson success),
  ("verdict", obj [("retryable", toJson true), ("retryAfterMs", .null)]),
  ("elapsedAfterMs", s "0"), ("canceledBeforeSleep", toJson canceled)]
private def script (steps : List Json) := obj [("steps", toJson steps), ("default", step true false)]
private def loopArgs (steps : List Json) (fuel : String) := obj [("j", obj [("kind", s "none")]),
  ("p", policy), ("idempotent", toJson true), ("script", script steps), ("fuel", s fuel), ("attempt", s "0")]
private def runArgs (steps : List Json) (canceled : Bool) := obj [("j", obj [("kind", s "none")]),
  ("p", policy), ("idempotent", toJson true), ("script", script steps), ("preCanceled", toJson canceled)]
private def stats (requests retries : String) (stop : String) (total : String) (sleeps : List Json) :=
  obj [("requestAttempts", s requests), ("retryAttempts", s retries), ("stop", s stop),
    ("backoffTotalMs", s total), ("sleeps", toJson sleeps)]
-- Non-retryable takes precedence; a retryable first attempt waits 10 * 2^0 ms;
-- the third request exhausts the three-attempt policy without sleeping.
def entries : List OracleEntry := [
  -- oracle-recursion: CLAMP; bound: script length minus attempt plus one; proof: Oracle.evalRunLoopFinite_eq
  ⟨"Foundation.Retry", "runLoop", ``NokoSpec.Foundation.Retry.runLoop, loopHandler,
    [ -- First failure sleeps 10 ms, then the second request succeeds.
     (loopArgs [step false false, step true false] "3", stats "2" "1" "succeeded" "10" [s "10"]),
     -- Zero fuel makes no requests.
     (loopArgs [] "0", stats "0" "0" "retryExhausted" "0" []),
     -- A successful first step stops even at the maximum u64 fuel.
     (loopArgs [step true false] "18446744073709551615", stats "1" "0" "succeeded" "0" []),
     -- Cancellation after the first decision records the planned sleep without retries.
     (loopArgs [step false true] "3", stats "1" "0" "canceled" "0" [s "10"]) ]⟩,
  -- oracle-recursion: CLAMP; bound: script length plus one; proof: Oracle.evalRunFinite_eq
  ⟨"Foundation.Retry", "run", ``NokoSpec.Foundation.Retry.run, runHandler,
    [ -- Pre-cancellation stops before the first request.
     (runArgs [] true, stats "0" "0" "notStarted" "0" []),
     -- A retryable failure followed by success performs two requests.
     (runArgs [step false false, step true false] false, stats "2" "1" "succeeded" "10" [s "10"]) ]⟩,
  ⟨"Foundation.Retry", "next", ``NokoSpec.Foundation.Retry.next, nextHandler,
    [(args "0" false, toJson [s "0", s "nonRetryable"]),
     (args "0" true, toJson [s "10", s "succeeded"]),
     (args "2" true, toJson [s "0", s "retryExhausted"]),
     -- Attempt 1 has base delay 20; uniform 5000 basis points halves it to 10.
     (obj [("j", obj [("kind", s "uniform"), ("factorBps", s "5000")]),
       ("p", policy), ("attempt", s "1"), ("idempotent", toJson true),
       ("verdict", obj [("retryable", toJson true), ("retryAfterMs", .null)]),
       ("elapsedMs", s "0")], toJson [s "10", s "succeeded"]),
     -- Non-idempotent requests stop before scheduling a delay.
     (nextArgs policy false .null "0", toJson [s "0", s "methodNotRetryable"]),
     -- Zero configured attempts normalizes to one and disables retries.
     (nextArgs (policyWith "0" .null .null) true .null "0", toJson [s "0", s "retryDisabled"]),
     -- Elapsed time equal to the limit is already exhausted.
     (nextArgs (policyWith "3" .null (s "20")) true .null "20", toJson [s "0", s "retryExhausted"]),
     -- Retry-After 15 is accepted; a cap of 12 reduces it to 12.
     (nextArgs policy true (s "15") "0", toJson [s "15", s "succeeded"]),
     (nextArgs (policyWith "3" (s "12") .null) true (s "15") "0", toJson [s "12", s "succeeded"]),
     -- Elapsed 10 plus Retry-After 15 exceeds the limit 20.
     (nextArgs (policyWith "3" .null (s "20")) true (s "15") "10", toJson [s "0", s "retryExhausted"]) ]⟩]
end Oracle.Groups.Foundation.Retry
