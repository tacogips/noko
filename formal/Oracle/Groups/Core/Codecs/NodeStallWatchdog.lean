import Oracle.Entry
namespace Oracle.Groups.Core.NodeStallWatchdog
open Lean Oracle NokoSpec.Core.NodeStallWatchdog

def strategy (j : Json) : Except String StallStrategy := do
  match (← fromJson? j : String) with
  | "nudge" => pure .nudge | "rerun" => pure .rerun | _ => throw "unknown strategy"
def mode (j : Json) : Except String SessionMode := do
  match (← fromJson? j : String) with
  | "reuse" => pure .reuse | "fresh" => pure .fresh | _ => throw "unknown session mode"
def prompt (j : Json) : Except String RestartPrompt := do
  match (← fromJson? j : String) with
  | "original" => pure .original | "handoverSynthesized" => pure .handoverSynthesized | _ => throw "unknown restart prompt"
def action (j : Json) : Except String StallAction := do
  match (← fromJson? j : String) with
  | "none" => pure .none | "resetNudges" => pure .resetNudges | "nudge" => pure .nudge
  | "rerun" => pure .rerun | "handoverRestart" => pure .handoverRestart | "failStalled" => pure .failStalled
  | _ => throw "unknown action"
def encodeAction : StallAction → Json
  | .none => toJson "none" | .resetNudges => toJson "resetNudges" | .nudge => toJson "nudge"
  | .rerun => toJson "rerun" | .handoverRestart => toJson "handoverRestart" | .failStalled => toJson "failStalled"
def marker (j : Json) : Except String ExecutionMarker := do
  match (← fromJson? j : String) with
  | "settledRerun" => pure .settledRerun
  | "settledHandover" => pure .settledHandover
  | "unacceptedRunning" => pure .unacceptedRunning
  | "completed" => pure .completed
  | "otherFailed" => pure .otherFailed
  | _ => throw "unknown execution marker"
def configCodec : Codec.ObjectCodec StallConfig := Codec.struct
  [⟨"enabled", fun x => toJson x.enabled⟩, ⟨"checkIntervalSeconds", fun x => Codec.encodeU64 x.checkIntervalSeconds⟩,
   ⟨"stallThresholdSeconds", fun x => Codec.encodeU64 x.stallThresholdSeconds⟩,
   ⟨"nudgeGraceSeconds", fun x => Codec.encodeU64 x.nudgeGraceSeconds⟩,
   ⟨"strategy", fun x => toJson (match x.strategy with | .nudge => "nudge" | .rerun => "rerun")⟩,
   ⟨"maxNudges", fun x => Codec.encodeU64 x.maxNudges⟩,
   ⟨"maxHandoverRestarts", fun x => Codec.encodeU64 x.maxHandoverRestarts⟩]
  (fun j => do return ⟨← j.getObjValAs? Bool "enabled", ← Codec.u64 (← j.getObjVal? "checkIntervalSeconds"),
    ← Codec.u64 (← j.getObjVal? "stallThresholdSeconds"), ← Codec.u64 (← j.getObjVal? "nudgeGraceSeconds"),
    ← strategy (← j.getObjVal? "strategy"), ← Codec.u64 (← j.getObjVal? "maxNudges"), ← Codec.u64 (← j.getObjVal? "maxHandoverRestarts")⟩)
def stateCodec : Codec.ObjectCodec StallState := Codec.struct
  [⟨"idleSeconds", fun x => Codec.encodeU64 x.idleSeconds⟩,
   ⟨"idleSinceLastNudgeSeconds", fun x => Codec.encodeU64 x.idleSinceLastNudgeSeconds⟩,
   ⟨"consecutiveNudges", fun x => Codec.encodeU64 x.consecutiveNudges⟩,
   ⟨"handoverRestarts", fun x => Codec.encodeU64 x.handoverRestarts⟩,
   ⟨"supportsFollowUp", fun x => toJson x.supportsFollowUp⟩,
   ⟨"progressSinceLastNudge", fun x => toJson x.progressSinceLastNudge⟩,
   ⟨"sessionMode", fun x => toJson (match x.sessionMode with | .reuse => "reuse" | .fresh => "fresh")⟩,
   ⟨"restartPrompt", fun x => toJson (match x.restartPrompt with | .original => "original" | .handoverSynthesized => "handoverSynthesized")⟩]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "idleSeconds"), ← Codec.u64 (← j.getObjVal? "idleSinceLastNudgeSeconds"),
    ← Codec.u64 (← j.getObjVal? "consecutiveNudges"), ← Codec.u64 (← j.getObjVal? "handoverRestarts"),
    ← j.getObjValAs? Bool "supportsFollowUp", ← j.getObjValAs? Bool "progressSinceLastNudge",
    ← mode (← j.getObjVal? "sessionMode"), ← prompt (← j.getObjVal? "restartPrompt")⟩)
end Oracle.Groups.Core.NodeStallWatchdog
