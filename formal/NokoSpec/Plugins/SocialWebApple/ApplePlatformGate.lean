import NokoSpec.Common.WriteRetry
namespace NokoSpec.Plugins.SocialWebApple.ApplePlatformGate
inductive TargetOS where | macos | linux | other deriving DecidableEq, Repr
inductive AppleRole where | full | reader deriving DecidableEq, Repr
inductive AppleCapabilityKind where | eventKit | notifications | accessibility | phoneAudio | liveNotesMail | pureSchemaValidation deriving DecidableEq, Repr
inductive GateResult where | allowed | platformUnavailable deriving DecidableEq, Repr
def evaluatePlatformGate (os : TargetOS) (cap : AppleCapabilityKind) : GateResult :=
  if cap == .pureSchemaValidation || os == .macos then .allowed else .platformUnavailable
inductive ManifestError where | excludedByD16 deriving DecidableEq, Repr
def isAppleWorkflowId (id : String) : Bool := id.startsWith "noko/apple-" || id.startsWith "riela/apple-gateway-"
def validateWorkflowPluginManifest (pluginId : String) : Except ManifestError Unit :=
  if pluginId == "apple" then .error .excludedByD16 else .ok ()
def resolveWorkflowPluginId (id : String) : Except ManifestError String :=
  if isAppleWorkflowId id then .error .excludedByD16 else .ok id
inductive AppleOpKind where | query | mutation | hiddenPhoneAudio deriving DecidableEq, Repr
def authorizeAppleOp (role : AppleRole) (op : AppleOpKind) : Bool := role == .full || op == .query
structure AppleWriteFailure where
  definitelyNotDispatched : Bool
  transient : Bool
structure AppleWriteState where
  retries : Nat
  maxRetries : Nat
  deadlineExceeded : Bool
inductive AppleWriteDecision where | retry | stopFailed | stopUnknown deriving DecidableEq, Repr
def decideAppleWriteRetry (f : AppleWriteFailure) (st : AppleWriteState) : AppleWriteDecision :=
  if !f.definitelyNotDispatched then .stopUnknown
  else if f.transient && st.retries < st.maxRetries && !st.deadlineExceeded then .retry
  else .stopFailed
def appleRetryDelay (initial attempt : Nat) : Nat := min (initial * 2 ^ min attempt 5) 60
theorem apple_plugin_manifest_always_rejected_d16 :
    validateWorkflowPluginManifest "apple" = .error .excludedByD16 := by rfl
theorem apple_workflow_ids_always_rejected_d16 (suffix : String) :
    resolveWorkflowPluginId ("noko/apple-" ++ suffix) = .error .excludedByD16 ∧
    resolveWorkflowPluginId ("riela/apple-gateway-" ++ suffix) = .error .excludedByD16 := by
  simp [resolveWorkflowPluginId, isAppleWorkflowId]
theorem non_macos_native_capabilities_unavailable :
    (∀ os cap, os ≠ .macos → cap ≠ .pureSchemaValidation →
      evaluatePlatformGate os cap = .platformUnavailable) ∧
    (∀ os, evaluatePlatformGate os .pureSchemaValidation = .allowed) := by
  constructor
  · intro os cap hos hcap
    cases os <;> cases cap <;> simp_all [evaluatePlatformGate]
  · intro os
    cases os <;> decide
theorem apple_reader_forbids_mutations_and_phone_audio :
    authorizeAppleOp .reader .mutation = false ∧
    authorizeAppleOp .reader .hiddenPhoneAudio = false := by decide
theorem apple_write_retry_requires_transport_proof (f : AppleWriteFailure) (st : AppleWriteState)
    (h : decideAppleWriteRetry f st = .retry) :
    f.definitelyNotDispatched = true ∧ f.transient = true ∧
    st.retries < st.maxRetries ∧ st.deadlineExceeded = false := by
  simp only [decideAppleWriteRetry] at h
  split at h <;> simp_all
theorem apple_unproven_failure_never_retries_and_marks_unknown (f : AppleWriteFailure)
    (st : AppleWriteState) (h : f.definitelyNotDispatched = false) :
    decideAppleWriteRetry f st = .stopUnknown ∧ decideAppleWriteRetry f st ≠ .retry := by
  simp [decideAppleWriteRetry, h]
theorem apple_retry_delay_bounded (initial attempt : Nat) : appleRetryDelay initial attempt ≤ 60 := by
  exact Nat.min_le_right _ _
#guard evaluatePlatformGate .linux .eventKit == .platformUnavailable
#guard (match resolveWorkflowPluginId "noko/apple-notes" with | .error .excludedByD16 => true | _ => false)
#guard appleRetryDelay 10 8 == 60
end NokoSpec.Plugins.SocialWebApple.ApplePlatformGate
