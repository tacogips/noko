import Oracle.Groups.Core.Codecs.WorkflowValidate
namespace Oracle.Groups.Core.WorkflowValidate
open Lean Oracle NokoSpec.Core.WorkflowValidate
private def obj := Json.mkObj
private def targetHandler (j : Json) : Except String Json := do
  Codec.object ["ids", "target"] j
  let ids ← j.getObjValAs? (List String) "ids"
  let target ← j.getObjValAs? (Option String) "target"
  return toJson (targetExists ids target)
private def transitionHandler (j : Json) : Except String Json := do
  Codec.object ["ids", "t"] j
  let ids ← j.getObjValAs? (List String) "ids"
  let t ← transitionCodec.decode (← j.getObjVal? "t")
  return toJson (transitionValid ids t)
private def defaultsHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return resolvedCodec.encode builtInDefaults
private def defaultJson := obj [("enabled", toJson false), ("checkIntervalSeconds", toJson "30"),
  ("stallThresholdSeconds", toJson "180"), ("nudgeGraceSeconds", toJson "90"),
  ("maxNudges", toJson "2"), ("maxHandoverRestarts", toJson "2")]
private def overlayHandler (j : Json) : Except String Json := do
  Codec.object ["p", "base"] j
  let p ← partialCodec.decode (← j.getObjVal? "p")
  let base ← resolvedCodec.decode (← j.getObjVal? "base")
  return resolvedCodec.encode (overlay p base)
private def resolveHandler (j : Json) : Except String Json := do
  Codec.object ["runReq", "step", "node", "defaults"] j
  let r ← partialCodec.decode (← j.getObjVal? "runReq")
  let s ← partialCodec.decode (← j.getObjVal? "step")
  let n ← partialCodec.decode (← j.getObjVal? "node")
  let d ← partialCodec.decode (← j.getObjVal? "defaults")
  return resolvedCodec.encode (resolveStallPolicy r s n d)
private def partialJson (interval : Json) := obj [("enabled", .null), ("checkIntervalSeconds", interval),
  ("stallThresholdSeconds", .null), ("nudgeGraceSeconds", .null), ("maxNudges", .null), ("maxHandoverRestarts", .null)]
private def resolved (interval : String) := obj [("enabled", toJson false), ("checkIntervalSeconds", toJson interval),
  ("stallThresholdSeconds", toJson "180"), ("nudgeGraceSeconds", toJson "90"),
  ("maxNudges", toJson "2"), ("maxHandoverRestarts", toJson "2")]
private def stepHandler (j : Json) : Except String Json := do
  Codec.object ["ids", "s"] j
  let ids ← j.getObjValAs? (List String) "ids"
  let step ← decodeStep (← j.getObjVal? "s")
  return toJson (stepValid ids step)
private def workflowHandler (j : Json) : Except String Json := do
  Codec.object ["wf"] j
  let wf ← decodeWorkflow (← j.getObjVal? "wf")
  return toJson (validateWorkflow wf)
private def stepJson (kind : String) (sandbox container : Bool) := obj [("stepId", toJson "a"),
  ("nodeKind", toJson kind), ("hasSandbox", toJson sandbox), ("hasContainer", toJson container),
  ("hasRemotePlacement", toJson false), ("pluginAuth", toJson "builtinCatalog"),
  ("resolvedStall", defaultJson), ("transitions", toJson ([] : List Json))]
private def transition (a b c : Json) := obj [("toStepId", a), ("resumeStepId", b), ("joinStepId", c)]
-- Missing optional targets are valid; a present target must occur in the id list.
-- A transition is valid only when all three independently satisfy that rule.
def entries : List OracleEntry := [
  -- An agent with no transitions passes; a plugin with both execution environments conflicts.
  ⟨"Core.WorkflowValidate", "stepValid", ``NokoSpec.Core.WorkflowValidate.stepValid, stepHandler,
    [(obj [("ids", toJson (["a"] : List String)), ("s", stepJson "agent" false false)], toJson true),
     (obj [("ids", toJson (["a"] : List String)), ("s", stepJson "plugin" true true)], toJson false)]⟩,
  -- A single valid entry step passes; an empty workflow has no entry.
  ⟨"Core.WorkflowValidate", "validateWorkflow", ``NokoSpec.Core.WorkflowValidate.validateWorkflow, workflowHandler,
    [(obj [("wf", obj [("entryStepId", toJson "a"), ("steps", toJson [stepJson "agent" false false])])], toJson true),
     (obj [("wf", obj [("entryStepId", toJson "a"), ("steps", toJson ([] : List Json))])], toJson false)]⟩,
  -- Overlay replaces present fields, retaining the base for missing fields.
  ⟨"Core.WorkflowValidate", "overlay", ``NokoSpec.Core.WorkflowValidate.overlay, overlayHandler,
    [(obj [("p", partialJson (toJson "10")), ("base", defaultJson)], resolved "10"),
     (obj [("p", partialJson .null), ("base", defaultJson)], defaultJson)]⟩,
  -- Run-request fields win over step fields; with no overrides the defaults remain.
  ⟨"Core.WorkflowValidate", "resolveStallPolicy", ``NokoSpec.Core.WorkflowValidate.resolveStallPolicy, resolveHandler,
    [(obj [("runReq", partialJson (toJson "10")), ("step", partialJson (toJson "20")), ("node", partialJson .null), ("defaults", partialJson .null)], resolved "10"),
     (obj [("runReq", partialJson .null), ("step", partialJson .null), ("node", partialJson .null), ("defaults", partialJson .null)], defaultJson)]⟩,
  -- The specified built-in policy is disabled with intervals 30/180/90 and both caps 2.
  -- A nullary value has only one possible input; the required examples coincide.
  ⟨"Core.WorkflowValidate", "builtInDefaults", ``NokoSpec.Core.WorkflowValidate.builtInDefaults, defaultsHandler,
    [(obj [], defaultJson), (obj [], defaultJson)]⟩,
  ⟨"Core.WorkflowValidate", "targetExists", ``NokoSpec.Core.WorkflowValidate.targetExists, targetHandler,
    [(obj [("ids", toJson (["a"] : List String)), ("target", toJson "a")], toJson true),
     (obj [("ids", toJson ([] : List String)), ("target", toJson "a")], toJson false)]⟩,
  ⟨"Core.WorkflowValidate", "transitionValid", ``NokoSpec.Core.WorkflowValidate.transitionValid, transitionHandler,
    [(obj [("ids", toJson (["a"] : List String)), ("t", transition (toJson "a") .null .null)], toJson true),
     (obj [("ids", toJson ([] : List String)), ("t", transition .null .null (toJson "a"))], toJson false)]⟩]
end Oracle.Groups.Core.WorkflowValidate
