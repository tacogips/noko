import Oracle.Groups.Foundation.Codecs.Routine
namespace Oracle.Groups.Foundation.Routine
open Lean Oracle NokoSpec.Foundation.Routine
private def obj := Json.mkObj
private def s := Json.str
private def resolved (policy : String) (q : Json := .null) (c : Json := .null) :=
  obj [("policy", s policy), ("source", s "default"), ("maxQueuedRuns", q), ("maxConcurrentRuns", c)]
private def settings (policy : Json) := obj [("policy", policy), ("maxQueuedRuns", .null), ("maxConcurrentRuns", .null)]
private def state (a q : String) := obj [("active", s a), ("queued", s q)]
private def selectHandler (j : Json) : Except String Json := do
  Codec.object ["binding", "workflow"] j
  let b ← Codec.optional decodeSettings (← j.getObjVal? "binding")
  let w ← Codec.optional decodeSettings (← j.getObjVal? "workflow")
  let (v, src) := selectSettings b w
  return toJson [encodeSettings v, encodeSource src]
private def resolveHandler (j : Json) : Except String Json := do
  Codec.object ["binding", "workflow"] j
  let b ← Codec.optional decodeSettings (← j.getObjVal? "binding")
  let w ← Codec.optional decodeSettings (← j.getObjVal? "workflow")
  return match resolveOverlap b w with
    | .ok v => obj [("ok", encodeResolved v)]
    | .error .invalidMaxQueued => obj [("error", s "invalidMaxQueued")]
    | .error .invalidMaxConcurrent => obj [("error", s "invalidMaxConcurrent")]
private def activeHandler (j : Json) : Except String Json := do
  Codec.object ["r"] j
  return Codec.encodeOptional Codec.encodeU64 (maxActiveOf (← decodeResolved (← j.getObjVal? "r")))
private def queuedHandler (j : Json) : Except String Json := do
  Codec.object ["r"] j
  return Codec.encodeU64 (maxQueuedOf (← decodeResolved (← j.getObjVal? "r")))
private def admitHandler (j : Json) : Except String Json := do
  Codec.object ["r", "st"] j
  let r ← decodeResolved (← j.getObjVal? "r")
  let st ← decodeState (← j.getObjVal? "st")
  let (st', d) := NokoSpec.Foundation.Routine.admit r st
  let label := match d with
    | .startNow => "startNow" | .skipRun => "skipRun" | .cancelAndStart => "cancelAndStart"
    | .enqueue => "enqueue" | .rejectQueueFull => "rejectQueueFull"
  return toJson [encodeState st', s label]
private def completeHandler (j : Json) : Except String Json := do
  Codec.object ["r", "st"] j
  let r ← decodeResolved (← j.getObjVal? "r")
  let st ← decodeState (← j.getObjVal? "st")
  return encodeState (completeOne r st)
private def completionHandler (j : Json) : Except String Json := do
  Codec.object ["c", "atSec"] j
  let c ← j.getObjVal? "c"
  Codec.object ["lastRunAt", "runCount"] c
  let old ← Codec.optional Codec.i64 (← c.getObjVal? "lastRunAt")
  let count ← Codec.u64 (← c.getObjVal? "runCount")
  let timestamp ← Codec.i64 (← j.getObjVal? "atSec")
  let result := recordRunCompletion ⟨old, count⟩ timestamp
  return obj [("lastRunAt", Codec.encodeOptional Codec.encodeI64 result.lastRunAt), ("runCount", Codec.encodeU64 result.runCount)]
-- No explicit settings select the default; a binding with a policy takes precedence.
-- Default skip permits one active run and queues none. Queue defaults to capacity one.
-- Completion retains the maximum timestamp and increments the count.
def entries : List OracleEntry := [
  ⟨"Foundation.Routine", "selectSettings", ``NokoSpec.Foundation.Routine.selectSettings, selectHandler,
    [(obj [("binding", .null), ("workflow", .null)], toJson [settings .null, s "default"]),
     (obj [("binding", settings (s "queue")), ("workflow", .null)], toJson [settings (s "queue"), s "binding"])]⟩,
  ⟨"Foundation.Routine", "resolveOverlap", ``NokoSpec.Foundation.Routine.resolveOverlap, resolveHandler,
    [(obj [("binding", .null), ("workflow", .null)], obj [("ok", resolved "skip")]),
     (obj [("binding", settings (s "queue")), ("workflow", .null)], obj [("ok", obj [("policy", s "queue"), ("source", s "binding"), ("maxQueuedRuns", s "1"), ("maxConcurrentRuns", .null)])])]⟩,
  ⟨"Foundation.Routine", "maxActiveOf", ``NokoSpec.Foundation.Routine.maxActiveOf, activeHandler,
    [(obj [("r", resolved "skip")], s "1"), (obj [("r", resolved "concurrent")], .null)]⟩,
  ⟨"Foundation.Routine", "maxQueuedOf", ``NokoSpec.Foundation.Routine.maxQueuedOf, queuedHandler,
    [(obj [("r", resolved "skip")], s "0"), (obj [("r", resolved "queue")], s "1")]⟩,
  ⟨"Foundation.Routine", "admit", ``NokoSpec.Foundation.Routine.admit, admitHandler,
    [(obj [("r", resolved "skip"), ("st", state "0" "0")], toJson [state "1" "0", s "startNow"]),
     (obj [("r", resolved "queue"), ("st", state "1" "0")], toJson [state "1" "1", s "enqueue"])]⟩,
  ⟨"Foundation.Routine", "completeOne", ``NokoSpec.Foundation.Routine.completeOne, completeHandler,
    [(obj [("r", resolved "skip"), ("st", state "0" "0")], state "0" "0"),
     (obj [("r", resolved "queue"), ("st", state "1" "1")], state "1" "0")]⟩,
  ⟨"Foundation.Routine", "recordRunCompletion", ``NokoSpec.Foundation.Routine.recordRunCompletion, completionHandler,
    [(obj [("c", obj [("lastRunAt", .null), ("runCount", s "0")]), ("atSec", s "0")], obj [("lastRunAt", s "0"), ("runCount", s "1")]),
     (obj [("c", obj [("lastRunAt", s "9"), ("runCount", s "2")]), ("atSec", s "5")], obj [("lastRunAt", s "9"), ("runCount", s "3")])]⟩]
end Oracle.Groups.Foundation.Routine
