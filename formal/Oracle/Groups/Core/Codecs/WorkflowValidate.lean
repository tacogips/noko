import Oracle.Entry
namespace Oracle.Groups.Core.WorkflowValidate
open Lean Oracle NokoSpec.Core.WorkflowValidate

def transitionCodec : Codec.ObjectCodec Transition := Codec.struct
  [⟨"toStepId", fun t => toJson t.toStepId⟩, ⟨"resumeStepId", fun t => toJson t.resumeStepId⟩,
   ⟨"joinStepId", fun t => toJson t.joinStepId⟩]
  (fun j => do return ⟨← j.getObjValAs? (Option String) "toStepId", ← j.getObjValAs? (Option String) "resumeStepId", ← j.getObjValAs? (Option String) "joinStepId"⟩)
def resolvedCodec : Codec.ObjectCodec ResolvedStallPolicy := Codec.struct
  [⟨"enabled", fun x => toJson x.enabled⟩,
   ⟨"checkIntervalSeconds", fun x => Codec.encodeU64 x.checkIntervalSeconds⟩,
   ⟨"stallThresholdSeconds", fun x => Codec.encodeU64 x.stallThresholdSeconds⟩,
   ⟨"nudgeGraceSeconds", fun x => Codec.encodeU64 x.nudgeGraceSeconds⟩,
   ⟨"maxNudges", fun x => Codec.encodeU64 x.maxNudges⟩,
   ⟨"maxHandoverRestarts", fun x => Codec.encodeU64 x.maxHandoverRestarts⟩]
  (fun j => do return ⟨← j.getObjValAs? Bool "enabled", ← Codec.u64 (← j.getObjVal? "checkIntervalSeconds"),
    ← Codec.u64 (← j.getObjVal? "stallThresholdSeconds"), ← Codec.u64 (← j.getObjVal? "nudgeGraceSeconds"),
    ← Codec.u64 (← j.getObjVal? "maxNudges"), ← Codec.u64 (← j.getObjVal? "maxHandoverRestarts")⟩)
def partialCodec : Codec.ObjectCodec PartialStallPolicy := Codec.struct
  [⟨"enabled", fun x => toJson x.enabled⟩,
   ⟨"checkIntervalSeconds", fun x => x.checkIntervalSeconds.elim Json.null Codec.encodeU64⟩,
   ⟨"stallThresholdSeconds", fun x => x.stallThresholdSeconds.elim Json.null Codec.encodeU64⟩,
   ⟨"nudgeGraceSeconds", fun x => x.nudgeGraceSeconds.elim Json.null Codec.encodeU64⟩,
   ⟨"maxNudges", fun x => x.maxNudges.elim Json.null Codec.encodeU64⟩,
   ⟨"maxHandoverRestarts", fun x => x.maxHandoverRestarts.elim Json.null Codec.encodeU64⟩]
  (fun j => do return ⟨← j.getObjValAs? (Option Bool) "enabled", ← Codec.optional Codec.u64 (← j.getObjVal? "checkIntervalSeconds"),
    ← Codec.optional Codec.u64 (← j.getObjVal? "stallThresholdSeconds"), ← Codec.optional Codec.u64 (← j.getObjVal? "nudgeGraceSeconds"),
    ← Codec.optional Codec.u64 (← j.getObjVal? "maxNudges"), ← Codec.optional Codec.u64 (← j.getObjVal? "maxHandoverRestarts")⟩)
def decodeNode (j : Json) : Except String NodeKind := do
  match (← fromJson? j : String) with
  | "agent" => pure .agent | "command" => pure .command | "container" => pure .container
  | "plugin" => pure .plugin | "projection" => pure .projection | "sleep" => pure .sleep
  | _ => throw "unknown node kind"
def decodeAuth (j : Json) : Except String PluginAuthResult := do
  match (← fromJson? j : String) with
  | "builtinCatalog" => pure .builtinCatalog | "uniqueEnabledManifest" => pure .uniqueEnabledManifest
  | "rejectedMissing" => pure .rejectedMissing | "rejectedDisabled" => pure .rejectedDisabled
  | "rejectedAmbiguous" => pure .rejectedAmbiguous | "rejectedIntegrityMismatch" => pure .rejectedIntegrityMismatch
  | "rejectedExcludedKaibaOrApple" => pure .rejectedExcludedKaibaOrApple | _ => throw "unknown plugin authorization"
def decodeStep (j : Json) : Except String MaterializedStep := do
  Codec.object ["stepId", "nodeKind", "hasSandbox", "hasContainer", "hasRemotePlacement", "pluginAuth", "resolvedStall", "transitions"] j
  return ⟨← j.getObjValAs? String "stepId", ← decodeNode (← j.getObjVal? "nodeKind"),
    ← j.getObjValAs? Bool "hasSandbox", ← j.getObjValAs? Bool "hasContainer",
    ← j.getObjValAs? Bool "hasRemotePlacement", ← decodeAuth (← j.getObjVal? "pluginAuth"),
    ← resolvedCodec.decode (← j.getObjVal? "resolvedStall"), ← Codec.list transitionCodec.decode (← j.getObjVal? "transitions")⟩
def decodeWorkflow (j : Json) : Except String MaterializedWorkflow := do
  Codec.object ["entryStepId", "steps"] j
  return ⟨← j.getObjValAs? String "entryStepId", ← Codec.list decodeStep (← j.getObjVal? "steps")⟩
end Oracle.Groups.Core.WorkflowValidate
