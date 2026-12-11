import NokoSpec.Plugins.Google.MarketingServicePolicy

/-! Local service operation models. Quota uses signed i64 and accepts -1. -/
namespace NokoSpec.Plugins.Google.ServiceOps
open NokoSpec.Plugins.Google.MarketingServicePolicy

def checkAllowed (flags allowed : List String) : Bool :=
  flags.all allowed.contains

/-- Remove the entire string containing a nonempty token. This also handles
    overlaps between a replacement marker and surrounding text. -/
def scrubText (text token : String) : String :=
  if token != "" && text.contains token then "" else text

theorem token_scrubbed_from_errors (text token : String) (nonempty : token ≠ "") :
    (scrubText text token).contains token = false := by
  by_cases contains : text.contains token = true
  · simp [scrubText, nonempty, contains, String.contains_string_eq_false_iff]
  · have absent : text.contains token = false := by cases h : text.contains token <;> simp_all
    simp [scrubText, absent]

/-- A fresh authenticated plan can be consumed once; a modified digest or
    existing consumed marker rejects it before an update. -/
def billingReplayAllowed (tampered replay : Bool) : Bool := !tampered && !replay

/-- Positive-only requested policy; production has two additional sentinels. -/
def quotaStrictPositiveSpec (value : Int) : Bool :=
  value > 0 && value ≤ 9223372036854775807

def quotaAllowed (value : Int) : Bool :=
  value ≥ -1 && value ≤ 9223372036854775807

theorem quota_value_bounded (value : Int) (h : quotaAllowed value = true) :
    -1 ≤ value ∧ value ≤ 9223372036854775807 := by
  simpa [quotaAllowed] using h
/-- Production reserves -1 and 0 as sentinels, while positive values are bounded. -/
theorem quota_value_bounded_and_positive (value : Int) (h : quotaAllowed value = true) :
    value ≤ 9223372036854775807 ∧ (0 < value ∨ value = -1 ∨ value = 0) := by
  have bounds := quota_value_bounded value h
  omega
#guard quotaAllowed 0 && quotaAllowed (-1)

def classifyApiKeysFailure (status : Nat) (exhausted : Bool) : String :=
  if status == 429 || exhausted then "rateLimited"
  else if 500 ≤ status ∧ status < 600 then "providerError" else "clientError"

theorem api_key_failure_classes_total (status : Nat) (exhausted : Bool) :
    classifyApiKeysFailure status exhausted = "rateLimited" ∨
    classifyApiKeysFailure status exhausted = "providerError" ∨
    classifyApiKeysFailure status exhausted = "clientError" := by
  simp only [classifyApiKeysFailure]
  split <;> simp_all
  split <;> simp_all

def validSegment (s : String) : Bool :=
  !s.isEmpty && s != "." && s != ".." &&
    s.toList.all (fun c => c.isAlphanum && c.toNat < 128 || c == '-' || c == '_' || c == '.')

theorem path_segments_valid (s : String) (h : validSegment s = true) :
    s ≠ "" ∧ s ≠ "." ∧ s ≠ ".." := by
  simp only [validSegment, Bool.and_eq_true, bne_iff_ne] at h
  exact ⟨by simpa using h.1.1.1, h.1.1.2, h.1.2⟩

/-- Selected request builders share the same path-segment and credential checks. -/
def requestSummary (tier project : String) (tokenPresent : Bool) : String :=
  if !tokenPresent || !validSegment project then "invalid"
  else if tier == "read" then "GET https://serviceusage.googleapis.com/v1/projects/" ++ project ++ "/services"
  else if tier == "write" then "POST https://serviceusage.googleapis.com/v1/projects/" ++ project ++ "/services/example:enable"
  else if tier == "remove" then "DELETE https://cloudresourcemanager.googleapis.com/v3/projects/" ++ project
  else if tier == "quota-read" then "GET https://serviceusage.googleapis.com/v1beta1/projects/" ++ project ++ "/services/example/consumerQuotaMetrics/metric/limits/limit/consumerOverrides"
  else if tier == "quota-write" then "POST https://serviceusage.googleapis.com/v1beta1/projects/" ++ project ++ "/services/example/consumerQuotaMetrics/metric/limits/limit/consumerOverrides"
  else if tier == "quota-remove" then "DELETE https://serviceusage.googleapis.com/v1beta1/projects/" ++ project ++ "/services/example/consumerQuotaMetrics/metric/limits/limit/consumerOverrides/override"
  else "invalid"

def iamProjectValid (id : String) : Bool :=
  !id.isEmpty && id.toList.all (fun c => c.isAlphanum && c.toNat < 128 || c == '-')

def inlineFlagValid (name value : String) : Bool :=
  name.startsWith "--" && name != "--" && name != "--no-browser" &&
    !name.toList.contains '=' && !value.isEmpty

inductive CredentialSource | explicit | canonical | legacy | missing deriving DecidableEq, Repr

def selectCredential (explicit canonical legacy revoked : Bool) : CredentialSource :=
  if explicit then .explicit else if canonical then .canonical
  else if legacy && !revoked then .legacy else .missing

def credentialName (e c l r : Bool) : String :=
  match selectCredential e c l r with
  | .explicit => "explicit" | .canonical => "canonical"
  | .legacy => "legacy" | .missing => "missing"

theorem credential_precedence_total (e c l r : Bool) :
    selectCredential e c l r = .explicit ∨ selectCredential e c l r = .canonical ∨
    selectCredential e c l r = .legacy ∨ selectCredential e c l r = .missing := by
  cases e <;> cases c <;> cases l <;> cases r <;> decide

theorem consumed_plan_not_reusable (now : Nat) (plan : BillingPlan) (store : BillingStore)
    (digest : plan.expectedDigest = plan.actualDigest) (sig : plan.signatureValid = true)
    (expiry : now < plan.expiresAt) (fingerprint : plan.expectedFingerprint = plan.liveFingerprint)
    (consumed : (NokoSpec.Common.Rel.Table.lookup plan.planId store).isSome = true) :
    applyBillingPlan now plan store = .error .alreadyConsumed := by
  simp [applyBillingPlan, digest, sig, Nat.not_le_of_gt expiry, fingerprint, consumed]

theorem tampered_plan_rejected (now : Nat) (plan : BillingPlan) (store : BillingStore)
    (h : plan.expectedDigest ≠ plan.actualDigest) :
    applyBillingPlan now plan store = .error .invalidDigest := by
  simp [applyBillingPlan, h]

theorem billing_plan_applied_at_most_once (now now' : Nat) (plan : BillingPlan)
    (store store' : BillingStore) (h : applyBillingPlan now plan store = .ok (store', ()))
    (digest : plan.expectedDigest = plan.actualDigest) (sig : plan.signatureValid = true)
    (expiry : now' < plan.expiresAt) (fingerprint : plan.expectedFingerprint = plan.liveFingerprint) :
    applyBillingPlan now' plan store' = .error .alreadyConsumed :=
  applyBillingPlan_replay_rejected now now' plan store store' h digest sig expiry fingerprint

/-- Provider operation names are relative paths, not provider URLs. The actual
    CLI requires an `operations` component, not a project-specific prefix. -/
def operationSegment (s : String) : Bool :=
  !s.isEmpty && s != "." && s != ".." &&
    s.toList.all (fun c => c.isAlphanum && c.toNat < 128 || c == '-' || c == '_' || c == '.' || c == '~')

def validOperationName (name : String) : Bool :=
  let parts := name.splitOn "/"
  parts.contains "operations" && parts.all operationSegment

/-- Production requires operation names to belong to the request project. -/
def operationNameBoundToProject (project name : String) : Bool :=
  validOperationName name && name.startsWith ("projects/" ++ project ++ "/")

#guard operationNameBoundToProject "alpha" "projects/alpha/operations/one"
#guard !(operationNameBoundToProject "alpha" "projects/beta/operations/one")

/-- Here `prefix` refers to the required `operations` path component, not a
    binding to the request project; see `operationNameBoundToProject`. -/
theorem operation_name_charset_and_prefix (name : String)
    (h : validOperationName name = true) :
    (name.splitOn "/").contains "operations" = true ∧
    ∀ segment ∈ name.splitOn "/", segment ≠ "" ∧ segment ≠ "." ∧ segment ≠ ".." := by
  have parts : (name.splitOn "/").contains "operations" = true ∧
      (name.splitOn "/").all operationSegment = true := by
    simpa [validOperationName] using h
  refine ⟨parts.1, ?_⟩
  intro segment member
  have valid := (List.all_eq_true.mp parts.2) segment member
  simp only [operationSegment, Bool.and_eq_true, bne_iff_ne] at valid
  exact ⟨by simpa using valid.1.1.1, valid.1.1.2, valid.1.2⟩

/-- Client-facing outcome after a mutation has committed but polling fails. -/
inductive MutationOutcome | succeeded | rejected | outcomeUnknown deriving DecidableEq, Repr

def pollingOutcome (committed pollSucceeded : Bool) : MutationOutcome :=
  if pollSucceeded then .succeeded else if committed then .outcomeUnknown else .rejected

theorem committed_post_failure_reports_outcome_unknown :
    pollingOutcome true false = .outcomeUnknown := rfl

theorem poll_deadline_reached (deadline : Nat) : canPoll deadline deadline = false := by
  simp [canPoll]

theorem writer_rejects_billing : serviceAllows .writer .billingAdminOp = false := rfl
end NokoSpec.Plugins.Google.ServiceOps
