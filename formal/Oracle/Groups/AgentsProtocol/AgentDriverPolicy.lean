import Oracle.Entry
import Oracle.Groups.AgentsProtocol.Codecs.AgentDriverPolicy

namespace Oracle.Groups.AgentsProtocol.AgentDriverPolicy
open Lean Oracle NokoSpec.Agents.AgentDriverPolicy
private def obj := Json.mkObj
private def variant (kind : String) : Json := obj [("kind", toJson kind), ("fields", obj [])]
private def dispatchHandler (j : Json) : Except String Json := do
  Codec.object ["x"] j
  let v ← vendorCodec.decode (← j.getObjVal? "x")
  return driverTargetCodec.encode (dispatch v)
private def isCLIHandler (j : Json) : Except String Json := do
  Codec.object ["x"] j
  let v ← vendorCodec.decode (← j.getObjVal? "x")
  return toJson (isCLI v)
private def supportsMCPHandler (j : Json) : Except String Json := do
  Codec.object ["x"] j
  let v ← vendorCodec.decode (← j.getObjVal? "x")
  return toJson (supportsMCP v)
private def supportsModelsHandler (j : Json) : Except String Json := do
  Codec.object ["v"] j
  let v ← vendorCodec.decode (← j.getObjVal? "v")
  return toJson (supportsModels v)
private def supportsUsageHandler (j : Json) : Except String Json := do
  Codec.object ["x"] j
  let v ← vendorCodec.decode (← j.getObjVal? "x")
  return toJson (supportsUsage v)
private def supportsTranscriptionHandler (j : Json) : Except String Json := do
  Codec.object ["x"] j
  let v ← vendorCodec.decode (← j.getObjVal? "x")
  return toJson (supportsTranscription v)
private def supportsPresetHandler (j : Json) : Except String Json := do
  Codec.object ["x", "x_1"] j
  let v ← vendorCodec.decode (← j.getObjVal? "x")
  let p ← toolPolicyPresetCodec.decode (← j.getObjVal? "x_1")
  return toJson (supportsPreset v p)
private def reservedHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return toJson reservedRuntimeEnvVars
private def validateHandler (j : Json) : Except String Json := do
  Codec.object ["apiKeyEnv"] j
  return toJson (validateProvider (← j.getObjValAs? String "apiKeyEnv"))

private def classifyReadinessHandler (j : Json) : Except String Json := do
  Codec.object ["f"] j
  return readinessStatusCodec.encode (classifyReadiness (← readinessFactsCodec.decode (← j.getObjVal? "f")))
private def parseCliClientFlagsHandler (j : Json) : Except String Json := do
  Codec.object ["f"] j
  return cliParseResultCodec.encode (parseCliClientFlags (← cliClientFlagsCodec.decode (← j.getObjVal? "f")))
private def classifyTranscriptionFailureHandler (j : Json) : Except String Json := do
  Codec.object ["i"] j
  return transcriptionFailureKindCodec.encode (classifyTranscriptionFailure (← transcriptionFailureInputCodec.decode (← j.getObjVal? "i")))
private def cursorLaunchHandler (j : Json) : Except String Json := do
  Codec.object ["grant", "request"] j
  let grant ← Codec.optional cursorHostGrantCodec.decode (← j.getObjVal? "grant")
  let request ← cursorWorkerRequestCodec.decode (← j.getObjVal? "request")
  return match cursorLaunch grant request with
    | none => .null
    | some (a, b) => toJson [a, b]
private def readiness (vendor : String) (version available : Bool) : Json :=
  obj [("vendor", variant vendor), ("versionSupported", toJson version), ("available", toJson available)]
private def flags (agent permissions : Bool) : Json :=
  obj [("hasAgent", toJson agent), ("hasPermissions", toJson permissions), ("hasPermissionPolicy", toJson false), ("permissionsBeforeAgent", toJson false)]
private def failure (transport quota rate : Bool) (status : Nat) : Json :=
  obj [("transportError", toJson transport), ("vendorQuota", toJson quota), ("vendorRateLimit", toJson rate), ("httpStatus", Codec.encodeU64 status)]
private def matchesPolicyHandler (j : Json) : Except String Json := do
  Codec.object ["x", "x_1"] j
  return toJson (matchesPolicy (← permissionPolicyCodec.decode (← j.getObjVal? "x")) (← permissionOptionKindCodec.decode (← j.getObjVal? "x_1")))
private def selectPermissionOptionHandler (j : Json) : Except String Json := do
  Codec.object ["policy", "offered"] j
  let policy ← permissionPolicyCodec.decode (← j.getObjVal? "policy")
  let offered ← (← (← j.getObjVal? "offered").getArr?).toList.mapM permissionOptionCodec.decode
  return permissionDecisionCodec.encode (selectPermissionOption policy offered)
private def checkTemplateHandler (j : Json) : Except String Json := do
  Codec.object ["i"] j
  return templateOutcomeCodec.encode (checkTemplate (← templateInputCodec.decode (← j.getObjVal? "i")))
private def openSessionWithEnvHandler (j : Json) : Except String Json := do
  Codec.object ["x"] j
  return sessionStartResultCodec.encode (openSessionWithEnv (← envSupplyCodec.decode (← j.getObjVal? "x")))
private def templateInput (hasRef bad : Bool) : Json :=
  obj [("hasTemplateRef", toJson hasRef), ("trustedBinding", variant "missing"), ("shadowedByUpstream", toJson false), ("hasNulOrOversize", toJson bad), ("injectsNewline", toJson false), ("startsWithTemplateAndDash", toJson false)]
-- The vendor dispatch is identity by constructor; CLI/MCP/usage and transcription
-- support are the explicitly enumerated vendor sets in the policy.
def entries : List OracleEntry := [
  ⟨"Agents.AgentDriverPolicy", "dispatch", ``NokoSpec.Agents.AgentDriverPolicy.dispatch, dispatchHandler, [(obj [("x", variant "codex")], variant "codex"), (obj [("x", variant "openai")], variant "openai"), (obj [("x", variant "kiroAcp")], variant "kiroAcp"), (obj [("x", variant "openCodeAcp")], variant "openCodeAcp"), (obj [("x", variant "piRpc")], variant "piRpc"), (obj [("x", variant "museAcp")], variant "museAcp")]⟩,
  ⟨"Agents.AgentDriverPolicy", "isCLI", ``NokoSpec.Agents.AgentDriverPolicy.isCLI, isCLIHandler, [(obj [("x", variant "codex")], toJson true), (obj [("x", variant "openai")], toJson false), (obj [("x", variant "kiroAcp")], toJson true), (obj [("x", variant "openCodeAcp")], toJson true), (obj [("x", variant "piRpc")], toJson true), (obj [("x", variant "museAcp")], toJson true)]⟩,
  ⟨"Agents.AgentDriverPolicy", "supportsMCP", ``NokoSpec.Agents.AgentDriverPolicy.supportsMCP, supportsMCPHandler, [(obj [("x", variant "codex")], toJson true), (obj [("x", variant "openai")], toJson false)]⟩,
  ⟨"Agents.AgentDriverPolicy", "supportsModels", ``NokoSpec.Agents.AgentDriverPolicy.supportsModels, supportsModelsHandler, [(obj [("v", variant "codex")], toJson false), (obj [("v", variant "openai")], toJson true)]⟩,
  ⟨"Agents.AgentDriverPolicy", "supportsUsage", ``NokoSpec.Agents.AgentDriverPolicy.supportsUsage, supportsUsageHandler, [(obj [("x", variant "codex")], toJson true), (obj [("x", variant "openai")], toJson false), (obj [("x", variant "antigravity")], toJson true), (obj [("x", variant "gemini")], toJson true), (obj [("x", variant "kiroAcp")], toJson true), (obj [("x", variant "museAcp")], toJson true)]⟩,
  ⟨"Agents.AgentDriverPolicy", "supportsTranscription", ``NokoSpec.Agents.AgentDriverPolicy.supportsTranscription, supportsTranscriptionHandler, [(obj [("x", variant "codex")], toJson false), (obj [("x", variant "openai")], toJson true)]⟩,
  -- Supported and available is ready; an absent CLI executable is unavailable.
  ⟨"Agents.AgentDriverPolicy", "classifyReadiness", ``NokoSpec.Agents.AgentDriverPolicy.classifyReadiness, classifyReadinessHandler,
    [(obj [("f", readiness "codex" true true)], variant "ready"),
     (obj [("f", readiness "codex" true false)], obj [("kind", toJson "unavailable"), ("fields", obj [("detail", variant "missingExecutable")])])]⟩,
  -- Only simultaneous permissions and agent flags are rejected.
  ⟨"Agents.AgentDriverPolicy", "parseCliClientFlags", ``NokoSpec.Agents.AgentDriverPolicy.parseCliClientFlags, parseCliClientFlagsHandler,
    [(obj [("f", flags false true)], variant "ok"), (obj [("f", flags true true)], variant "usageError")]⟩,
  -- HTTP 500 is a server error; transport errors take precedence over it.
  ⟨"Agents.AgentDriverPolicy", "classifyTranscriptionFailure", ``NokoSpec.Agents.AgentDriverPolicy.classifyTranscriptionFailure, classifyTranscriptionFailureHandler,
    [(obj [("i", failure false false false 500)], variant "serverError"), (obj [("i", failure true false false 500)], variant "transport")]⟩,
  -- A matching valid grant supplies its executable and directory; no grant denies launch.
  ⟨"Agents.AgentDriverPolicy", "cursorLaunch", ``NokoSpec.Agents.AgentDriverPolicy.cursorLaunch, cursorLaunchHandler,
    [(obj [("grant", obj [("workflow", toJson "w"), ("executable", toJson "exe"), ("workingDirectory", toJson "/tmp"), ("policyValid", toJson true)]), ("request", obj [("workflow", toJson "w"), ("requestValid", toJson true)])], toJson (["exe", "/tmp"] : List String)),
     (obj [("grant", .null), ("request", obj [("workflow", toJson "w"), ("requestValid", toJson true)])], .null)]⟩,
  -- Allow matches allow-once; cancel matches no option.
  ⟨"Agents.AgentDriverPolicy", "matchesPolicy", ``NokoSpec.Agents.AgentDriverPolicy.matchesPolicy, matchesPolicyHandler,
    [(obj [("x", variant "allow"), ("x_1", variant "allowOnce")], toJson true), (obj [("x", variant "cancel"), ("x_1", variant "allowOnce")], toJson false)]⟩,
  -- The first matching option is selected; an empty list cancels.
  ⟨"Agents.AgentDriverPolicy", "selectPermissionOption", ``NokoSpec.Agents.AgentDriverPolicy.selectPermissionOption, selectPermissionOptionHandler,
    [(obj [("policy", variant "allow"), ("offered", toJson [obj [("id", toJson "a"), ("kind", variant "allowOnce")]])], obj [("kind", toJson "selected"), ("fields", obj [("id", toJson "a")])]),
     (obj [("policy", variant "allow"), ("offered", toJson ([] : List Json))], variant "cancelled")]⟩,
  -- No template and no invalid bytes is accepted; a missing referenced binding fails.
  ⟨"Agents.AgentDriverPolicy", "checkTemplate", ``NokoSpec.Agents.AgentDriverPolicy.checkTemplate, checkTemplateHandler,
    [(obj [("i", templateInput false false)], variant "ok"), (obj [("i", templateInput true false)], variant "templateResolutionFailed")]⟩,
  -- An explicitly supplied empty environment is accepted; a missing one is rejected.
  ⟨"Agents.AgentDriverPolicy", "openSessionWithEnv", ``NokoSpec.Agents.AgentDriverPolicy.openSessionWithEnv, openSessionWithEnvHandler,
    [(obj [("x", obj [("kind", toJson "provided"), ("fields", obj [("vars", toJson ([] : List (String × String)))])])], variant "ok"),
     (obj [("x", variant "missing")], variant "envNotProvided")]⟩,
  -- Cursor API accepts no-tools but rejects web search.
  ⟨"Agents.AgentDriverPolicy", "supportsPreset", ``NokoSpec.Agents.AgentDriverPolicy.supportsPreset, supportsPresetHandler,
    [(obj [("x", variant "cursorApi"), ("x_1", variant "noTools")], toJson true),
     (obj [("x", variant "cursorApi"), ("x_1", variant "webSearch")], toJson false)]⟩,
  -- The reserved list explicitly contains NOKO_SESSION_ID; a custom key is absent.
  ⟨"Agents.AgentDriverPolicy", "validateProvider", ``NokoSpec.Agents.AgentDriverPolicy.validateProvider, validateHandler,
    [(obj [("apiKeyEnv", toJson "CUSTOM_KEY")], toJson true),
     (obj [("apiKeyEnv", toJson "NOKO_SESSION_ID")], toJson false)]⟩,
  -- The constant contains six keys per namespace, in the declared order.
  ⟨"Agents.AgentDriverPolicy", "reservedRuntimeEnvVars", ``NokoSpec.Agents.AgentDriverPolicy.reservedRuntimeEnvVars, reservedHandler,
    [(obj [], toJson (["NOKO_AGENT_BACKEND", "NOKO_WORKFLOW_ID", "NOKO_SESSION_ID", "NOKO_STEP_ID", "NOKO_NODE_ID", "NOKO_EXECUTION_INDEX", "RIELA_AGENT_BACKEND", "RIELA_WORKFLOW_ID", "RIELA_SESSION_ID", "RIELA_STEP_ID", "RIELA_NODE_ID", "RIELA_EXECUTION_INDEX", "VEMNA_AGENT_BACKEND", "VEMNA_WORKFLOW_ID", "VEMNA_SESSION_ID", "VEMNA_STEP_ID", "VEMNA_NODE_ID", "VEMNA_EXECUTION_INDEX"] : List String)),
     (obj [], toJson (["NOKO_AGENT_BACKEND", "NOKO_WORKFLOW_ID", "NOKO_SESSION_ID", "NOKO_STEP_ID", "NOKO_NODE_ID", "NOKO_EXECUTION_INDEX", "RIELA_AGENT_BACKEND", "RIELA_WORKFLOW_ID", "RIELA_SESSION_ID", "RIELA_STEP_ID", "RIELA_NODE_ID", "RIELA_EXECUTION_INDEX", "VEMNA_AGENT_BACKEND", "VEMNA_WORKFLOW_ID", "VEMNA_SESSION_ID", "VEMNA_STEP_ID", "VEMNA_NODE_ID", "VEMNA_EXECUTION_INDEX"] : List String))]⟩]
end Oracle.Groups.AgentsProtocol.AgentDriverPolicy
