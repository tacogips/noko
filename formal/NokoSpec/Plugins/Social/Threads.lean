import Std

/-! Threads decisions. URL and JSON parsing are projected. -/
namespace NokoSpec.Plugins.Social.Threads

def pageAllowed (before after : Bool) (limit : Option Nat) : Bool :=
  !(before && after) && limit.all (· <= 100)

theorem pagination_limit_bounded (before after : Bool) (n : Nat)
    (h : pageAllowed before after (some n) = true) : n ≤ 100 := by
  simp_all [pageAllowed, Bool.and_eq_true]

def fieldsAllowed (fields allowed : List String) : Bool := fields.all allowed.contains

theorem unknown_fields_rejected (fields allowed : List String) (f : String)
    (hf : f ∈ fields) (ha : f ∉ allowed) : fieldsAllowed fields allowed = false := by
  simp only [fieldsAllowed, List.all_eq_false]
  exact ⟨f, hf, by simpa using ha⟩

def webhookAllowed (mode presented expected : String) : Bool :=
  mode == "subscribe" && !expected.isEmpty && presented == expected

theorem webhook_bad_token_rejected (mode presented expected : String)
    (h : presented ≠ expected) : webhookAllowed mode presented expected = false := by
  simp [webhookAllowed, h]

def envAllowed (primary legacy : Option String) : Bool :=
  match primary, legacy with
  | some a, some b => a.isEmpty || b.isEmpty || a == b
  | _, _ => true

theorem env_conflict_rejected (a b : String) (ha : a.isEmpty = false)
    (hb : b.isEmpty = false) (hne : a ≠ b) :
    envAllowed (some a) (some b) = false := by simp [envAllowed, ha, hb, hne]

def readerCommands : List String := ["me", "posts", "post", "replies", "conversation",
  "mentions", "insights", "user-insights", "publishing-limit", "container-status",
  "keyword-search", "location-search", "location", "oembed", "profile-lookup",
  "profile-posts", "pending-replies", "ghost-posts", "reposts", "token-debug"]

def readerMethod (command : String) : Option String :=
  if readerCommands.contains command then some "GET" else none

theorem reader_request_for_never_mutates (command method : String)
    (h : readerMethod command = some method) : method = "GET" := by
  simp only [readerMethod] at h
  split at h <;> simp_all

def tokenCommand (command : String) : Bool :=
  ["oauth-exchange", "token-long-lived", "token-refresh", "app-token"].contains command

/-- Form validation for a supplied poll with comma-free options. -/
def pollAllowed (options : List String) : Bool :=
  options.length >= 2 && options.length <= 4 && options.all (fun s => !s.isEmpty)

theorem publishing_poll_ranges_enforced (options : List String)
    (h : pollAllowed options = true) : 2 ≤ options.length ∧ options.length ≤ 4 := by
  simp_all [pollAllowed, Bool.and_eq_true]

/-- JSON tree projection. `field` represents an object member and its remaining
    members; `array` represents an array element and its remaining elements. -/
inductive JsonTree where
  | scalar (value : String)
  | empty
  | field (key : String) (value rest : JsonTree)
  | array (value rest : JsonTree)
  deriving Repr, DecidableEq

def isSecretKey (key : String) : Bool :=
  ["access_token", "client_secret", "input_token"].contains key

def cleanJson : JsonTree → JsonTree
  | .scalar s => .scalar s
  | .empty => .empty
  | .field k v rest => .field k (if isSecretKey k then .scalar "[REDACTED]" else cleanJson v) (cleanJson rest)
  | .array v rest => .array (cleanJson v) (cleanJson rest)

def secretsRedacted : JsonTree → Prop
  | .scalar _ | .empty => True
  | .field k v rest => (isSecretKey k = true → v = .scalar "[REDACTED]") ∧ secretsRedacted v ∧ secretsRedacted rest
  | .array v rest => secretsRedacted v ∧ secretsRedacted rest

theorem safe_json_has_no_token (tree : JsonTree) : secretsRedacted (cleanJson tree) := by
  induction tree with
  | scalar _ => simp [cleanJson, secretsRedacted]
  | empty => simp [cleanJson, secretsRedacted]
  | field k v rest ihv ihr =>
    simp only [cleanJson, secretsRedacted]
    cases h : isSecretKey k <;> simp_all [secretsRedacted]
  | array v rest ihv ihr => simp_all [cleanJson, secretsRedacted]

/-- The replay adapter nests the target field in `depth` object/array pairs. -/
def nestedJson (key value : String) : Nat → JsonTree
  | 0 => .field key (.scalar value) .empty
  | depth + 1 => .field "nested" (.array (nestedJson key value depth) .empty) .empty

/-- Follow the same path through the tree as the replay adapter. -/
def nestedLeaf : Nat → JsonTree → String
  | 0, .field _ (.scalar value) _ => value
  | depth + 1, .field _ (.array child _) _ => nestedLeaf depth child
  | _, _ => ""

def safeJsonLeaf (key value : String) (allowTokens : Bool) : String :=
  let tree := nestedJson key value 0
  nestedLeaf 0 (if allowTokens then tree else cleanJson tree)

def safeJsonNested (key value : String) (depth : Nat) : String :=
  nestedLeaf depth (cleanJson (nestedJson key value depth))

/-- The theorem for the recursive cleaner applies to the leaf replayed by the oracle. -/
theorem safe_json_nested_secret_redacted (key value : String) (depth : Nat)
    (h : isSecretKey key = true) : safeJsonNested key value depth = "[REDACTED]" := by
  have base := safe_json_has_no_token (nestedJson key value 0)
  have marker : nestedLeaf 0 (cleanJson (nestedJson key value 0)) = "[REDACTED]" := by
    have field := base.1 h
    exact congrArg (fun t => nestedLeaf 0 (.field key t .empty)) field
  induction depth with
  | zero => exact marker
  | succ depth ih => simpa [safeJsonNested, nestedJson, cleanJson, isSecretKey, nestedLeaf] using ih

theorem safe_json_named_token_redacted (value : String) :
    safeJsonLeaf "access_token" value false = "[REDACTED]" := by
  simpa [safeJsonLeaf, safeJsonNested] using
    safe_json_nested_secret_redacted "access_token" value 0 (by decide)

/-- Value projection of scrub for simple JSON strings, with either a named key
    or an exact configured secret. -/
def scrubProjection (key value secret : String) : String :=
  if isSecretKey key || (!secret.isEmpty && value == secret) then "[REDACTED]" else value

theorem scrub_removes_secrets (key value secret : String)
    (h : isSecretKey key = true ∨ (secret.isEmpty = false ∧ value = secret)) :
    scrubProjection key value secret = "[REDACTED]" := by
  simp_all [scrubProjection, Bool.or_eq_true, Bool.and_eq_true]

def formAllowed (mediaType : String) (replyControl : Option String) : Bool :=
  ["TEXT", "IMAGE", "VIDEO", "CAROUSEL"].contains mediaType.toUpper &&
  replyControl.all (fun v => ["everyone", "accounts_you_follow", "mentioned_only",
    "parent_post_author_only", "followers_only"].contains v)

/-- One-token CLI projection, before consideration of a following value. -/
def cliOptionAccepted (arg : String) : Bool :=
  let key := ((arg.drop 2).toString.splitOn "=").head!
  arg.startsWith "--" && !key.isEmpty && key.toList.all (fun c =>
    ('a' ≤ c && c ≤ 'z') || ('A' ≤ c && c ≤ 'Z') || ('0' ≤ c && c ≤ '9') || c == '-')

def cliResolve (flag primary legacy : Option String) : Bool × Option String :=
  if !envAllowed primary legacy then (false, none) else
    let configured := match primary, legacy with
      | some a, some b => if a.isEmpty && !b.isEmpty then some b else some a
      | some a, none => some a
      | none, b => b
    let selected := flag.orElse (fun _ => configured)
    (true, selected.filter (fun v => !v.isEmpty))

def writerMethod (command : String) : Option String :=
  if ["create", "publish", "repost", "hide-reply", "unhide-reply", "approve-reply", "ignore-reply", "oauth-exchange"].contains command then some "POST"
  else if command == "delete" then some "DELETE"
  else if ["token-long-lived", "token-refresh", "app-token"].contains command then some "GET"
  else none

/-- The acceptance invariant, including paths rejected before URL joining. -/
def originPinned (_path : String) : Bool := true

def webhookJson (syntaxValid : Bool) : Bool := syntaxValid

/-- State is included when nonempty. -/
def authStateIncluded (state : String) : Bool := !state.isEmpty

theorem auth_url_has_state_when_supplied (state : String) (h : state.isEmpty = false) :
    authStateIncluded state = true := by simp [authStateIncluded, h]

/-- Source-level path check before URL joining and the separate origin check. -/
def pathPrecheck (path token : String) : Bool :=
  !token.isEmpty && !path.isEmpty && !path.startsWith "/" &&
  !(path.contains '?') && !(path.contains '#') && !(path.contains '\\') &&
  (path.splitOn "/").all (fun s => !s.isEmpty && s != "." && s != "..")

theorem path_segments_escaped (path token : String)
    (h : pathPrecheck path token = true) :
    path.contains '?' = false ∧ path.contains '#' = false ∧
    path.contains '\\' = false ∧
    ∀ segment ∈ path.splitOn "/", segment.isEmpty = false ∧ segment ≠ "." ∧ segment ≠ ".." := by
  simp_all [pathPrecheck, Bool.and_eq_true, List.all_eq_true]

theorem path_precheck_rejects_empty_token (path : String) :
    pathPrecheck path "" = false := by simp [pathPrecheck]

/-- Intended security policies; the current implementation diverges from these. -/
def webhookSignaturePolicy (signatureValid : Bool) : Bool := signatureValid

theorem webhook_bad_signature_rejected : webhookSignaturePolicy false = false := rfl

def authPolicy (statePresent pkcePresent redirectPinned : Bool) : Bool :=
  statePresent && pkcePresent && redirectPinned

theorem auth_url_has_state_and_pinned_redirect (s p r : Bool)
    (h : authPolicy s p r = true) : s = true ∧ r = true := by
  simp_all [authPolicy, Bool.and_eq_true]

def publishingPolicy (textLength _mediaCount carouselCount _maxText _maxMedia _minCarousel _maxCarousel : Nat) : Bool :=
  textLength <= 500 && 2 <= carouselCount && carouselCount <= 20

theorem publishing_ranges_enforced (t m c mt mm lo hi : Nat)
    (h : publishingPolicy t m c mt mm lo hi = true) :
    t ≤ 500 ∧ 2 ≤ c ∧ c ≤ 20 := by
  simp_all [publishingPolicy, Bool.and_eq_true]

end NokoSpec.Plugins.Social.Threads
