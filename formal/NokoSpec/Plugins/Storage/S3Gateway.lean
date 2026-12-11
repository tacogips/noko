import NokoSpec.Foundation.Fsafe

/-! Byte-level core and authorization decisions for the S3 gateway. -/
namespace NokoSpec.Plugins.Storage.S3Gateway
open NokoSpec.Foundation

def validObjectKey (key : Fsafe.Path) : Bool :=
  decide (key.length ≤ 1024) && Fsafe.validRel key

theorem object_key_contained_and_bounded (key : Fsafe.Path) (root : List Fsafe.Comp)
    (h : validObjectKey key = true) :
    key.length ≤ 1024 ∧ root <+: Fsafe.resolve root (Fsafe.split key) := by
  simp only [validObjectKey, Bool.and_eq_true, decide_eq_true_eq] at h
  exact ⟨h.1, (Fsafe.validRel_resolve_prefix root key h.2).1⟩

structure Grant where
  principal : String
  operation : String
  bucket : String
  keyPrefix : Option String
  deriving Repr

def grantMatches (g : Grant) (principal operation bucket : String) (key : Option String) : Bool :=
  g.principal == principal && g.operation == operation && g.bucket == bucket &&
    match g.keyPrefix with
    | none => true
    | some keyPrefix => key.any (fun value => value.startsWith keyPrefix)

def authorize (grants : List Grant) (principal operation bucket : String) (key : Option String) : Bool :=
  grants.any (fun g => grantMatches g principal operation bucket key)

theorem authz_default_deny (principal operation bucket : String) (key : Option String) :
    authorize [] principal operation bucket key = false := by rfl

theorem authz_list_keyPrefix_contained (g : Grant) (principal operation bucket keyPrefix : String)
    (key : Option String) (hp : g.keyPrefix = some keyPrefix)
    (h : grantMatches g principal operation bucket key = true) :
    ∃ value, key = some value ∧ value.startsWith keyPrefix = true := by
  cases key with
  | none => simp [grantMatches, hp] at h
  | some value =>
    refine ⟨value, rfl, ?_⟩
    simp only [grantMatches, hp, Option.any, Bool.and_eq_true] at h
    exact h.2

theorem authz_list_prefix_contained (g : Grant) (principal operation bucket keyPrefix : String)
    (key : Option String) (hp : g.keyPrefix = some keyPrefix)
    (h : grantMatches g principal operation bucket key = true) :
    ∃ value, key = some value ∧ value.startsWith keyPrefix = true :=
  authz_list_keyPrefix_contained g principal operation bucket keyPrefix key hp h

/-- The Rust bucket parser admits only lower-case ASCII letters, digits, and hyphens. -/
def bucketAlnum (c : UInt8) : Bool :=
  (decide (97 ≤ c.toNat) && decide (c.toNat ≤ 122)) ||
  (decide (48 ≤ c.toNat) && decide (c.toNat ≤ 57))

def validBucketName (name : List UInt8) : Bool :=
  decide (3 ≤ name.length) && decide (name.length ≤ 63) &&
  name.all (fun c => bucketAlnum c || c == 45) &&
  name.head?.any bucketAlnum && name.getLast?.any bucketAlnum

theorem bucket_name_never_ipv4_and_length_bounded (name : List UInt8)
    (h : validBucketName name = true) :
    3 ≤ name.length ∧ name.length ≤ 63 ∧ name.contains 46 = false := by
  simp only [validBucketName, Bool.and_eq_true, decide_eq_true_eq] at h
  have hall := h.1.1.2
  have hn : (46 : UInt8) ∉ name := by
    intro hm
    have hc := (List.all_eq_true.mp hall) 46 hm
    simp [bucketAlnum] at hc
  exact ⟨h.1.1.1.1, h.1.1.1.2, by simpa using hn⟩

/-- AEAD authentication is decided by the Rust adapter; Lean models the policy checks. -/
structure PageScope where
  backend : String
  principal : String
  operation : String
  bucket : String
  grantPrefix : String
  requestedPrefix : String
  delimiter : String
  deriving DecidableEq, Repr

def decodePageToken (expected actual : PageScope) (now expiry : Nat)
    (canonical macOk : Bool) : Bool :=
  canonical && macOk && (expected == actual) && decide (now ≤ expiry)

theorem pagetoken_scope_exact (expected actual : PageScope) (now expiry : Nat)
    (canonical macOk : Bool) (h : decodePageToken expected actual now expiry canonical macOk = true) :
    expected = actual := by
  simp only [decodePageToken, Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq] at h
  exact h.1.2

theorem pagetoken_expired_rejected (expected actual : PageScope) (now expiry : Nat)
    (canonical macOk : Bool) (h : expiry < now) :
    decodePageToken expected actual now expiry canonical macOk = false := by
  simp [decodePageToken, Nat.not_le_of_gt h]

theorem pagetoken_noncanonical_rejected (expected actual : PageScope) (now expiry : Nat)
    (macOk : Bool) : decodePageToken expected actual now expiry false macOk = false := by
  simp [decodePageToken]

def validSimpleIdentifier (s : List UInt8) : Bool := !s.isEmpty && !s.contains 0

/-- All three macro-generated identifier parsers share this predicate. -/
def parsePrincipalId := validSimpleIdentifier
def parseVersionToken := validSimpleIdentifier
def parseEntityTag := validSimpleIdentifier

/-- ChunkReader checks both the per-chunk bound and accumulated object size. -/
def acceptChunk (total chunk maxObject maxChunk : Nat) : Bool :=
  decide (total + chunk ≤ maxObject) && decide (chunk ≤ maxChunk) &&
    decide (total + chunk ≤ 18446744073709551615)

theorem chunk_accepted_within_bounds (total chunk maxObject maxChunk : Nat)
    (h : acceptChunk total chunk maxObject maxChunk = true) :
    total + chunk ≤ maxObject ∧ chunk ≤ maxChunk := by
  simp [acceptChunk] at h
  exact ⟨h.1.1, h.1.2⟩

/-- One iterator step: exhaustion, accepted chunk, or a size error. -/
inductive ChunkResult where
  | endOfInput | chunk (size newTotal : Nat) | tooLarge
  deriving DecidableEq, Repr

def nextChunk (total : Nat) (chunk : Option Nat) (maxObject maxChunk : Nat) : ChunkResult :=
  match chunk with
  | none => .endOfInput
  | some size => if acceptChunk total size maxObject maxChunk then
      .chunk size (total + size) else .tooLarge

/-- Each accepted input frame keeps the accumulated request body within its cap. -/
theorem bounded_body_never_exceeds_cap (total chunk cap maxChunk : Nat)
    (h : acceptChunk total chunk cap maxChunk = true) : total + chunk ≤ cap :=
  (chunk_accepted_within_bounds total chunk cap maxChunk h).1

inductive PayloadPolicy where
  | unsigned | sha256 | streaming | other
  deriving DecidableEq, Repr

/-- Shared policy decision; MAC verification and canonical request validity are external. -/
def sigv4Policy (skew : Nat) (ttl : Option Nat) (regionOk : Bool)
    (payload : PayloadPolicy) : Bool :=
  decide (skew ≤ 900) && ttl.all (fun n => decide (n ≤ 604800)) && regionOk &&
    (payload == .unsigned || payload == .sha256)

theorem sigv4_skew_bounded (skew : Nat) (ttl : Option Nat) (regionOk : Bool)
    (payload : PayloadPolicy) (h : sigv4Policy skew ttl regionOk payload = true) :
    skew ≤ 900 := by
  simp only [sigv4Policy, Bool.and_eq_true, decide_eq_true_eq] at h
  exact h.1.1.1

theorem presigned_expiry_bounded (skew ttl : Nat) (regionOk : Bool)
    (payload : PayloadPolicy) (h : sigv4Policy skew (some ttl) regionOk payload = true) :
    ttl ≤ 604800 := by
  simp only [sigv4Policy, Option.all, Bool.and_eq_true, decide_eq_true_eq] at h
  exact h.1.1.2

theorem streaming_payload_rejected (skew : Nat) (ttl : Option Nat) (regionOk : Bool) :
    sigv4Policy skew ttl regionOk .streaming = false := by
  simp [sigv4Policy]

/-- Canonical request creation requires a signed host, independently of authentication mode.
Header authentication also requires date and content hash; presigned requests may use host alone. -/
def signedHeadersValid (host date contentSha isHeader : Bool) : Bool :=
  host && (!isHeader || (date && contentSha))

theorem missing_signed_host_rejected (date contentSha isHeader : Bool) :
    signedHeadersValid false date contentSha isHeader = false := by
  simp [signedHeadersValid]

/-- Verification decisions after parsing, canonicalization and Rust MAC verification. -/
def verifyInboundHeader (skew : Nat) (regionOk : Bool) (payload : PayloadPolicy)
    (host date contentSha canonical macOk : Bool) : Bool :=
  sigv4Policy skew none regionOk payload && signedHeadersValid host date contentSha true &&
    canonical && macOk

def verifyInboundPresigned (futureSkew elapsed ttl : Nat) (regionOk : Bool)
    (payload : PayloadPolicy) (host canonical macOk : Bool) : Bool :=
  sigv4Policy futureSkew (some ttl) regionOk payload && decide (elapsed ≤ ttl) &&
    signedHeadersValid host false false false && canonical && macOk

/-- Calendar and clock validation after decoding the decimal timestamp fields. -/
def leapYear (year : Nat) : Bool :=
  (year % 4 == 0) && (!(year % 100 == 0) || year % 400 == 0)

def daysInMonth (year month : Nat) : Nat :=
  if month == 2 then (if leapYear year then 29 else 28)
  else if [4, 6, 9, 11].contains month then 30 else 31

structure TimestampFields where
  year : Nat
  month : Nat
  day : Nat
  hour : Nat
  minute : Nat
  second : Nat
  deriving DecidableEq, Repr

def validTimestampFields (t : TimestampFields) : Bool :=
  decide (1 ≤ t.month) && decide (t.month ≤ 12) &&
  decide (1 ≤ t.day) && decide (t.day ≤ daysInMonth t.year t.month) &&
  decide (t.hour ≤ 23) && decide (t.minute ≤ 59) && decide (t.second ≤ 60)

/-- Listener portion of configuration validation. Other configuration checks are separate. -/
def validListener (plaintext loopback cert key : Bool) : Bool :=
  if plaintext then loopback else cert && key

theorem plaintext_only_on_loopback (loopback cert key : Bool)
    (h : validListener true loopback cert key = true) : loopback = true := by
  simpa [validListener] using h

def validCredentialEntry (id secret : List UInt8) : Bool :=
  !id.isEmpty && decide (16 ≤ secret.length)

theorem credfile_rejects_malformed_entry (id secret : List UInt8)
    (h : id = [] ∨ secret.length < 16) : validCredentialEntry id secret = false := by
  rcases h with h | h
  · simp [validCredentialEntry, h]
  · simp [validCredentialEntry, Nat.not_le_of_gt h]

inductive BackendError where
  | invalidArgument | invalidBucketName | invalidObjectKey | noSuchBucket | noSuchKey
  | bucketAlreadyExists | preconditionFailed | notModified | invalidRange | entityTooLarge
  | checksumMismatch | accessDenied | unavailable | internal
  deriving DecidableEq, Repr

/-- The application uses the HTTP canonical reason as the XML error code. -/
def mapError (e : BackendError) : Nat × String :=
  match e with
  | .noSuchBucket | .noSuchKey => (404, "Not Found")
  | .accessDenied => (403, "Forbidden")
  | .preconditionFailed => (412, "Precondition Failed")
  | .notModified => (304, "Not Modified")
  | .invalidRange => (416, "Range Not Satisfiable")
  | .entityTooLarge => (413, "Payload Too Large")
  | .unavailable => (503, "Service Unavailable")
  | .internal => (500, "Internal Server Error")
  | _ => (400, "Bad Request")

theorem map_error_total_and_never_2xx (e : BackendError) :
    300 ≤ (mapError e).1 := by
  cases e <;> decide

end NokoSpec.Plugins.Storage.S3Gateway
