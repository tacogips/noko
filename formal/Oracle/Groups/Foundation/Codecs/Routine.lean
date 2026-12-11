import Oracle.Groups.Foundation.Codecs
namespace Oracle.Groups.Foundation.Routine
open Lean Oracle NokoSpec.Foundation.Routine
def decodePolicy (j : Json) : Except String OverlapPolicy := do
  let x : String ← fromJson? j
  match x with
  | "skip" => pure .skip | "cancelRunning" => pure .cancelRunning
  | "queue" => pure .queue | "concurrent" => pure .concurrent
  | _ => throw "unknown policy"
def encodePolicy : OverlapPolicy → Json
  | .skip => toJson "skip" | .cancelRunning => toJson "cancelRunning"
  | .queue => toJson "queue" | .concurrent => toJson "concurrent"
def encodeSource : OverlapSource → Json
  | .binding => toJson "binding" | .workflow => toJson "workflow" | .default => toJson "default"
def decodeSource (j : Json) : Except String OverlapSource := do
  let x : String ← fromJson? j
  match x with
  | "binding" => pure .binding | "workflow" => pure .workflow | "default" => pure .default
  | _ => throw "unknown source"
def decodeSettings (j : Json) : Except String OverlapSettings := do
  Codec.object ["policy", "maxQueuedRuns", "maxConcurrentRuns"] j
  return ⟨← Codec.optional decodePolicy (← j.getObjVal? "policy"),
    ← Codec.optional Codec.i64 (← j.getObjVal? "maxQueuedRuns"),
    ← Codec.optional Codec.i64 (← j.getObjVal? "maxConcurrentRuns")⟩
def encodeSettings (x : OverlapSettings) : Json := Json.mkObj
  [("policy", Codec.encodeOptional encodePolicy x.policy), ("maxQueuedRuns", Codec.encodeOptional Codec.encodeI64 x.maxQueuedRuns),
   ("maxConcurrentRuns", Codec.encodeOptional Codec.encodeI64 x.maxConcurrentRuns)]
def decodeResolved (j : Json) : Except String ResolvedOverlap := do
  Codec.object ["policy", "source", "maxQueuedRuns", "maxConcurrentRuns"] j
  return ⟨← decodePolicy (← j.getObjVal? "policy"), ← decodeSource (← j.getObjVal? "source"),
    ← Codec.optional Codec.u64 (← j.getObjVal? "maxQueuedRuns"),
    ← Codec.optional Codec.u64 (← j.getObjVal? "maxConcurrentRuns")⟩
def encodeResolved (x : ResolvedOverlap) : Json := Json.mkObj
  [("policy", encodePolicy x.policy), ("source", encodeSource x.source),
   ("maxQueuedRuns", Codec.encodeOptional Codec.encodeU64 x.maxQueuedRuns),
   ("maxConcurrentRuns", Codec.encodeOptional Codec.encodeU64 x.maxConcurrentRuns)]
def decodeState (j : Json) : Except String OverlapState := do
  Codec.object ["active", "queued"] j
  return ⟨← Codec.u64 (← j.getObjVal? "active"), ← Codec.u64 (← j.getObjVal? "queued")⟩
def encodeState (x : OverlapState) : Json := Json.mkObj [("active", Codec.encodeU64 x.active), ("queued", Codec.encodeU64 x.queued)]
end Oracle.Groups.Foundation.Routine
