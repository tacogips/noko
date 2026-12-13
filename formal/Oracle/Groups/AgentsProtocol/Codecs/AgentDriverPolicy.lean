import Oracle.Codec
import NokoSpec.Agents.AgentDriverPolicy

namespace Oracle.Groups.AgentsProtocol.AgentDriverPolicy
open Lean Oracle NokoSpec.Agents.AgentDriverPolicy

def vendorCodec : Codec.ObjectCodec Vendor := Codec.variant
  (fun v => match v with
    | .claudeCode => ("claudeCode", Json.mkObj [])
    | .codex => ("codex", Json.mkObj [])
    | .cursor => ("cursor", Json.mkObj [])
    | .cursorAcp => ("cursorAcp", Json.mkObj [])
    | .antigravity => ("antigravity", Json.mkObj [])
    | .cursorApi => ("cursorApi", Json.mkObj [])
    | .openai => ("openai", Json.mkObj [])
    | .anthropic => ("anthropic", Json.mkObj [])
    | .gemini => ("gemini", Json.mkObj [])
    | .openrouter => ("openrouter", Json.mkObj [])
    | .kiroAcp => ("kiroAcp", Json.mkObj [])
    | .openCodeAcp => ("openCodeAcp", Json.mkObj [])
    | .piRpc => ("piRpc", Json.mkObj [])
    | .museAcp => ("museAcp", Json.mkObj [])
  ) [
    ⟨"claudeCode", [], fun _ => pure .claudeCode⟩,
    ⟨"codex", [], fun _ => pure .codex⟩,
    ⟨"cursor", [], fun _ => pure .cursor⟩,
    ⟨"cursorAcp", [], fun _ => pure .cursorAcp⟩,
    ⟨"antigravity", [], fun _ => pure .antigravity⟩,
    ⟨"cursorApi", [], fun _ => pure .cursorApi⟩,
    ⟨"openai", [], fun _ => pure .openai⟩,
    ⟨"anthropic", [], fun _ => pure .anthropic⟩,
    ⟨"gemini", [], fun _ => pure .gemini⟩,
    ⟨"openrouter", [], fun _ => pure .openrouter⟩,
    ⟨"kiroAcp", [], fun _ => pure .kiroAcp⟩,
    ⟨"openCodeAcp", [], fun _ => pure .openCodeAcp⟩,
    ⟨"piRpc", [], fun _ => pure .piRpc⟩,
    ⟨"museAcp", [], fun _ => pure .museAcp⟩]

def driverTargetCodec : Codec.ObjectCodec DriverTarget := Codec.variant
  (fun v => match v with
    | .claudeCode => ("claudeCode", Json.mkObj [])
    | .codex => ("codex", Json.mkObj [])
    | .cursor => ("cursor", Json.mkObj [])
    | .cursorAcp => ("cursorAcp", Json.mkObj [])
    | .antigravity => ("antigravity", Json.mkObj [])
    | .cursorApi => ("cursorApi", Json.mkObj [])
    | .openai => ("openai", Json.mkObj [])
    | .anthropic => ("anthropic", Json.mkObj [])
    | .gemini => ("gemini", Json.mkObj [])
    | .openrouter => ("openrouter", Json.mkObj [])
    | .kiroAcp => ("kiroAcp", Json.mkObj [])
    | .openCodeAcp => ("openCodeAcp", Json.mkObj [])
    | .piRpc => ("piRpc", Json.mkObj [])
    | .museAcp => ("museAcp", Json.mkObj [])
  ) [
    ⟨"claudeCode", [], fun _ => pure .claudeCode⟩,
    ⟨"codex", [], fun _ => pure .codex⟩,
    ⟨"cursor", [], fun _ => pure .cursor⟩,
    ⟨"cursorAcp", [], fun _ => pure .cursorAcp⟩,
    ⟨"antigravity", [], fun _ => pure .antigravity⟩,
    ⟨"cursorApi", [], fun _ => pure .cursorApi⟩,
    ⟨"openai", [], fun _ => pure .openai⟩,
    ⟨"anthropic", [], fun _ => pure .anthropic⟩,
    ⟨"gemini", [], fun _ => pure .gemini⟩,
    ⟨"openrouter", [], fun _ => pure .openrouter⟩,
    ⟨"kiroAcp", [], fun _ => pure .kiroAcp⟩,
    ⟨"openCodeAcp", [], fun _ => pure .openCodeAcp⟩,
    ⟨"piRpc", [], fun _ => pure .piRpc⟩,
    ⟨"museAcp", [], fun _ => pure .museAcp⟩]

def permissionPolicyCodec : Codec.ObjectCodec PermissionPolicy := Codec.variant
  (fun v => match v with
    | .cancel => ("cancel", Json.mkObj [])
    | .allow => ("allow", Json.mkObj [])
    | .reject => ("reject", Json.mkObj [])
  ) [
    ⟨"cancel", [], fun _ => pure .cancel⟩,
    ⟨"allow", [], fun _ => pure .allow⟩,
    ⟨"reject", [], fun _ => pure .reject⟩]

def toolPolicyPresetCodec : Codec.ObjectCodec ToolPolicyPreset := Codec.variant
  (fun v => match v with
    | .noTools => ("noTools", Json.mkObj [])
    | .webSearch => ("webSearch", Json.mkObj [])
  ) [
    ⟨"noTools", [], fun _ => pure .noTools⟩,
    ⟨"webSearch", [], fun _ => pure .webSearch⟩]

def readinessDetailCodec : Codec.ObjectCodec ReadinessDetail := Codec.variant
  (fun v => match v with
    | .unsupportedVersion => ("unsupportedVersion", Json.mkObj [])
    | .missingExecutable => ("missingExecutable", Json.mkObj [])
    | .missingCredential => ("missingCredential", Json.mkObj [])
  ) [
    ⟨"unsupportedVersion", [], fun _ => pure .unsupportedVersion⟩,
    ⟨"missingExecutable", [], fun _ => pure .missingExecutable⟩,
    ⟨"missingCredential", [], fun _ => pure .missingCredential⟩]

def cliParseResultCodec : Codec.ObjectCodec CliParseResult := Codec.variant
  (fun v => match v with
    | .ok => ("ok", Json.mkObj [])
    | .usageError => ("usageError", Json.mkObj [])
  ) [
    ⟨"ok", [], fun _ => pure .ok⟩,
    ⟨"usageError", [], fun _ => pure .usageError⟩]

def sessionStartResultCodec : Codec.ObjectCodec SessionStartResult := Codec.variant
  (fun v => match v with
    | .envNotProvided => ("envNotProvided", Json.mkObj [])
    | .ok => ("ok", Json.mkObj [])
  ) [
    ⟨"envNotProvided", [], fun _ => pure .envNotProvided⟩,
    ⟨"ok", [], fun _ => pure .ok⟩]

def templateOutcomeCodec : Codec.ObjectCodec TemplateOutcome := Codec.variant
  (fun v => match v with
    | .ok => ("ok", Json.mkObj [])
    | .templateResolutionFailed => ("templateResolutionFailed", Json.mkObj [])
    | .policyBlocked => ("policyBlocked", Json.mkObj [])
    | .invalidInput => ("invalidInput", Json.mkObj [])
  ) [
    ⟨"ok", [], fun _ => pure .ok⟩,
    ⟨"templateResolutionFailed", [], fun _ => pure .templateResolutionFailed⟩,
    ⟨"policyBlocked", [], fun _ => pure .policyBlocked⟩,
    ⟨"invalidInput", [], fun _ => pure .invalidInput⟩]

def transcriptionFailureKindCodec : Codec.ObjectCodec TranscriptionFailureKind := Codec.variant
  (fun v => match v with
    | .quotaExhausted => ("quotaExhausted", Json.mkObj [])
    | .rateLimited => ("rateLimited", Json.mkObj [])
    | .serverError => ("serverError", Json.mkObj [])
    | .authFailed => ("authFailed", Json.mkObj [])
    | .invalidRequest => ("invalidRequest", Json.mkObj [])
    | .transport => ("transport", Json.mkObj [])
    | .unknown => ("unknown", Json.mkObj [])
  ) [
    ⟨"quotaExhausted", [], fun _ => pure .quotaExhausted⟩,
    ⟨"rateLimited", [], fun _ => pure .rateLimited⟩,
    ⟨"serverError", [], fun _ => pure .serverError⟩,
    ⟨"authFailed", [], fun _ => pure .authFailed⟩,
    ⟨"invalidRequest", [], fun _ => pure .invalidRequest⟩,
    ⟨"transport", [], fun _ => pure .transport⟩,
    ⟨"unknown", [], fun _ => pure .unknown⟩]

def readinessFactsCodec : Codec.ObjectCodec ReadinessFacts := Codec.struct
  [⟨"vendor", fun v => vendorCodec.encode v.vendor⟩, ⟨"versionSupported", fun v => toJson v.versionSupported⟩, ⟨"available", fun v => toJson v.available⟩]
  (fun j => do
    return ⟨← vendorCodec.decode (← j.getObjVal? "vendor"), ← j.getObjValAs? Bool "versionSupported", ← j.getObjValAs? Bool "available"⟩)

def cliClientFlagsCodec : Codec.ObjectCodec CliClientFlags := Codec.struct
  [⟨"hasAgent", fun v => toJson v.hasAgent⟩, ⟨"hasPermissions", fun v => toJson v.hasPermissions⟩, ⟨"hasPermissionPolicy", fun v => toJson v.hasPermissionPolicy⟩, ⟨"permissionsBeforeAgent", fun v => toJson v.permissionsBeforeAgent⟩]
  (fun j => do
    return ⟨← j.getObjValAs? Bool "hasAgent", ← j.getObjValAs? Bool "hasPermissions", ← j.getObjValAs? Bool "hasPermissionPolicy", ← j.getObjValAs? Bool "permissionsBeforeAgent"⟩)

def cursorHostGrantCodec : Codec.ObjectCodec CursorHostGrant := Codec.struct
  [⟨"workflow", fun v => toJson v.workflow⟩, ⟨"executable", fun v => toJson v.executable⟩, ⟨"workingDirectory", fun v => toJson v.workingDirectory⟩, ⟨"policyValid", fun v => toJson v.policyValid⟩]
  (fun j => do
    return ⟨← j.getObjValAs? String "workflow", ← j.getObjValAs? String "executable", ← j.getObjValAs? String "workingDirectory", ← j.getObjValAs? Bool "policyValid"⟩)

def cursorWorkerRequestCodec : Codec.ObjectCodec CursorWorkerRequest := Codec.struct
  [⟨"workflow", fun v => toJson v.workflow⟩, ⟨"requestValid", fun v => toJson v.requestValid⟩]
  (fun j => do
    return ⟨← j.getObjValAs? String "workflow", ← j.getObjValAs? Bool "requestValid"⟩)

def transcriptionFailureInputCodec : Codec.ObjectCodec TranscriptionFailureInput := Codec.struct
  [⟨"transportError", fun v => toJson v.transportError⟩, ⟨"vendorQuota", fun v => toJson v.vendorQuota⟩, ⟨"vendorRateLimit", fun v => toJson v.vendorRateLimit⟩, ⟨"httpStatus", fun v => Codec.encodeU64 v.httpStatus⟩]
  (fun j => do
    return ⟨← j.getObjValAs? Bool "transportError", ← j.getObjValAs? Bool "vendorQuota", ← j.getObjValAs? Bool "vendorRateLimit", ← Codec.u64 (← j.getObjVal? "httpStatus")⟩)

def readinessStatusCodec : Codec.ObjectCodec ReadinessStatus := Codec.variant
  (fun v => match v with
    | .ready => ("ready", Json.mkObj [])
    | .unavailable d => ("unavailable", Json.mkObj [("detail", readinessDetailCodec.encode d)]))
  [⟨"ready", [], fun _ => pure .ready⟩,
   ⟨"unavailable", ["detail"], fun j => return .unavailable (← readinessDetailCodec.decode (← j.getObjVal? "detail"))⟩]

def permissionOptionKindCodec : Codec.ObjectCodec PermissionOptionKind := Codec.variant
  (fun v => match v with
    | .allowOnce => ("allowOnce", Json.mkObj []) | .allowAlways => ("allowAlways", Json.mkObj [])
    | .rejectOnce => ("rejectOnce", Json.mkObj []) | .rejectAlways => ("rejectAlways", Json.mkObj [])
    | .other x => ("other", Json.mkObj [("s", toJson x)]))
  [⟨"allowOnce", [], fun _ => pure .allowOnce⟩, ⟨"allowAlways", [], fun _ => pure .allowAlways⟩,
   ⟨"rejectOnce", [], fun _ => pure .rejectOnce⟩, ⟨"rejectAlways", [], fun _ => pure .rejectAlways⟩,
   ⟨"other", ["s"], fun j => return .other (← j.getObjValAs? String "s")⟩]
def permissionOptionCodec : Codec.ObjectCodec PermissionOption := Codec.struct
  [⟨"id", fun x => toJson x.id⟩, ⟨"kind", fun x => permissionOptionKindCodec.encode x.kind⟩]
  (fun j => return ⟨← j.getObjValAs? String "id", ← permissionOptionKindCodec.decode (← j.getObjVal? "kind")⟩)
def permissionDecisionCodec : Codec.ObjectCodec PermissionDecision := Codec.variant
  (fun v => match v with
    | .cancelled => ("cancelled", Json.mkObj [])
    | .selected id => ("selected", Json.mkObj [("id", toJson id)]))
  [⟨"cancelled", [], fun _ => pure .cancelled⟩,
   ⟨"selected", ["id"], fun j => return .selected (← j.getObjValAs? String "id")⟩]
def templateBindingStateCodec : Codec.ObjectCodec TemplateBindingState := Codec.variant
  (fun v => match v with
    | .missing => ("missing", Json.mkObj []) | .nullVal => ("nullVal", Json.mkObj [])
    | .present x => ("present", Json.mkObj [("val", toJson x)]))
  [⟨"missing", [], fun _ => pure .missing⟩, ⟨"nullVal", [], fun _ => pure .nullVal⟩,
   ⟨"present", ["val"], fun j => return .present (← j.getObjValAs? String "val")⟩]
def templateInputCodec : Codec.ObjectCodec TemplateInput := Codec.struct
  [⟨"hasTemplateRef", fun x => toJson x.hasTemplateRef⟩, ⟨"trustedBinding", fun x => templateBindingStateCodec.encode x.trustedBinding⟩,
   ⟨"shadowedByUpstream", fun x => toJson x.shadowedByUpstream⟩, ⟨"hasNulOrOversize", fun x => toJson x.hasNulOrOversize⟩,
   ⟨"injectsNewline", fun x => toJson x.injectsNewline⟩, ⟨"startsWithTemplateAndDash", fun x => toJson x.startsWithTemplateAndDash⟩]
  (fun j => return ⟨← j.getObjValAs? Bool "hasTemplateRef", ← templateBindingStateCodec.decode (← j.getObjVal? "trustedBinding"),
    ← j.getObjValAs? Bool "shadowedByUpstream", ← j.getObjValAs? Bool "hasNulOrOversize",
    ← j.getObjValAs? Bool "injectsNewline", ← j.getObjValAs? Bool "startsWithTemplateAndDash"⟩)
def envSupplyCodec : Codec.ObjectCodec EnvSupply := Codec.variant
  (fun v => match v with
    | .missing => ("missing", Json.mkObj [])
    | .provided vars => ("provided", Json.mkObj [("vars", toJson vars)]))
  [⟨"missing", [], fun _ => pure .missing⟩,
   ⟨"provided", ["vars"], fun j => return .provided (← j.getObjValAs? (List (String × String)) "vars")⟩]
end Oracle.Groups.AgentsProtocol.AgentDriverPolicy
