import Std

/-! Resend webhook and message-count projections. MAC decoding and verification
    are supplied per signature candidate by the concrete adapter. -/
namespace NokoSpec.Plugins.Messaging.Resend

def verifyWebhook (timestamp now : Int) (secretValid : Bool)
    (candidates : List (String × Bool)) : Bool :=
  (now - timestamp).natAbs ≤ 300 && secretValid &&
    candidates.any (fun candidate => candidate.1 == "v1" && candidate.2)

theorem skew_bounded (timestamp now : Int) (secretValid : Bool)
    (candidates : List (String × Bool))
    (h : verifyWebhook timestamp now secretValid candidates = true) :
    (now - timestamp).natAbs ≤ 300 := by
  simp_all [verifyWebhook, Bool.and_eq_true]

theorem accepts_iff_some_signature_mac_ok (timestamp now : Int) (secretValid : Bool)
    (candidates : List (String × Bool)) :
    verifyWebhook timestamp now secretValid candidates = true ↔
      (now - timestamp).natAbs ≤ 300 ∧ secretValid = true ∧
      ∃ c ∈ candidates, c.1 = "v1" ∧ c.2 = true := by
  simp [verifyWebhook, Bool.and_eq_true, List.any_eq_true, and_assoc]

/-- One header family after HTTP string conversion and timestamp parsing.  The
signature candidates retain the version and adapter-supplied MAC outcome. -/
def verifyHeaders (id : Option String) (timestamp : Option Int)
    (signatures : Option (List (String × Bool))) (now : Int) (secretValid : Bool) : Bool :=
  match id, timestamp, signatures with
  | some _, some t, some candidates => verifyWebhook t now secretValid candidates
  | _, _, _ => false

theorem missing_header_rejected (timestamp : Option Int)
    (signatures : Option (List (String × Bool))) (now : Int) (secretValid : Bool) :
    verifyHeaders none timestamp signatures now secretValid = false := by
  cases timestamp <;> cases signatures <;> rfl

theorem missing_timestamp_rejected (id : Option String)
    (signatures : Option (List (String × Bool))) (now : Int) (secretValid : Bool) :
    verifyHeaders id none signatures now secretValid = false := by
  cases id <;> cases signatures <;> rfl

theorem missing_signature_rejected (id : Option String) (timestamp : Option Int)
    (now : Int) (secretValid : Bool) :
    verifyHeaders id timestamp none now secretValid = false := by
  cases id <;> cases timestamp <;> rfl

/-- The implementation tries each complete header family independently. -/
def verifyHeaderFamilies
    (svixId webhookId : Option String) (svixTime webhookTime : Option Int)
    (svixSignatures webhookSignatures : Option (List (String × Bool)))
    (now : Int) (secretValid : Bool) : Bool :=
  verifyHeaders svixId svixTime svixSignatures now secretValid ||
    verifyHeaders webhookId webhookTime webhookSignatures now secretValid

/-- In synthetic differential cases GOOD is replaced by the MAC for that
    family's identifier, timestamp and fixed body. Other candidates do not
    match. The Rust adapter performs the actual signing and header parsing. -/
def syntheticSignatures (raw : String) : List (String × Bool) :=
  (raw.splitOn " ").map fun token =>
    match token.splitOn "," with
    | [version, value] => (version, value == "GOOD")
    | _ => ("", false)

def syntheticHeaders (id timestamp signatures : Option String) (now : Int) : Bool :=
  verifyHeaders id (timestamp.bind String.toInt?) (signatures.map syntheticSignatures) now true

def syntheticHeaderFamilies (svixId svixTime svixSignatures webhookId webhookTime
    webhookSignatures : Option String) (now : Int) : Bool :=
  syntheticHeaders svixId svixTime svixSignatures now ||
    syntheticHeaders webhookId webhookTime webhookSignatures now

def environmentKey (explicit environment : Option String) : Option String :=
  match explicit with
  | some key => if key.isEmpty then environment.filter (fun s => !s.isEmpty) else some key
  | none => environment.filter (fun s => !s.isEmpty)

/-- Base URL policy (architect D-P9-MSG-HARDEN): the default is the HTTPS API
    origin; an override is used only when `allowed` (https, or http on a
    loopback IP, without userinfo/query/fragment, as decided by the URL parser
    in Rust) and otherwise yields `none` so the bearer key is never sent. -/
def baseUrl (override : Option String) (allowed : Bool) : Option String :=
  match override with
  | none => some "https://api.resend.com"
  | some url => if allowed then some url else none

theorem base_url_default_https (allowed : Bool) :
    baseUrl none allowed = some "https://api.resend.com" := rfl

theorem base_url_disallowed_override_refused (url : String) :
    baseUrl (some url) false = none := rfl

def batchLimits (recipients batch : Nat) : Bool :=
  1 ≤ recipients && recipients ≤ 50 && 1 ≤ batch && batch ≤ 100

theorem batch_and_recipient_limits (recipients batch : Nat)
    (h : batchLimits recipients batch = true) :
    1 ≤ recipients ∧ recipients ≤ 50 ∧ 1 ≤ batch ∧ batch ≤ 100 := by
  simp_all [batchLimits, Bool.and_eq_true]

/-- The names and endpoint templates are the public read-tier operation table. -/
def readerOperations : List (String × String) := [
  ("emails get", "emails/{id}"),
  ("emails list", "emails"),
  ("emails attachments list", "emails/{email-id}/attachments"),
  ("emails attachments get", "emails/{email-id}/attachments/{attachment-id}"),
  ("receiving get", "emails/receiving/{id}"),
  ("receiving list", "emails/receiving"),
  ("receiving attachments list", "emails/receiving/{email-id}/attachments"),
  ("receiving attachments get", "emails/receiving/{email-id}/attachments/{attachment-id}"),
  ("domains get", "domains/{id}"),
  ("domains list", "domains"),
  ("domains claim get", "domains/{domain-id}/claim"),
  ("api-keys list", "api-keys"),
  ("segments get", "segments/{id}"),
  ("segments list", "segments"),
  ("audiences get", "audiences/{id}"),
  ("audiences list", "audiences"),
  ("contacts get", "contacts/{id}"),
  ("contacts list", "contacts"),
  ("contacts topics list", "contacts/{contact-id}/topics"),
  ("contacts segments list", "contacts/{contact-id}/segments"),
  ("contact-properties get", "contact-properties/{id}"),
  ("contact-properties list", "contact-properties"),
  ("contacts imports get", "contacts/imports/{id}"),
  ("contacts imports list", "contacts/imports"),
  ("broadcasts get", "broadcasts/{id}"),
  ("broadcasts list", "broadcasts"),
  ("templates get", "templates/{id}"),
  ("templates list", "templates"),
  ("topics get", "topics/{id}"),
  ("topics list", "topics"),
  ("webhooks get", "webhooks/{id}"),
  ("webhooks list", "webhooks"),
  ("automations get", "automations/{id}"),
  ("automations list", "automations"),
  ("automations runs list", "automations/{automation-id}/runs"),
  ("automations runs get", "automations/{automation-id}/runs/{run-id}"),
  ("events get", "events/{id}"),
  ("events list", "events"),
  ("logs get", "logs/{id}"),
  ("logs list", "logs"),
  ("oauth-grants list", "oauth/grants"),
  ("suppressions get", "suppressions/{id}"),
  ("suppressions list", "suppressions")]

def readerMethod (name : String) : Option String :=
  if readerOperations.any (fun entry => entry.1 == name) then some "GET" else none

theorem reader_operations_read_only (name method : String)
    (h : readerMethod name = some method) : method = "GET" := by
  simp only [readerMethod] at h
  split at h <;> simp_all

def pathEncodeByte (b : UInt8) : String :=
  let n := b.toNat
  if n ≤ 32 || n ≥ 127 || [34, 35, 37, 47, 60, 62, 63, 92, 96, 123, 125].contains n then
    String.ofList ['%', Char.ofNat (if n / 16 < 10 then n / 16 + 48 else n / 16 - 10 + 65),
      Char.ofNat (if n % 16 < 10 then n % 16 + 48 else n % 16 - 10 + 65)]
  else String.singleton (Char.ofNat n)

theorem slash_and_percent_encoded : pathEncodeByte 47 = "%2F" ∧ pathEncodeByte 37 = "%25" := by
  decide

def pathEncode (s : String) : String := String.join (s.toUTF8.data.toList.map pathEncodeByte)

set_option maxRecDepth 4096 in
set_option maxHeartbeats 4000000 in
private theorem encoded_byte_no_slash (b : UInt8) :
    '/' ∉ (pathEncodeByte b).toList := by
  have h : (List.range 256).all (fun n => !((pathEncodeByte (UInt8.ofNat n)).toList.contains '/')) = true := by
    decide
  have hm : b.toNat ∈ List.range 256 := by
    rw [List.mem_range]
    exact b.toNat_lt
  have hb := (List.all_eq_true.mp h) b.toNat hm
  simpa [UInt8.ofNat_toNat] using hb

/-- No slash in an encoded identifier can introduce another path segment. -/
theorem contact_path_segments_encoded (id : String) : '/' ∉ (pathEncode id).toList := by
  simp only [pathEncode, String.toList_join, List.mem_flatMap, List.mem_map, not_exists,
    not_and]
  intro encoded ⟨byte, _, h⟩ hs
  subst encoded
  exact encoded_byte_no_slash byte hs

/-- Joining encoded parts introduces exactly one delimiter between neighbors. -/
theorem encoded_path_separator_count (parts : List String) :
    ((String.intercalate "/" (parts.map pathEncode)).toList.count '/') = parts.length - 1 := by
  induction parts with
  | nil => simp
  | cons part rest ih =>
    cases rest with
    | nil => simp [List.count_eq_zero_of_not_mem (contact_path_segments_encoded part)]
    | cons next tail =>
      simp [String.toList_intercalate, List.intercalate, List.count_append,
        List.count_eq_zero_of_not_mem (contact_path_segments_encoded part)] at *
      omega

def nonempty (s : Option String) : Option String := s.filter (fun x => !x.isEmpty)

def validSegment (s : String) : Bool :=
  !s.trimAscii.toString.isEmpty && s != "." && s != ".."

def contactPath (identifier segment audience : Option String) : Option String := Id.run do
  let segment := nonempty segment
  let audience := nonempty audience
  if identifier.isSome && segment.isSome then return none
  let scope :=  match segment, audience with
    | some s, _ => ["segments", s]
    | none, some a => ["audiences", a]
    | none, none => []
  let parts := scope ++ ["contacts"] ++ identifier.toList
  if !parts.all validSegment then return none
  return some (String.intercalate "/" (parts.map pathEncode))

/-- A successful path has exactly the separators introduced between its encoded parts. -/
theorem contact_path_separator_count (identifier segment audience : Option String)
    (path : String) (h : contactPath identifier segment audience = some path) :
    ∃ parts : List String, path = String.intercalate "/" (parts.map pathEncode) ∧
      path.toList.count '/' = parts.length - 1 := by
  unfold contactPath at h
  simp only [Id.run] at h
  repeat' split at h
  all_goals simp_all only [pure, reduceCtorEq, Option.some.injEq]
  all_goals subst path
  all_goals exact ⟨_, rfl, encoded_path_separator_count _⟩

/-- A successful unscoped single-contact path has one separator. -/
theorem contact_path_unscoped_separator_count (id path : String)
    (h : contactPath (some id) none none = some path) :
    path.toList.count '/' = 1 := by
  unfold contactPath at h
  simp only [nonempty, Option.filter_none, Option.isSome_some, Option.isSome_none,
    Bool.and_false, Bool.false_eq_true, ↓reduceIte, Option.toList_some, List.nil_append,
    Id.run] at h
  simp only [pure] at h
  simp only [List.singleton_append, List.all_cons, List.all_nil, Bool.and_true] at h
  cases hc : validSegment "contacts" <;> cases hv : validSegment id <;>
    simp only [hc, hv, Bool.false_and, Bool.true_and, Bool.not_true, Bool.not_false,
      Bool.false_eq_true, ↓reduceIte, Option.some.injEq, reduceCtorEq] at h
  subst path
  simpa using encoded_path_separator_count ["contacts", id]

/-- A successful audience-scoped single-contact path has three separators. -/
theorem contact_path_audience_separator_count (id audience path : String)
    (ha : audience.isEmpty = false)
    (h : contactPath (some id) none (some audience) = some path) :
    path.toList.count '/' = 3 := by
  unfold contactPath at h
  simp only [nonempty, Option.filter_none, Option.filter_some, ha, Bool.not_false,
    ↓reduceIte, Option.isSome_some, Option.isSome_none, Bool.and_false,
    Bool.false_eq_true, Option.toList_some, Id.run] at h
  split at h
  · simp at h
  · cases h
    simpa using encoded_path_separator_count ["audiences", audience, "contacts", id]

/-- With a segment supplied, a request for a single contact is rejected. -/
theorem segment_single_contact_rejected (id segment : String) (audience : Option String)
    (h : segment.isEmpty = false) : contactPath (some id) (some segment) audience = none := by
  simp [contactPath, nonempty, h]

/-- Match the public CLI's fixed catalog used by the differential fixture. -/
def matchCommand (words : List String) : Option (String × Nat) :=
  if words.take 3 == ["emails", "attachments", "get"] then some ("emails attachments get", 3)
  else if words.take 2 == ["emails", "get"] then some ("emails get", 2)
  else if words.take 1 == ["emails"] then some ("emails", 1)
  else none

theorem longest_fixture_prefix_wins (words : List String)
    (h : words.take 3 = ["emails", "attachments", "get"]) :
    matchCommand words = some ("emails attachments get", 3) := by
  simp [matchCommand, h]

/-- A matching command is a word prefix of the input. A longest match has
    length at least that of every other matching catalog entry. -/
def commandMatches (words command : List String) : Prop :=
  words.take command.length = command

def longestCommand (catalog : List (List String)) (words command : List String) : Prop :=
  command ∈ catalog ∧ commandMatches words command ∧
    ∀ other ∈ catalog, commandMatches words other → other.length ≤ command.length

/-- Longest matching names are unique for any catalog; a deterministic tier
    lookup therefore returns the same operation for either selection. -/
theorem match_command_longest_prefix_unique (catalog : List (List String))
    (words first second : List String) (tier : List String → Option String)
    (hfirst : longestCommand catalog words first)
    (hsecond : longestCommand catalog words second) :
    first = second ∧ tier first = tier second := by
  have hle := hfirst.2.2 second hsecond.1 hsecond.2.1
  have hge := hsecond.2.2 first hfirst.1 hfirst.2.1
  have hlen : first.length = second.length := Nat.le_antisymm hge hle
  have heq : first = second := by
    rw [← hfirst.2.1, hlen, hsecond.2.1]
  exact ⟨heq, congrArg tier heq⟩

/-- Select the longest matching command. On equal lengths, select the later
entry, as Rust's `Iterator::max_by_key` does. -/
def selectCommand (words : List String) : List (List String) → Option (List String)
  | [] => none
  | command :: rest =>
    let selected := selectCommand words rest
    if words.take command.length = command then
      match selected with
      | none => some command
      | some other => if other.length < command.length then some command else some other
    else selected

theorem selectCommand_sound (words : List String) (catalog : List (List String)) :
    match selectCommand words catalog with
    | none => ∀ command ∈ catalog, ¬ commandMatches words command
    | some command => longestCommand catalog words command := by
  induction catalog with
  | nil => simp [selectCommand]
  | cons head tail ih =>
    simp only [selectCommand]
    cases hs : selectCommand words tail with
    | none =>
      simp only [hs] at ih
      by_cases hm : commandMatches words head
      · simp only [commandMatches] at hm
        simp only [hm, ↓reduceIte]
        refine ⟨by simp, hm, ?_⟩
        intro other hmem hmatch
        simp only [List.mem_cons] at hmem
        rcases hmem with rfl | hmem
        · exact Nat.le_refl _
        · exact False.elim (ih other hmem hmatch)
      · simp only [commandMatches] at hm
        simp only [hm, ↓reduceIte]
        intro other hmem hmatch
        simp only [List.mem_cons] at hmem
        rcases hmem with rfl | hmem
        · exact hm hmatch
        · exact ih other hmem hmatch
    | some best =>
      simp only [hs] at ih
      rcases ih with ⟨hbest, hmatch, hmax⟩
      by_cases hm : commandMatches words head
      · simp only [commandMatches] at hm
        simp only [hm, ↓reduceIte]
        by_cases hlen : best.length < head.length
        · simp only [hlen, ↓reduceIte]
          refine ⟨by simp, hm, ?_⟩
          intro other hmem hother
          simp only [List.mem_cons] at hmem
          rcases hmem with rfl | hmem
          · exact Nat.le_refl _
          · exact Nat.le_trans (hmax other hmem hother) (Nat.le_of_lt hlen)
        · simp only [hlen, ↓reduceIte]
          refine ⟨by simp [hbest], hmatch, ?_⟩
          intro other hmem hother
          simp only [List.mem_cons] at hmem
          rcases hmem with rfl | hmem
          · exact Nat.le_of_not_gt hlen
          · exact hmax other hmem hother
      · simp only [commandMatches] at hm
        simp only [hm, ↓reduceIte]
        refine ⟨by simp [hbest], hmatch, ?_⟩
        intro other hmem hother
        simp only [List.mem_cons] at hmem
        rcases hmem with rfl | hmem
        · exact False.elim (hm hother)
        · exact hmax other hmem hother

/-- Binary projection of JSON containers. A branch represents either two
array elements or two object descendants; keys and scalar kinds other than
strings are outside this projection. -/
inductive RedactionTree where
  | scalar
  | string (value : String)
  | branch (left right : RedactionTree)

def redactTree (clean : String → String) : RedactionTree → RedactionTree
  | .scalar => .scalar
  | .string value => .string (clean value)
  | .branch left right => .branch (redactTree clean left) (redactTree clean right)

def noKeyLeaf (key : String) : RedactionTree → Prop
  | .scalar => True
  | .string value => value ≠ key
  | .branch left right => noKeyLeaf key left ∧ noKeyLeaf key right

/-- If the concrete leaf scrubber does not return the active key, recursive
container traversal cannot retain a leaf equal to it. This assumption is
necessary: the literal replacement marker itself may equal the active key. -/
theorem recursive_redaction_no_active_key_leaf (key : String) (clean : String → String)
    (hclean : ∀ value, clean value ≠ key) (tree : RedactionTree) :
    noKeyLeaf key (redactTree clean tree) := by
  induction tree with
  | scalar => trivial
  | string value => exact hclean value
  | branch left right hl hr => exact ⟨hl, hr⟩

/-- Issued-secret behavior for a string leaf named token or signing_secret.
The adapter restricts the leaf value to a synthetic issued secret and projects
whether it equals the active input key. -/
def issuedSecret (operation : String) (success redactIssued : Bool)
    (field : String) (activeMatches : Bool) : String :=
  if success && !redactIssued && !activeMatches &&
      ((operation == "api-keys create" && field == "token") ||
       (operation == "webhooks create" && field == "signing_secret")) then
    if field == "token" then "re_issued" else "whsec_issued"
  else "[REDACTED]"

theorem issued_active_key_redacted (operation : String) (success redactIssued : Bool)
    (field : String) :
    issuedSecret operation success redactIssued field true = "[REDACTED]" := by
  simp [issuedSecret]

/-- Qualified to the issued-secret projection; this is not a proof about all
    occurrences handled by Rust's recursive redaction. -/
theorem redact_removes_api_keys (operation : String) (success redactIssued : Bool)
    (field : String) : issuedSecret operation success redactIssued field true = "[REDACTED]" :=
  issued_active_key_redacted operation success redactIssued field

theorem failed_issuance_redacted (operation : String) (redactIssued : Bool)
    (field : String) (activeMatches : Bool) :
    issuedSecret operation false redactIssued field activeMatches = "[REDACTED]" := by
  simp [issuedSecret]

/-- Bounded fixture: a nonempty digit-only active key surrounded by x and y,
or the key `key` represented by percent-encoded bytes. -/
def redactExact (secret : String) (encoded : Bool) : String :=
  let input := if encoded then "x%6B%65%79y" else "x" ++ secret ++ "y"
  let needle := if encoded then "%6B%65%79" else secret
  if secret.isEmpty then input else input.replace needle "[REDACTED]"

/-- The differential email fixture covers empty input and strings with a
    non-whitespace character; the full provider validation has more branches.
    Recipients carrying CR or LF (header injection) or longer than 254 bytes
    are rejected (architect D-P9-MSG-HARDEN). -/
def emailFixtureAccepted (recipient : String) : Bool :=
  recipient != "" && !recipient.toList.contains '\r' && !recipient.toList.contains '\n' &&
    recipient.utf8ByteSize ≤ 254

theorem email_fixture_rejects_crlf (pre post : String) :
    emailFixtureAccepted (pre ++ "\r" ++ post) = false ∧
    emailFixtureAccepted (pre ++ "\n" ++ post) = false := by
  constructor <;> simp [emailFixtureAccepted, String.toList_append]

theorem email_fixture_rejects_overlength (r : String) (h : 254 < r.utf8ByteSize) :
    emailFixtureAccepted r = false := by
  simp [emailFixtureAccepted]; intros; omega

/-- Parsed object projection used by the validator. `none` represents a
missing or non-string field, and a `none` recipient is a non-string JSON value.
The non-null flags preserve Rust's presence checks for template and body. -/
structure EmailInput where
  sender : Option String
  recipients : Option (List (Option String))
  subject : Option String
  templateNonNull : Bool
  htmlNonNull : Bool
  textNonNull : Bool

def nonblank (value : Option String) : Bool :=
  value.any fun text => !text.trimAscii.toString.isEmpty

/-- This models the structural checks; ASCII trimming is an explicit domain
restriction because Rust's `str::trim` also recognizes Unicode whitespace. -/
def validateEmailAscii (email : EmailInput) : Bool :=
  nonblank email.sender &&
    (match email.recipients with
    | none => false
    | some recipients =>
      recipients.length ≤ 50 && recipients.all Option.isSome &&
        recipients.any nonblank) &&
    (email.templateNonNull ||
      (nonblank email.subject && (email.htmlNonNull || email.textNonNull)))

/-- Multipart metadata is copied verbatim, including quotes and newlines. -/
def csvFieldPart (value : String) : String :=
  "--BOUNDARY\r\nContent-Disposition: form-data; name=\"column_map\"\r\n\r\n" ++ value ++ "\r\n"

/-- The provider preserves the supplied metadata field verbatim; CSV escaping
    for this field is pending D-P9-PLUGLEAN-RATIFY. -/
theorem csv_metadata_value_is_verbatim (value : String) :
    csvFieldPart value =
      "--BOUNDARY\r\nContent-Disposition: form-data; name=\"column_map\"\r\n\r\n" ++ value ++ "\r\n" := rfl

/-- Provider write-tier operation names, HTTP methods and endpoint templates. -/
def writerOperations : List (String × String × String) := [
  ("emails send", "POST", "emails"),
  ("emails batch", "POST", "emails/batch"),
  ("emails update", "PATCH", "emails/{id}"),
  ("emails cancel", "POST", "emails/{id}/cancel"),
  ("domains create", "POST", "domains"),
  ("domains update", "PATCH", "domains/{id}"),
  ("domains verify", "POST", "domains/{id}/verify"),
  ("domains remove", "DELETE", "domains/{id}"),
  ("domains claim create", "POST", "domains/claim"),
  ("domains claim verify", "POST", "domains/{domain-id}/claim/verify"),
  ("api-keys create", "POST", "api-keys"),
  ("api-keys remove", "DELETE", "api-keys/{id}"),
  ("segments create", "POST", "segments"),
  ("segments remove", "DELETE", "segments/{id}"),
  ("audiences create", "POST", "audiences"),
  ("audiences remove", "DELETE", "audiences/{id}"),
  ("contacts create", "POST", "contacts"),
  ("contacts update", "PATCH", "contacts/{id}"),
  ("contacts remove", "DELETE", "contacts/{id}"),
  ("contacts topics update", "PATCH", "contacts/{contact-id}/topics"),
  ("contacts segments add", "POST", "contacts/{contact-id}/segments/{segment-id}"),
  ("contacts segments remove", "DELETE", "contacts/{contact-id}/segments/{segment-id}"),
  ("contact-properties create", "POST", "contact-properties"),
  ("contact-properties update", "PATCH", "contact-properties/{id}"),
  ("contact-properties remove", "DELETE", "contact-properties/{id}"),
  ("contacts imports create", "POST", "contacts/imports"),
  ("broadcasts create", "POST", "broadcasts"),
  ("broadcasts update", "PATCH", "broadcasts/{id}"),
  ("broadcasts send", "POST", "broadcasts/{id}/send"),
  ("broadcasts cancel", "POST", "broadcasts/{id}/cancel"),
  ("broadcasts remove", "DELETE", "broadcasts/{id}"),
  ("templates create", "POST", "templates"),
  ("templates update", "PATCH", "templates/{id}"),
  ("templates publish", "POST", "templates/{id}/publish"),
  ("templates duplicate", "POST", "templates/{id}/duplicate"),
  ("templates remove", "DELETE", "templates/{id}"),
  ("topics create", "POST", "topics"),
  ("topics update", "PATCH", "topics/{id}"),
  ("topics remove", "DELETE", "topics/{id}"),
  ("webhooks create", "POST", "webhooks"),
  ("webhooks update", "PATCH", "webhooks/{id}"),
  ("webhooks remove", "DELETE", "webhooks/{id}"),
  ("events create", "POST", "events"),
  ("events update", "PATCH", "events/{id}"),
  ("events remove", "DELETE", "events/{id}"),
  ("events send", "POST", "events/send"),
  ("automations create", "POST", "automations"),
  ("automations update", "PATCH", "automations/{id}"),
  ("automations stop", "POST", "automations/{id}/stop"),
  ("automations remove", "DELETE", "automations/{id}"),
  ("oauth-grants revoke", "DELETE", "oauth/grants/{id}"),
  ("suppressions add", "POST", "suppressions"),
  ("suppressions remove", "DELETE", "suppressions/{id}"),
  ("suppressions batch add", "POST", "suppressions/batch/add"),
  ("suppressions batch remove", "POST", "suppressions/batch/remove")]

theorem writer_operations_not_get :
    writerOperations.all (fun operation => operation.2.1 != "GET") = true := by
  decide

end NokoSpec.Plugins.Messaging.Resend
