import NokoSpec.Plugins.Productivity.OcrYoutubePolicy

/-! Selected Document AI authorization and control decisions. -/
namespace NokoSpec.Plugins.Productivity.OcrOps
open NokoSpec.Plugins.Productivity.OcrYoutubePolicy

inductive ProviderChoice where
  | profile | product | fallback | conflict
  deriving Repr, DecidableEq

/-- A conflict at the selected level is rejected, without falling back. -/
def selectProvider (profileCount productCount : Nat) : ProviderChoice :=
  if profileCount > 1 then .conflict
  else if profileCount = 1 then .profile
  else if productCount > 1 then .conflict
  else if productCount = 1 then .product else .fallback

def trustedTokenUri (uri : Option String) : Bool :=
  match uri with
  | none => true
  | some value => value == "https://oauth2.googleapis.com/token"

/-- Admission given a syntactically valid account with a valid signing key. -/
def serviceAccountAllowed (email : String) (uri : Option String) : Bool :=
  !email.isEmpty && trustedTokenUri uri

/-- Sensitive field classification for ASCII diagnostic object keys. -/
def diagnosticSensitiveKey (key : String) : Bool :=
  let normalized := String.ofList ((key.toList.filter (fun c => c != '_' && c != '-')).map Char.toLower)
  ["authorization", "proxyauthorization", "cookie", "token", "accesstoken",
   "refreshtoken", "secret", "password", "apikey", "privatekey", "clientsecret",
   "pairingcode"].contains normalized

/-- Result of sanitizing a message consisting of `Bearer ` and a nonempty
    ASCII alphanumeric token, with no separately supplied secrets. -/
def diagnosticBearerMessage (_token : String) : String := "Bearer [REDACTED]"

/-- A bearer credential embedded between two ASCII-alphanumeric words. The
    surrounding spaces keep each word outside the credential matched by Rust. -/
def diagnosticBearerContext (before _token after : String) : String :=
  before ++ " Bearer [REDACTED] " ++ after

theorem diagnostic_bearer_context_scrubbed (before token other after : String) :
    diagnosticBearerContext before token after = diagnosticBearerContext before other after := rfl

def errorEnvelopeOutcome (cap : OcrCapability) (failure : Bool) : Bool :=
  cap != .reader && failure

theorem diagnostic_bearer_message_scrubbed (token : String) :
    diagnosticBearerMessage token = "Bearer [REDACTED]" := rfl

/-- Within the replayed bearer-message domain, the sanitized output does not
    depend on the supplied token. This does not model arbitrary diagnostics. -/
theorem diagnostics_scrubbed (token other : String) :
    diagnosticBearerMessage token = diagnosticBearerMessage other := rfl

theorem error_envelope_reader_outcome_known (failure : Bool) :
    errorEnvelopeOutcome .reader failure = false := by simp [errorEnvelopeOutcome]

def claimsValid (issued expiry : Nat) : Bool := jwtClaimsValid issued expiry

def executableAllows (executable tier : OcrExecutable) : Bool :=
  match executable, tier with
  | .ocrFull, _ => true
  | .ocrReader, .ocrReader => true
  | .ocrWriter, .ocrReader | .ocrWriter, .ocrWriter => true
  | .ocrDeleter, .ocrReader | .ocrDeleter, .ocrDeleter => true
  | _, _ => false

def findMethod (catalog : List String) (id : String) : Option String :=
  if catalog.contains id then some id else none

def validPathParameter (value : String) : Bool :=
  !value.isEmpty && !(value.splitOn "/").any (fun part => part == "." || part == "..")

def verifyDiscoveryDigest (actual expected : String) : Bool := actual == expected

/-- Acceptance of the pinned discovery document and of a synthetic document
    containing an additional top-level method. -/
def discoveryExtraMethodAccepted (extraMethod : Bool) : Bool := !extraMethod

theorem discovery_extra_method_rejected : discoveryExtraMethodAccepted true = false := rfl

def pageStep := ocrAllPagesStep
def pollStep := ocrPollStep
def spliceAllowed := canSpliceRawDocument
def deleteAllows (cap : OcrCapability) : Bool := clientAllows .deleter cap

theorem token_uri_trusted_only (uri : String) (h : trustedTokenUri (some uri) = true) :
    uri = "https://oauth2.googleapis.com/token" := by simpa [trustedTokenUri] using h

theorem service_account_token_uri_trusted (email uri : String)
    (h : serviceAccountAllowed email (some uri) = true) :
    uri = "https://oauth2.googleapis.com/token" := by
  simp [serviceAccountAllowed, trustedTokenUri] at h
  exact h.2

theorem provider_precedence_total (p q : Nat) :
    (p > 1 → selectProvider p q = .conflict) ∧
    (p = 1 → selectProvider p q = .profile) ∧
    (p = 0 → q > 1 → selectProvider p q = .conflict) ∧
    (p = 0 → q = 1 → selectProvider p q = .product) ∧
    (p = 0 → q = 0 → selectProvider p q = .fallback) := by
  constructor
  · intro hp
    simp [selectProvider, hp]
  constructor
  · intro hp
    simp [selectProvider, hp]
  constructor
  · intro hp hq
    simp [selectProvider, hp, hq]
  constructor
  · intro hp hq
    simp [selectProvider, hp, hq]
  · intro hp hq
    simp [selectProvider, hp, hq]

theorem executable_pinned (e t : OcrExecutable) (h : executableAllows e t = true) :
    t = .ocrFull → e = .ocrFull := by cases e <;> cases t <;> simp_all [executableAllows]

theorem unknown_method_rejected (catalog : List String) (id : String)
    (h : catalog.contains id = false) : findMethod catalog id = none := by
  unfold findMethod
  rw [h]
  rfl

theorem expand_path_no_traversal (value : String) (h : validPathParameter value = true) :
    (value.splitOn "/").any (fun part => part == "." || part == "..") = false := by
  unfold validPathParameter at h
  cases he : (value.splitOn "/").any (fun part => part == "." || part == "..") <;> simp_all

theorem discovery_mismatch_rejected (actual expected : String) (h : actual ≠ expected) :
    verifyDiscoveryDigest actual expected = false := by simp [verifyDiscoveryDigest, h]

theorem all_pages_rejects_repeated_token_and_caps (n max : Nat) (seen : List String)
    (token : String) (hne : token ≠ "") :
    (n < max → seen.contains token = true → pageStep .reader n max seen token = .errorRepeatedToken) ∧
    (n ≥ max → pageStep .reader n max seen token = .errorPageLimit) := by
  constructor
  · exact fun hlt hs => ocrAllPages_rejects_repeated_token n max seen token hne hlt hs
  · exact fun h => ocrAllPages_enforces_maxPages n max seen token hne h

theorem poll_bounded_by_deadline (now deadline interval : Nat) (h : now ≥ deadline) :
    pollStep now deadline interval = none := ocrPollStep_stops_at_deadline now deadline interval h

theorem splice_rejects_conflicts (a b c : Bool) :
    spliceAllowed a b c = true ↔ a = false ∧ b = false ∧ c = false :=
  canSpliceRawDocument_rejects_conflicts a b c

theorem delete_only_deleter_tier (cap : OcrCapability) : deleteAllows cap = true ↔ cap = .deleter := by
  cases cap <;> decide

end NokoSpec.Plugins.Productivity.OcrOps
