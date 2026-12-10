import NokoSpec.Plugins.Productivity.OcrYoutubePolicy

namespace NokoSpec.Plugins.Productivity.YoutubeOps
open NokoSpec.Plugins.Productivity.OcrYoutubePolicy

/-- The intended URL-safe ASCII identifier alphabet. Production currently
    accepts a broader set; that difference must be replayed as a divergence. -/
private def videoIdCharAllowed (c : Char) : Bool :=
  (c.isAlphanum && c.toNat < 128) || c == '_' || c == '-'

def validVideoIds (ids : List String) : Bool :=
  !ids.isEmpty && ids.length ≤ 50 &&
    ids.all (fun id => !id.isEmpty && id.toList.all videoIdCharAllowed)

private def validReadOptions : List String → Bool
  | [] => true
  | key :: value :: rest => key.startsWith "--" && key != "--" && !value.startsWith "--" && validReadOptions rest
  | _ => false

def parseReadArgs (args : List String) : Option String :=
  match args with
  | [] => none
  | resource :: options =>
    if validReadOptions options then
      match resource with
      | "list" => some "subscriptions"
      | "videos" => some "videos"
      | "channels" => some "channels"
      | "playlist-items" => some "playlistItems"
      | "captions" => some "captions"
      | _ => none
    else none

/-- Four concurrent callers share a successful fresh refresh; a failed refresh
    is not cached, and a result within the expiry margin is refreshed again. -/
def concurrentRefreshCount (now expiry : Nat) (fail : Bool) : Nat :=
  if !fail && expiry > min (now + 60) (2^64 - 1) then 1 else 4

def collectEnvAllowed (key : String) : Bool :=
  key == "YOUTUBE_GATEWAY_ACCESS_TOKEN" || key == "YOUTUBE_GATEWAY_TOKEN_STORE_JSON"

def collectPayloadAllowed (size : Nat) : Bool := size ≤ 8 * 1024 * 1024

def checkRequestLimit (requests max : Nat) : Option Nat :=
  if requests ≥ max then none else some (requests + 1)

def permitsWrite (forceSsl : Bool) : Bool := forceSsl

def authorizationAllowed (clientId scheme host : String) (hasUserinfo : Bool) : Bool :=
  !clientId.isEmpty && scheme == "http" && (host == "127.0.0.1" || host == "[::1]") && !hasUserinfo

def authorizationMatchesMethod (clientId scheme host : String) (hasUserinfo : Bool) (method : String) : Bool :=
  authorizationAllowed clientId scheme host hasUserinfo && method == "S256"

def refreshNeeded (now : Nat) (expiresAt : Option Nat) : Bool :=
  match expiresAt with
  | none => true
  | some expiry => expiry ≤ min (now + 60) (2^64 - 1)

def referencesAllowed (videos channels : Nat) : Bool := videos ≤ 500 && channels ≤ 500

def requestBudgetAllowed (requests : Nat) : Bool := 1 ≤ requests && requests ≤ 1000

/-- Admission for synthetic unparseable video references, which require no
    network requests. The payload size includes JSON whitespace padding. -/
def collectAdmission (videos requests size : Nat) : String :=
  if !collectPayloadAllowed size then "invalid"
  else if !referencesAllowed videos 0 then "limit"
  else if !requestBudgetAllowed requests || videos == 0 then "invalid"
  else "accepted"

theorem collect_admission_respects_limits (videos requests size : Nat)
    (h : collectAdmission videos requests size = "accepted") :
    collectPayloadAllowed size = true ∧ referencesAllowed videos 0 = true ∧
      requestBudgetAllowed requests = true := by
  cases hp : collectPayloadAllowed size <;>
    cases hr : referencesAllowed videos 0 <;>
    cases hb : requestBudgetAllowed requests <;>
    simp_all [collectAdmission]

def readerScopeAccepted (scopePresent onlyReadonly : Bool) : Bool := scopePresent && onlyReadonly

def readerAuthStatus (access scopePresent onlyReadonly : Bool) : Bool :=
  access && readerScopeAccepted scopePresent onlyReadonly

def credentialSource (access json file : Bool) : Option String :=
  if access then some "access" else if json then some "json" else if file then some "file" else none

def scrubReason (reason : String) (secrets : List String) : String :=
  secrets.foldl (fun text secret => if secret.isEmpty then text else text.replace secret "[REDACTED]") reason

/-- Replacement safety is stated for every intermediate text: replacing a
    secret removes that secret and cannot reintroduce the target at a marker
    boundary. This assumption rules out secret reconstruction. -/
def scrubReplacementSafe (target : String) (secrets : List String) : Prop :=
  (∀ (text : String), (text.replace target "[REDACTED]").contains target = false) ∧
  (∀ (text secret : String), secret ∈ secrets → text.contains target = false →
    (text.replace secret "[REDACTED]").contains target = false)

private theorem scrub_fold_preserves_absence (target : String) (secrets : List String)
    (safe : ∀ (text secret : String), secret ∈ secrets → text.contains target = false →
      (text.replace secret "[REDACTED]").contains target = false)
    (text : String) (absent : text.contains target = false) :
    (secrets.foldl (fun current secret =>
      if secret.isEmpty then current else current.replace secret "[REDACTED]") text).contains target = false := by
  induction secrets generalizing text with
  | nil => simpa using absent
  | cons secret rest ih =>
    apply ih
    · intro t s hs ha
      exact safe t s (by simp [hs]) ha
    · dsimp only
      split
      · exact absent
      · exact safe text secret (by simp) absent

theorem scrub_removes_tokens (reason target : String) (secrets : List String)
    (member : target ∈ secrets) (nonempty : target.isEmpty = false)
    (safe : scrubReplacementSafe target secrets) :
    (scrubReason reason secrets).contains target = false := by
  induction secrets generalizing reason with
  | nil => simp at member
  | cons secret rest ih =>
    simp only [scrubReason, List.foldl_cons]
    have preserve : ∀ (text s : String), s ∈ rest → text.contains target = false →
        (text.replace s "[REDACTED]").contains target = false := by
      intro text s hs ha
      exact safe.2 text s (by simp [hs]) ha
    rcases List.mem_cons.mp member with same | later
    · subst secret
      simp only [nonempty, Bool.false_eq_true, ↓reduceIte]
      exact scrub_fold_preserves_absence target rest preserve _ (safe.1 reason)
    · exact ih _ later ⟨safe.1, preserve⟩

/-- Decimal numerator and denominator before conversion to floating point. -/
private def timeoutDecimal (input : String) : Option (Nat × Nat) :=
  let parts := input.splitOn "."
  let (digits, places) := match parts with
    | [whole] => (whole, 0)
    | [whole, fraction] => (whole ++ fraction, fraction.length)
    | _ => ("", 0)
  match digits.toNat? with
  | none => none
  | some value => some (value, 10 ^ places)

def parseTimeout (input : String) : Bool :=
  match timeoutDecimal input with
  | none => false
  | some (numerator, denominator) =>
    denominator ≤ numerator && numerator ≤ 600 * denominator

theorem timeout_bounded (input : String) (numerator denominator : Nat)
    (hdecimal : timeoutDecimal input = some (numerator, denominator))
    (h : parseTimeout input = true) :
    denominator ≤ numerator ∧ numerator ≤ 600 * denominator := by
  simp [parseTimeout, hdecimal] at h
  exact h

def parseCommand (args : List String) : Option String :=
  match args with
  | [] => some "help"
  | first :: rest =>
    if ["--help", "-h"].contains first then some "help"
    else if ["--version", "-V"].contains first then some "version"
    else if ["list", "videos", "channels", "playlist-items", "captions"].contains first then some "read"
    else if first == "collect" then some "collect"
    else if ["video-upload", "video-privacy", "caption-upload", "insert", "delete"].contains first then some "write"
    else if first == "auth" && (rest.head?).isSome && ["login", "status", "refresh", "logout"].contains (rest.head?.getD "") then some "auth"
    else none

def enforceReader (command : String) : Bool := command != "write"

def chunkFailureDecision := youtubeChunkFailureDecision

/-- A non-final upload chunk can advance only on HTTP 308 with the exact
    acknowledged byte range. A rejected response has an unknown outcome. -/
def chunkCanContinue (status : Nat) (range : Option String) (expectedRange : String) : Bool :=
  status == 308 && range == some expectedRange

theorem reader_never_permits_write : permitsWrite false = false := rfl

theorem authorization_uses_loopback (client scheme host : String) (userinfo : Bool)
    (h : authorizationAllowed client scheme host userinfo = true) :
    scheme = "http" ∧ (host = "127.0.0.1" ∨ host = "[::1]") := by
  simp [authorizationAllowed] at h
  exact ⟨h.1.1.2, h.1.2⟩

theorem authorization_uses_loopback_and_s256 (client scheme host method : String)
    (userinfo : Bool) (h : authorizationMatchesMethod client scheme host userinfo method = true) :
    scheme = "http" ∧ (host = "127.0.0.1" ∨ host = "[::1]") ∧ method = "S256" := by
  simp [authorizationMatchesMethod] at h
  have loopback := authorization_uses_loopback client scheme host userinfo h.1
  exact ⟨loopback.1, loopback.2, h.2⟩

theorem video_ids_charset_and_count_bounded (ids : List String) (h : validVideoIds ids = true) :
    ids.length ≤ 50 ∧ ∀ id ∈ ids, ∀ c ∈ id.toList,
      ((c.isAlphanum && c.toNat < 128) || c == '_' || c == '-') = true := by
  simp [validVideoIds] at h
  exact ⟨h.1.2, fun id hid c hc => by simpa [videoIdCharAllowed] using (h.2 id hid).2 c hc⟩

theorem collect_respects_request_payload_quota_and_500_reference_caps
    (size requests videos channels : Nat)
    (hp : collectPayloadAllowed size = true) (hr : requestBudgetAllowed requests = true)
    (hv : referencesAllowed videos channels = true) :
    size ≤ 8 * 1024 * 1024 ∧ 1 ≤ requests ∧ requests ≤ 1000 ∧ videos ≤ 500 ∧ channels ≤ 500 := by
  simp [collectPayloadAllowed, requestBudgetAllowed, referencesAllowed] at *
  exact ⟨hp, hr.1, hr.2, hv.1, hv.2⟩

theorem reader_token_with_write_scope_is_tier_mismatch : readerAuthStatus true true false = false := rfl

theorem chunk_failure_decision_total (status : Nat) (range : Option String) (expected : String) :
    (chunkCanContinue status range expected = true ∧ status = 308 ∧ range = some expected) ∨
    (chunkCanContinue status range expected = false ∧
      chunkFailureDecision = Common.WriteRetry.Decision.unknown) := by
  cases h : chunkCanContinue status range expected with
  | false => exact Or.inr ⟨rfl, by decide⟩
  | true =>
    have accepted : status = 308 ∧ range = some expected := by
      simpa [chunkCanContinue] using h
    exact Or.inl ⟨rfl, accepted⟩

end NokoSpec.Plugins.Productivity.YoutubeOps
