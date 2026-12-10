import NokoSpec.Plugins.SocialWebApple.SocialTierPolicy

/-! Projections of Meta Marketing policy checks. URL parsing, JSON parsing and
    digest calculation are performed by Rust; these models describe decisions
    over their validated projections. -/
namespace NokoSpec.Plugins.Social.MetaPolicy

def retryableStatus (status : Nat) : Bool := status == 429 || (status >= 500 && status <= 599)

theorem retry_only_on_retryable_status (s : Nat) :
    retryableStatus s = true ↔ s = 429 ∨ (500 ≤ s ∧ s ≤ 599) := by
  simp [retryableStatus, Bool.or_eq_true, Bool.and_eq_true]

def verifyPeer (localUid expected actual : Nat) : Bool := localUid != expected && actual == expected

theorem peer_uid_mismatch_rejected (localUid expected actual : Nat) (h : actual ≠ expected) :
    verifyPeer localUid expected actual = false := by simp [verifyPeer, h]

def frameAllowed (size : Nat) : Bool := size >= 1 && size <= 8192

theorem frame_size_bounded (size : Nat) (h : frameAllowed size = true) :
    1 ≤ size ∧ size ≤ 8192 := by simpa [frameAllowed, Bool.and_eq_true] using h

def planValid (schema : Nat) (account operation confirmation : String)
    (created now : Nat) (digestMatches : Bool) : Bool :=
  schema == 5 && account != "" && operation != "" && account == confirmation &&
  created <= now && now - created <= 900 && digestMatches

theorem plan_expired_or_tampered_rejected (schema : Nat) (account operation confirmation : String)
    (created now : Nat) (digestMatches : Bool)
    (h : now - created > 900 ∨ digestMatches = false) :
    planValid schema account operation confirmation created now digestMatches = false := by
  rcases h with h | h <;> simp_all [planValid, Nat.not_le_of_gt]

theorem plan_requires_confirmation (schema : Nat) (account operation confirmation : String)
    (created now : Nat) (digestMatches : Bool) (h : account ≠ confirmation) :
    planValid schema account operation confirmation created now digestMatches = false := by
  simp [planValid, h]

def adsId (id : String) : Bool := !id.isEmpty && id.toList.all (fun c => c >= '0' && c <= '9')
def typedDelete (id confirmation : String) : Bool := adsId id && id == confirmation

theorem typed_delete_requires_exact_id (id confirmation : String)
    (h : typedDelete id confirmation = true) : id = confirmation := by
  simp_all [typedDelete, Bool.and_eq_true]

theorem ads_path_numeric_ids_only (id : String) (h : adsId id = true) :
    id.toList.all (fun c => c >= '0' && c <= '9') = true := by
  simp_all [adsId, Bool.and_eq_true]

def accountMatchesPath (account firstSegment : String) : Bool :=
  account.startsWith "act_" && adsId (String.ofList (account.toList.drop 4)) && firstSegment == account

theorem writer_account_must_match_path (account firstSegment : String)
    (h : accountMatchesPath account firstSegment = true) : firstSegment = account := by
  simp_all [accountMatchesPath, Bool.and_eq_true]

structure CursorProjection where
  https : Bool
  hostMatches : Bool
  noPort : Bool
  noUserInfo : Bool
  noFragment : Bool
  versionMatches : Bool

def cursorAllowed (c : CursorProjection) : Bool :=
  c.https && c.hostMatches && c.noPort && c.noUserInfo && c.noFragment && c.versionMatches

theorem cursor_origin_and_version_pinned (c : CursorProjection) (h : cursorAllowed c = true) :
    c.https = true ∧ c.hostMatches = true ∧ c.noPort = true ∧
    c.noUserInfo = true ∧ c.noFragment = true ∧ c.versionMatches = true := by
  simpa [cursorAllowed, Bool.and_eq_true, and_assoc] using h

structure Budget where
  pages : Nat
  items : Nat
  bytes : Nat
  maxPages : Nat
  maxItems : Nat
  maxBytes : Nat

def consume (b : Budget) (items bytes : Nat) : Option Budget :=
  if b.pages + 1 ≤ b.maxPages ∧ b.items + items ≤ b.maxItems ∧ b.bytes + bytes ≤ b.maxBytes then
    some { b with pages := b.pages + 1, items := b.items + items, bytes := b.bytes + bytes }
  else none

theorem budget_never_exceeds (b result : Budget) (items bytes : Nat)
    (h : consume b items bytes = some result) :
    result.pages ≤ result.maxPages ∧ result.items ≤ result.maxItems ∧ result.bytes ≤ result.maxBytes := by
  simp only [consume] at h
  split at h
  next hc => cases h; exact hc
  next => contradiction

theorem direct_apply_denied (flag : Bool) :
    NokoSpec.Plugins.SocialWebApple.SocialTierPolicy.applyDirectF2 flag = .policyDenied := rfl


/-- Query names are checked after form decoding, with ASCII case-insensitive
    reserved-name matching. Duplicate detection remains case-sensitive. -/
def reservedNames : List String :=
  ["access_token", "appsecret_proof", "client_secret", "apikey", "code",
   "signed_request", "input_token", "method"]

def queryNameAllowed (name : String) (existing : List String) : Bool :=
  !name.isEmpty && name.toList.all (fun c =>
    (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') ||
    (c >= 'A' && c <= 'Z') || c == '_') &&
  !reservedNames.contains name.toLower && !existing.contains name

theorem reserved_query_names_rejected (name : String) (existing : List String)
    (h : reservedNames.contains name.toLower = true) :
    queryNameAllowed name existing = false := by
  simp at h
  simp [queryNameAllowed, h]

/-- IDs are listed in catalog order; methods are fixed by tier. -/
def catalogOps (tier : String) : List String :=
  if tier == "reader" then
    ["meta.ads.ad-accounts.list", "meta.ads.ad-accounts.get", "meta.ads.campaigns.list",
     "meta.ads.campaigns.get", "meta.ads.ad-sets.list", "meta.ads.ad-sets.get",
     "meta.ads.ads.list", "meta.ads.ads.get", "meta.ads.ad-creatives.list",
     "meta.ads.ad-creatives.get", "meta.ads.insights.read", "meta.graph.get"]
  else if tier == "writer" then
    ["meta.ads.campaign.create", "meta.ads.campaign.update", "meta.ads.adset.create",
     "meta.ads.adset.update", "meta.ads.ad.create", "meta.ads.ad.update",
     "meta.ads.adcreative.create", "meta.ads.adcreative.update", "meta.generic.write"]
  else if tier == "deleter" then
    ["meta.ads.campaign.delete", "meta.ads.adset.delete", "meta.ads.ad.delete",
     "meta.ads.adcreative.delete", "meta.generic.delete"]
  else []

def catalogMethod (tier : String) : Option String :=
  if tier == "reader" then some "GET" else if tier == "writer" then some "POST"
  else if tier == "deleter" then some "DELETE" else none

theorem catalog_tiers_disjoint_and_deleter_only_delete :
    (∀ id ∈ catalogOps "reader", id ∉ catalogOps "writer" ∧ id ∉ catalogOps "deleter") ∧
    (∀ id ∈ catalogOps "writer", id ∉ catalogOps "deleter") ∧
    catalogMethod "deleter" = some "DELETE" := by decide


inductive ReadStage where
  | dns | connect | tls | requestWriting | responseReading | other
  deriving DecidableEq, BEq
inductive ReadCause where
  | timeout | offline | connectionRefused | reset | other
  deriving DecidableEq, BEq

/-- Retry decision for a single transport error in the source chain. -/
def retryable (stage : ReadStage) (cause : ReadCause) : Bool :=
  cause == .timeout || cause == .offline ||
    (stage == .connect && cause == .connectionRefused) ||
    ((stage == .requestWriting || stage == .responseReading) && cause == .reset)

/-- A non-transport failure is never retried; a transport failure retries when
    at least one I/O error in the source chain satisfies the read policy. -/
def retryableError (isTransport : Bool) (stage : ReadStage) (causes : List ReadCause) : Bool :=
  isTransport && causes.any (retryable stage)

theorem non_transport_not_retryable (stage : ReadStage) (causes : List ReadCause) :
    retryableError false stage causes = false := rfl

/-- Object-key groups preserve repeated keys that an ordinary JSON map loses.
    The groups contain one list for every object, including nested objects. -/
def validJsonProjection (syntaxValid : Bool) (byteCount : Nat)
    (objectKeys : List (List String)) : Bool :=
  syntaxValid && byteCount <= 4194304 &&
    objectKeys.all (fun keys => keys.eraseDups.length == keys.length)

theorem duplicate_json_key_rejected (syntaxValid : Bool) (byteCount : Nat)
    (objectKeys : List (List String)) (keys : List String)
    (hmem : keys ∈ objectKeys) (hdup : keys.eraseDups.length ≠ keys.length) :
    validJsonProjection syntaxValid byteCount objectKeys = false := by
  simp only [validJsonProjection, Bool.and_eq_false_iff]
  right
  have h : objectKeys.all (fun ks => ks.eraseDups.length == ks.length) = false := by
    apply Bool.eq_false_iff.mpr
    intro hall
    have hk := (List.all_eq_true.mp hall) keys hmem
    simp only [beq_iff_eq] at hk
    exact hdup hk
  exact h

/-- Sensitive field names use ASCII lowercase and remove underscores and
    hyphens before comparison, matching the Meta-specific scrubber. -/
def sensitiveField (name : String) : Bool :=
  let normalized := (name.toLower.replace "_" "").replace "-" ""
  ["accesstoken", "clientsecret", "appsecretproof", "apikey", "code",
   "signedrequest", "inputtoken"].contains normalized

def scrubField (name value : String) : String :=
  if sensitiveField name then "[REDACTED]" else value

theorem sanitize_removes_tokens (name value : String) (h : sensitiveField name = true) :
    scrubField name value = "[REDACTED]" := by simp [scrubField, h]

/-- A parsed top-level object is allowed only when it contains exactly the
    single string field status=PAUSED and the original JSON passed validation. -/
def pausedBodyAllowed (valid : Bool) (fields : List (String × String)) : Bool :=
  valid && fields == [("status", "PAUSED")]

def publicTransportUpload : Bool := false

theorem public_upload_denied : publicTransportUpload = false := rfl

end NokoSpec.Plugins.Social.MetaPolicy
