import Oracle.Groups.Foundation.Codecs
namespace Oracle.Groups.Foundation.Retry
open Lean Oracle NokoSpec.Foundation.Retry

def decodeVerdict (j : Json) : Except String Verdict := do
  Codec.object ["retryable", "retryAfterMs"] j
  return ⟨← j.getObjValAs? Bool "retryable", ← Codec.optional Codec.u64 (← j.getObjVal? "retryAfterMs")⟩
def decodeStep (j : Json) : Except String Step := do
  Codec.object ["succeeded", "verdict", "elapsedAfterMs", "canceledBeforeSleep"] j
  return ⟨← j.getObjValAs? Bool "succeeded", ← decodeVerdict (← j.getObjVal? "verdict"),
    ← Codec.u64 (← j.getObjVal? "elapsedAfterMs"), ← j.getObjValAs? Bool "canceledBeforeSleep"⟩
def encodeReason (r : StopReason) : Json := toJson (match r with
  | .notStarted => "notStarted" | .nonRetryable => "nonRetryable"
  | .retryDisabled => "retryDisabled" | .retryExhausted => "retryExhausted"
  | .methodNotRetryable => "methodNotRetryable" | .canceled => "canceled" | .succeeded => "succeeded")

/-- A finite prefix and an explicit value for every subsequent script index. -/
def decodeScript (j : Json) : Except String (Nat → Step) := do
  Codec.object ["steps", "default"] j
  let steps ← Codec.list decodeStep (← j.getObjVal? "steps")
  let fallback ← decodeStep (← j.getObjVal? "default")
  return fun i => steps[i]?.getD fallback

def terminalStep (s : Step) : Bool := s.succeeded || !s.verdict.retryable || s.canceledBeforeSleep

def decodeFiniteScript (j : Json) : Except String (List Step × Step) := do
  Codec.object ["steps", "default"] j
  let steps ← Codec.list decodeStep (← j.getObjVal? "steps")
  let d ← decodeStep (← j.getObjVal? "default")
  unless terminalStep d do throw "domain: default step must stop the loop"
  return (steps, d)

def scriptOf (steps : List Step) (d : Step) : Nat → Step := fun i => steps[i]?.getD d

def encodeStats (stats : Stats) : Json := Json.mkObj [
  ("requestAttempts", Codec.encodeU64 stats.requestAttempts),
  ("retryAttempts", Codec.encodeU64 stats.retryAttempts),
  ("stop", encodeReason stats.stop),
  ("backoffTotalMs", Codec.encodeU64 stats.backoffTotalMs),
  ("sleeps", toJson (stats.sleeps.map Codec.encodeU64))]
end Oracle.Groups.Foundation.Retry
