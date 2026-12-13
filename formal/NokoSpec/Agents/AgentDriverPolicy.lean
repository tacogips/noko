import NokoSpec.Common.AssocMap
import NokoSpec.Common.ListLemmas

namespace NokoSpec.Agents.AgentDriverPolicy

inductive Vendor where
  | claudeCode | codex | cursor | cursorAcp | antigravity | cursorApi | openai | anthropic | gemini | openrouter | kiroAcp | openCodeAcp | piRpc | museAcp
  deriving DecidableEq, Repr
inductive DriverTarget where
  | claudeCode | codex | cursor | cursorAcp | antigravity | cursorApi | openai | anthropic | gemini | openrouter | kiroAcp | openCodeAcp | piRpc | museAcp
  deriving DecidableEq, Repr

def dispatch : Vendor → DriverTarget
  | .claudeCode => .claudeCode | .codex => .codex | .cursor => .cursor
  | .cursorAcp => .cursorAcp | .antigravity => .antigravity | .cursorApi => .cursorApi | .openai => .openai
  | .anthropic => .anthropic | .gemini => .gemini | .openrouter => .openrouter
  | .kiroAcp => .kiroAcp | .openCodeAcp => .openCodeAcp | .piRpc => .piRpc | .museAcp => .museAcp

def isCLI : Vendor → Bool
  | .claudeCode | .codex | .cursor | .cursorAcp | .antigravity | .kiroAcp | .openCodeAcp | .piRpc | .museAcp => true | _ => false
def supportsMCP : Vendor → Bool
  | .claudeCode | .codex => true | _ => false
def supportsModels (v : Vendor) : Bool := !(isCLI v)
def supportsUsage : Vendor → Bool
  | .claudeCode | .codex | .antigravity | .gemini | .kiroAcp | .museAcp => true | _ => false
def supportsTranscription : Vendor → Bool
  | .openai | .gemini | .openrouter => true | _ => false

theorem cursor_acp_is_a_separate_cli_driver :
    dispatch .cursorAcp = .cursorAcp ∧
    dispatch .cursorAcp ≠ dispatch .cursor ∧
    dispatch .cursorAcp ≠ dispatch .cursorApi ∧
    isCLI .cursorAcp = true ∧ supportsMCP .cursorAcp = false ∧
    supportsModels .cursorAcp = false ∧ supportsUsage .cursorAcp = false ∧
    supportsTranscription .cursorAcp = false := by decide

theorem dispatch_total_and_injective (v₁ v₂ : Vendor) : dispatch v₁ = dispatch v₂ → v₁ = v₂ := by
  cases v₁ <;> cases v₂ <;> simp [dispatch]

theorem mcp_implies_cli (v : Vendor) : supportsMCP v = true → isCLI v = true := by
  cases v <;> simp [supportsMCP, isCLI]

structure ReadinessFacts where
  vendor : Vendor
  versionSupported : Bool
  available : Bool
inductive ReadinessDetail where
  | unsupportedVersion | missingExecutable | missingCredential
  deriving DecidableEq, Repr
inductive ReadinessStatus where
  | ready | unavailable (detail : ReadinessDetail)
  deriving DecidableEq, Repr

def classifyReadiness (f : ReadinessFacts) : ReadinessStatus :=
  if !f.versionSupported then .unavailable .unsupportedVersion
  else if !f.available then
    .unavailable (if isCLI f.vendor then .missingExecutable else .missingCredential)
  else .ready

theorem readiness_iff_version_and_resource (f : ReadinessFacts) :
    (classifyReadiness f = .ready ↔ f.versionSupported = true ∧ f.available = true) ∧
    (f.versionSupported = true → f.available = false → isCLI f.vendor = true →
      classifyReadiness f = .unavailable .missingExecutable) ∧
    (f.versionSupported = true → f.available = false → isCLI f.vendor = false →
      classifyReadiness f = .unavailable .missingCredential) := by
  cases f with
  | mk vendor version available =>
    cases version <;> cases available <;> simp [classifyReadiness]

structure CliClientFlags where
  hasAgent : Bool
  hasPermissions : Bool
  hasPermissionPolicy : Bool
  permissionsBeforeAgent : Bool
inductive CliParseResult where
  | ok | usageError
  deriving DecidableEq, Repr
def parseCliClientFlags (f : CliClientFlags) : CliParseResult :=
  if f.hasPermissions && f.hasAgent then .usageError else .ok

theorem permissions_with_agent_rejected (f : CliClientFlags)
    (hp : f.hasPermissions = true) (ha : f.hasAgent = true) :
    parseCliClientFlags f = .usageError := by simp [parseCliClientFlags, hp, ha]

inductive EnvSupply where
  | missing | provided (vars : NokoSpec.Common.AssocMap.Map String String)
inductive SessionStartResult where
  | envNotProvided | ok
  deriving DecidableEq, Repr
def openSessionWithEnv : EnvSupply → SessionStartResult
  | .missing => .envNotProvided | .provided _ => .ok
theorem missing_env_always_rejected :
    openSessionWithEnv .missing = .envNotProvided ∧ openSessionWithEnv (.provided []) = .ok := by
  exact ⟨rfl, rfl⟩

def reservedRuntimeEnvVars : List String :=
  ["NOKO_AGENT_BACKEND", "NOKO_WORKFLOW_ID", "NOKO_SESSION_ID", "NOKO_STEP_ID", "NOKO_NODE_ID", "NOKO_EXECUTION_INDEX",
   "RIELA_AGENT_BACKEND", "RIELA_WORKFLOW_ID", "RIELA_SESSION_ID", "RIELA_STEP_ID", "RIELA_NODE_ID", "RIELA_EXECUTION_INDEX",
   "VEMNA_AGENT_BACKEND", "VEMNA_WORKFLOW_ID", "VEMNA_SESSION_ID", "VEMNA_STEP_ID", "VEMNA_NODE_ID", "VEMNA_EXECUTION_INDEX"]
def validateProvider (apiKeyEnv : String) : Bool := !(reservedRuntimeEnvVars.contains apiKeyEnv)
theorem reserved_env_rejected_in_provider (key : String) (h : key ∈ reservedRuntimeEnvVars) :
    validateProvider key = false := by simp [validateProvider, h]

inductive PermissionPolicy where
  | cancel | allow | reject
  deriving DecidableEq, Repr
inductive PermissionOptionKind where
  | allowOnce | allowAlways | rejectOnce | rejectAlways | other (s : String)
  deriving DecidableEq, Repr
structure PermissionOption where
  id : String
  kind : PermissionOptionKind
inductive PermissionDecision where
  | cancelled | selected (id : String)
  deriving DecidableEq, Repr
def matchesPolicy : PermissionPolicy → PermissionOptionKind → Bool
  | .allow, .allowOnce | .allow, .allowAlways | .reject, .rejectOnce | .reject, .rejectAlways => true
  | _, _ => false
def selectPermissionOption (policy : PermissionPolicy) (offered : List PermissionOption) : PermissionDecision :=
  match offered.find? (fun option => matchesPolicy policy option.kind) with
  | some option => .selected option.id
  | none => .cancelled

theorem permission_policy_only_selects_offered (policy : PermissionPolicy) (offered : List PermissionOption) :
    (∀ id, selectPermissionOption policy offered = .selected id →
      ∃ opt ∈ offered, opt.id = id ∧ matchesPolicy policy opt.kind = true) ∧
    selectPermissionOption .cancel offered = .cancelled := by
  constructor
  · intro id h
    unfold selectPermissionOption at h
    cases hf : offered.find? (fun option => matchesPolicy policy option.kind) with
    | none => simp [hf] at h
    | some opt =>
      have facts := List.find?_some hf
      simp only [hf, PermissionDecision.selected.injEq] at h
      exact ⟨opt, List.mem_of_find?_eq_some hf, h, facts⟩
  · unfold selectPermissionOption
    have h : offered.find? (fun option => matchesPolicy .cancel option.kind) = none := by
      apply List.find?_eq_none.mpr
      intro opt _
      cases opt.kind <;> simp [matchesPolicy]
    simp [h]

inductive ToolPolicyPreset where
  | noTools | webSearch
  deriving DecidableEq, Repr
def supportsPreset : Vendor → ToolPolicyPreset → Bool
  | .claudeCode, _ | .codex, _ | .openai, _ | .anthropic, _ | .gemini, _ => true
  | .cursorApi, .noTools => true
  | _, _ => false
theorem preset_support_sound (p : ToolPolicyPreset) :
    supportsPreset .antigravity p = false ∧ supportsPreset .cursor p = false ∧
    supportsPreset .cursorAcp p = false ∧
    supportsPreset .cursorApi .webSearch = false ∧ supportsPreset .cursorApi .noTools = true := by
  cases p <;> decide

/-- The Cursor ACP worker receives launcher authority from the host, not from
the authored worker input.  The booleans abstract the host's validation of its
grant and the bounded, text-only request. -/
structure CursorHostGrant where
  workflow : String
  executable : String
  workingDirectory : String
  policyValid : Bool

structure CursorWorkerRequest where
  workflow : String
  requestValid : Bool

def cursorLaunch (grant : Option CursorHostGrant) (request : CursorWorkerRequest) :
    Option (String × String) :=
  match grant with
  | none => none
  | some g =>
    if g.workflow == request.workflow && g.policyValid && request.requestValid then
      some (g.executable, g.workingDirectory)
    else none

theorem cursor_missing_grant_denied (request : CursorWorkerRequest) :
    cursorLaunch none request = none := by rfl

theorem cursor_launch_uses_host_configuration (grant : CursorHostGrant)
    (request : CursorWorkerRequest) (executable workingDirectory : String)
    (h : cursorLaunch (some grant) request = some (executable, workingDirectory)) :
    executable = grant.executable ∧ workingDirectory = grant.workingDirectory := by
  simp only [cursorLaunch] at h
  split at h
  · cases h; exact ⟨rfl, rfl⟩
  · contradiction

theorem cursor_wrong_workflow_denied (grant : CursorHostGrant) (request : CursorWorkerRequest)
    (h : grant.workflow ≠ request.workflow) : cursorLaunch (some grant) request = none := by
  simp [cursorLaunch, h]

inductive TemplateBindingState where
  | missing | nullVal | present (val : String)
  deriving DecidableEq, Repr
structure TemplateInput where
  hasTemplateRef : Bool
  trustedBinding : TemplateBindingState
  shadowedByUpstream : Bool
  hasNulOrOversize : Bool
  injectsNewline : Bool
  startsWithTemplateAndDash : Bool
inductive TemplateOutcome where
  | ok | templateResolutionFailed | policyBlocked | invalidInput
  deriving DecidableEq, Repr
def checkTemplate (i : TemplateInput) : TemplateOutcome :=
  if i.hasTemplateRef then
    match i.trustedBinding with
    | .missing | .nullVal => .templateResolutionFailed
    | .present _ =>
      if i.shadowedByUpstream then .policyBlocked
      else if i.hasNulOrOversize then .invalidInput
      else if i.injectsNewline || i.startsWithTemplateAndDash then .policyBlocked
      else .ok
  else if i.hasNulOrOversize then .invalidInput else .ok

theorem template_missing_or_null_rejected (i : TemplateInput) (h : i.hasTemplateRef = true) :
    (i.trustedBinding = .missing ∨ i.trustedBinding = .nullVal →
      checkTemplate i = .templateResolutionFailed) ∧
    (∀ value, i.trustedBinding = .present value → i.shadowedByUpstream = false →
      i.hasNulOrOversize = false → i.injectsNewline = false →
      i.startsWithTemplateAndDash = false → checkTemplate i = .ok) := by
  constructor
  · rintro (hb | hb) <;> simp [checkTemplate, h, hb]
  · intro value hb hs hn hi hd
    simp [checkTemplate, h, hb, hs, hn, hi, hd]

theorem template_injection_blocked (i : TemplateInput) (value : String)
    (hr : i.hasTemplateRef = true) (hb : i.trustedBinding = .present value) :
    (i.shadowedByUpstream = true → checkTemplate i = .policyBlocked) ∧
    (i.shadowedByUpstream = false → i.hasNulOrOversize = false →
      (i.injectsNewline = true ∨ i.startsWithTemplateAndDash = true) →
      checkTemplate i = .policyBlocked) := by
  constructor
  · intro hs; simp [checkTemplate, hr, hb, hs]
  · intro hs hn hi; rcases hi with hi | hi <;> simp [checkTemplate, hr, hb, hs, hn, hi]

structure TranscriptionFailureInput where
  transportError : Bool
  vendorQuota : Bool
  vendorRateLimit : Bool
  httpStatus : Nat
inductive TranscriptionFailureKind where
  | quotaExhausted | rateLimited | serverError | authFailed | invalidRequest | transport | unknown
  deriving DecidableEq, Repr
def classifyTranscriptionFailure (i : TranscriptionFailureInput) : TranscriptionFailureKind :=
  if i.transportError then .transport
  else if i.vendorQuota then .quotaExhausted
  else if i.vendorRateLimit then .rateLimited
  else if i.httpStatus = 401 ∨ i.httpStatus = 403 then .authFailed
  else if i.httpStatus = 429 then .rateLimited
  else if 500 ≤ i.httpStatus ∧ i.httpStatus ≤ 599 then .serverError
  else if 400 ≤ i.httpStatus ∧ i.httpStatus ≤ 499 then .invalidRequest
  else .unknown

theorem transcription_classification_precedence (i : TranscriptionFailureInput) :
    (i.transportError = true → classifyTranscriptionFailure i = .transport) ∧
    (i.transportError = false → i.vendorQuota = true → classifyTranscriptionFailure i = .quotaExhausted) ∧
    (i.transportError = false → i.vendorQuota = false → i.vendorRateLimit = true →
      classifyTranscriptionFailure i = .rateLimited) ∧
    (i.transportError = false → i.vendorQuota = false → i.vendorRateLimit = false →
      (i.httpStatus = 401 ∨ i.httpStatus = 403) → classifyTranscriptionFailure i = .authFailed) ∧
    (i.transportError = false → i.vendorQuota = false → i.vendorRateLimit = false →
      500 ≤ i.httpStatus → i.httpStatus ≤ 599 → classifyTranscriptionFailure i = .serverError) := by
  refine ⟨?_, ?_, ?_, ?_, ?_⟩
  · intro h; simp [classifyTranscriptionFailure, h]
  · intro h q; simp [classifyTranscriptionFailure, h, q]
  · intro h q r; simp [classifyTranscriptionFailure, h, q, r]
  · intro h q r s; simp [classifyTranscriptionFailure, h, q, r, s]
  · intro h q r lo hi
    have h401 : i.httpStatus ≠ 401 := by omega
    have h403 : i.httpStatus ≠ 403 := by omega
    have h429 : i.httpStatus ≠ 429 := by omega
    simp [classifyTranscriptionFailure, h, q, r, h401, h403, h429, lo, hi]

end NokoSpec.Agents.AgentDriverPolicy
