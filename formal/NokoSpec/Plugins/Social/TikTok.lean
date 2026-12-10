import NokoSpec.Plugins.SocialWebApple.SocialTierPolicy

/-! Models over decoded JSON keys and dates; JSON parsing and calendar conversion
    are performed by the Rust implementation. -/
namespace NokoSpec.Plugins.Social.TikTok
open NokoSpec.Plugins.SocialWebApple.SocialTierPolicy

def allowsHttpRetry (write : Bool) (status attempts : Nat) : Bool :=
  attempts < 3 && !write && (status == 408 || status == 429 || (status >= 500 && status < 600))
def backoff (attempts : Nat) : Option Nat :=
  if attempts == 1 then some 200 else if attempts == 2 then some 400 else none

theorem backoff_bounded_and_monotone :
    backoff 1 = some 200 ∧ backoff 2 = some 400 ∧
    (∀ n d, backoff n = some d → d ≤ 400) ∧
    (∀ a b da db, a ≤ b → backoff a = some da → backoff b = some db → da ≤ db) := by
  refine ⟨rfl, rfl, ?_, ?_⟩
  · intro n d h
    simp only [backoff] at h
    split at h
    · cases h; decide
    · split at h
      · cases h; decide
      · contradiction
  · intro a b da db hab ha hb
    simp only [backoff] at ha hb
    split at ha <;> split at hb <;> simp_all <;> omega

theorem post_never_http_retried (status attempts : Nat) :
    allowsHttpRetry true status attempts = false := by simp [allowsHttpRetry]

/-- Each key group represents one object after decoding JSON escapes. -/
def duplicateKeysValid (syntaxValid : Bool) (objectKeys : List (List String)) : Bool :=
  syntaxValid && objectKeys.all (fun keys => keys.eraseDups.length == keys.length)

theorem duplicate_keys_rejected (valid : Bool) (groups : List (List String)) (keys : List String)
    (hmem : keys ∈ groups) (hdup : keys.eraseDups.length ≠ keys.length) :
    duplicateKeysValid valid groups = false := by
  simp only [duplicateKeysValid, Bool.and_eq_false_iff]
  right
  apply Bool.eq_false_iff.mpr
  intro hall
  have hk := (List.all_eq_true.mp hall) keys hmem
  simp only [beq_iff_eq] at hk
  exact hdup hk

def requiredKeys (isObject : Bool) (keys required : List String) : Bool :=
  isObject && required.all (fun key => keys.contains key)
theorem required_keys_enforced (isObject : Bool) (keys required : List String)
    (h : requiredKeys isObject keys required = true) :
    isObject = true ∧ ∀ key ∈ required, key ∈ keys := by
  simp_all [requiredKeys, Bool.and_eq_true, List.all_eq_true]

def profileAllowed (found capability : Bool) : Bool := found && capability
theorem profile_without_capability_rejected (found : Bool) :
    profileAllowed found false = false := by simp [profileAllowed]

def envelopeAccepted (status : Nat) (code : Option Int) (hasData : Bool) : Bool :=
  status >= 200 && status < 300 && code == some 0 && hasData
theorem envelope_nonzero_code_is_error (status : Nat) (code : Int) (hasData : Bool)
    (h : code ≠ 0) : envelopeAccepted status (some code) hasData = false := by
  simp [envelopeAccepted, h]

theorem transport_timeout_never_retries_write (stage : TikTokStage) :
    tiktokAllowsRetry .write stage .timeout = false :=
  (tiktok_timeout_never_retries_write stage).2

/-- `notDispatched` chooses the last known stage, as in classify_transport. -/
def classifyTransport (transport notDispatched : Bool) (stage lastStage : TikTokStage)
    (cause : TikTokCause) : TikTokClass × Bool :=
  let preDispatchStage := match stage with
    | .noneStage | .dns | .connect | .tls => true
    | _ => false
  let observed := notDispatched && preDispatchStage
  if transport then (classifyTikTok (if observed then lastStage else stage) cause, observed)
  else (.unknownPermanent, false)

theorem transport_nontransport_rejected (stage lastStage : TikTokStage) (cause : TikTokCause)
    (notDispatched : Bool) :
    classifyTransport false notDispatched stage lastStage cause = (.unknownPermanent, false) := rfl

def reportDatesValid (start finish now : Nat) : Bool :=
  start <= finish && finish - start < 31 && finish <= now
theorem report_date_window_valid (start finish now : Nat)
    (h : reportDatesValid start finish now = true) :
    start ≤ finish ∧ finish - start < 31 ∧ finish ≤ now := by
  simpa [reportDatesValid, Bool.and_eq_true, and_assoc] using h

def paginationValid (page pageSize : Nat) : Bool :=
  page >= 1 && page <= 1000000 && pageSize >= 1 && pageSize <= 1000
theorem pagination_bounds (page pageSize : Nat) (h : paginationValid page pageSize = true) :
    1 ≤ page ∧ page ≤ 1000000 ∧ 1 ≤ pageSize ∧ pageSize ≤ 1000 := by
  simpa [paginationValid, Bool.and_eq_true, and_assoc] using h

def operationPath (operation : String) : Option String :=
  match operation with
  | "advertisers.list" => some "oauth2/advertiser/get/"
  | "advertisers.get" => some "advertiser/info/"
  | "campaigns.list" => some "campaign/get/"
  | "adgroups.list" => some "adgroup/get/"
  | "ads.list" => some "ad/get/"
  | "reports.integrated" => some "report/integrated/get/"
  | _ => none

theorem operation_path_from_closed_set (op path : String) (h : operationPath op = some path) :
    path ∈ ["oauth2/advertiser/get/", "advertiser/info/", "campaign/get/", "adgroup/get/", "ad/get/", "report/integrated/get/"] := by
  simp only [operationPath] at h
  split at h <;> simp_all only [Option.some.injEq, reduceCtorEq, List.mem_cons, true_or, or_true]

def writeOperationAllowed (operation : String) : Bool :=
  ["campaigns.status.update", "adgroups.status.update", "ads.status.update"].contains operation
theorem write_ops_exactly_three_status_updates (operation : String) :
    writeOperationAllowed operation = true ↔ operation = "campaigns.status.update" ∨
      operation = "adgroups.status.update" ∨ operation = "ads.status.update" := by
  simp [writeOperationAllowed, or_comm]

/-- The write gate is checked before credentials are resolved or a request is sent. -/
def prepareUpdate (capability : Bool) (operations advertisers : List String)
    (operation advertiser resourceId resourceFamily status : String)
    (confirmStatus : Option String) : Bool :=
  capability && writeOperationAllowed operation && operations.contains operation &&
    advertisers.contains advertiser && resourceFamily == "MANUAL" &&
    (status == "ENABLE" || status == "DISABLE") && resourceId.utf8ByteSize <= 64 &&
    (match resourceId.toList with
     | [] => false
     | c :: _ => c >= '1' && c <= '9') &&
    resourceId.toList.all (fun c => c >= '0' && c <= '9') &&
    confirmStatus == some status && !advertiser.isEmpty

theorem write_requires_capability (operations advertisers : List String)
    (operation advertiser resourceId resourceFamily status : String) (confirmStatus : Option String) :
    prepareUpdate false operations advertisers operation advertiser resourceId resourceFamily status confirmStatus = false := by
  simp [prepareUpdate]

end NokoSpec.Plugins.Social.TikTok
