import Oracle.Groups.Core.Codecs.NodeStallWatchdog
import Oracle.Groups.Core.Eval
namespace Oracle.Groups.Core.NodeStallWatchdog
open Lean Oracle NokoSpec.Core.NodeStallWatchdog
private def obj := Json.mkObj
private def config := obj [("enabled", toJson true), ("checkIntervalSeconds", toJson "30"),
  ("stallThresholdSeconds", toJson "180"), ("nudgeGraceSeconds", toJson "90"),
  ("strategy", toJson "nudge"), ("maxNudges", toJson "2"), ("maxHandoverRestarts", toJson "2")]
private def defaultConfigExample := obj [("enabled", toJson false), ("checkIntervalSeconds", toJson "30"),
  ("stallThresholdSeconds", toJson "180"), ("nudgeGraceSeconds", toJson "90"),
  ("strategy", toJson "nudge"), ("maxNudges", toJson "2"), ("maxHandoverRestarts", toJson "2")]
private def state (idle nudges restarts : String) := obj [("idleSeconds", toJson idle),
  ("idleSinceLastNudgeSeconds", toJson "0"), ("consecutiveNudges", toJson nudges),
  ("handoverRestarts", toJson restarts), ("supportsFollowUp", toJson true),
  ("progressSinceLastNudge", toJson false), ("sessionMode", toJson "reuse"), ("restartPrompt", toJson "original")]
private def defaultHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return configCodec.encode defaultConfig
private def decideHandler (j : Json) : Except String Json := do
  Codec.object ["cfg", "st"] j
  let cfg ← configCodec.decode (← j.getObjVal? "cfg")
  let st ← stateCodec.decode (← j.getObjVal? "st")
  return encodeAction (decideStallAction cfg st)
private def deliveryHandler (j : Json) : Except String Json := do
  Codec.object ["cfg", "st", "progressedDuringSend"] j
  let cfg ← configCodec.decode (← j.getObjVal? "cfg")
  let st ← stateCodec.decode (← j.getObjVal? "st")
  let p ← j.getObjValAs? Bool "progressedDuringSend"
  return encodeAction (decideDeliveryFailureAction cfg st p)
private def chargeHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let markers ← Codec.list marker (← j.getObjVal? "a")
  return Codec.encodeU64 (reconstructCharge markers)
private def applyHandler (j : Json) : Except String Json := do
  Codec.object ["act", "st"] j
  let act ← action (← j.getObjVal? "act")
  let st ← stateCodec.decode (← j.getObjVal? "st")
  return stateCodec.encode (applyAction act st)
def traceDomainMaxSteps : Nat := 65536
-- n = 65537 is rejected with the domain error and is not a successful example.
private def traceHandler (j : Json) : Except String Json := do
  Codec.object ["cfg", "n", "st"] j
  let cfg ← configCodec.decode (← j.getObjVal? "cfg")
  let n ← Codec.u64 (← j.getObjVal? "n")
  let st ← stateCodec.decode (← j.getObjVal? "st")
  if n > traceDomainMaxSteps then throw "domain: n exceeds 65536"
  return stateCodec.encode (Oracle.Groups.Core.traceSafe cfg n st)
private def traceState (nudges restarts : String) (mode prompt : String) : Json :=
  obj [("idleSeconds", toJson "180"), ("idleSinceLastNudgeSeconds", toJson "90"),
    ("consecutiveNudges", toJson nudges), ("handoverRestarts", toJson restarts),
    ("supportsFollowUp", toJson true), ("progressSinceLastNudge", toJson false),
    ("sessionMode", toJson mode), ("restartPrompt", toJson prompt)]
private def traceArgs (n : String) : Json := obj [("cfg", config), ("n", toJson n),
  ("st", traceState "0" "0" "reuse" "original")]
-- Default policy is disabled with 30/180/90 seconds and caps of two.
-- Idle 180 reaches the threshold and permits a nudge; idle 179 does not.
-- Progress during delivery resets nudges; an exhausted restart budget fails.
-- Applying nudge increments the counter; applying none leaves the state unchanged.
def entries : List OracleEntry := [
  -- Zero steps preserve the state. Three steps nudge twice, then hand over with a fresh session.
  -- oracle-recursion: DOMAIN; bound: n<=65536; proof: traceSafe_eq
  ⟨"Core.NodeStallWatchdog", "trace", ``NokoSpec.Core.NodeStallWatchdog.trace, traceHandler,
    [(traceArgs "0", traceState "0" "0" "reuse" "original"),
     (traceArgs "3", traceState "0" "1" "fresh" "handoverSynthesized")]⟩,
  -- Only the two settled restart markers contribute to the charge.
  ⟨"Core.NodeStallWatchdog", "reconstructCharge", ``NokoSpec.Core.NodeStallWatchdog.reconstructCharge, chargeHandler,
    [(obj [("a", toJson ([] : List String))], toJson "0"),
     (obj [("a", toJson (["settledRerun", "unacceptedRunning", "settledHandover"] : List String))], toJson "2")]⟩,
  -- A nullary value has only one possible input; the required examples coincide.
  ⟨"Core.NodeStallWatchdog", "defaultConfig", ``NokoSpec.Core.NodeStallWatchdog.defaultConfig, defaultHandler,
    [(obj [], defaultConfigExample), (obj [], defaultConfigExample)]⟩,
  ⟨"Core.NodeStallWatchdog", "decideStallAction", ``NokoSpec.Core.NodeStallWatchdog.decideStallAction, decideHandler,
    [(obj [("cfg", config), ("st", state "180" "0" "0")], toJson "nudge"),
     (obj [("cfg", config), ("st", state "179" "0" "0")], toJson "none")]⟩,
  ⟨"Core.NodeStallWatchdog", "decideDeliveryFailureAction", ``NokoSpec.Core.NodeStallWatchdog.decideDeliveryFailureAction, deliveryHandler,
    [(obj [("cfg", config), ("st", state "0" "1" "0"), ("progressedDuringSend", toJson true)], toJson "resetNudges"),
     (obj [("cfg", config), ("st", state "0" "0" "2"), ("progressedDuringSend", toJson false)], toJson "failStalled")]⟩,
  ⟨"Core.NodeStallWatchdog", "applyAction", ``NokoSpec.Core.NodeStallWatchdog.applyAction, applyHandler,
    [(obj [("act", toJson "nudge"), ("st", state "0" "0" "0")], state "0" "1" "0"),
     (obj [("act", toJson "none"), ("st", state "0" "0" "0")], state "0" "0" "0")]⟩]
end Oracle.Groups.Core.NodeStallWatchdog
