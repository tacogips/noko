import Std

/-! Instagram decisions; cryptography and syntax parsing are projected. -/
namespace NokoSpec.Plugins.Social.Instagram

def safeCursor (cursor : String) : Bool :=
  !cursor.isEmpty && cursor.toList.all (fun c =>
    (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
    (c >= '0' && c <= '9') || c == '_' || c == '=' || c == '-')

theorem cursor_charset_safe (cursor : String) (h : safeCursor cursor = true) :
    cursor.toList.all (fun c =>
      (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
      (c >= '0' && c <= '9') || c == '_' || c == '=' || c == '-') = true := by
  simp_all [safeCursor, Bool.and_eq_true]

def challengeResponse (mode expected supplied : String) : Bool :=
  mode == "subscribe" && !expected.isEmpty && expected == supplied

theorem challenge_requires_subscribe_mode_and_equal_token (mode expected supplied : String)
    (h : challengeResponse mode expected supplied = true) :
    mode = "subscribe" ∧ expected = supplied := by
  simp_all [challengeResponse, Bool.and_eq_true]

def signatureAllowed (signature : String) (bodySize : Nat) (macOk : Bool) : Bool :=
  signature.startsWith "sha256=" && signature.utf8ByteSize == 71 &&
  (String.ofList (signature.toList.drop 7)).toList.all (fun c =>
    (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) &&
  bodySize <= 1048576 && macOk

theorem webhook_bad_or_missing_signature_rejected (s : String) (n : Nat) :
    signatureAllowed s n false = false := by simp [signatureAllowed]

theorem webhook_sig_requires_sha256_prefix (s : String) (n : Nat) (ok : Bool)
    (h : signatureAllowed s n ok = true) : s.startsWith "sha256=" = true := by
  simp_all [signatureAllowed, Bool.and_eq_true]

def messagingAllowed (login : String) (privateReply : Bool) (scopes features : List String)
    (humanAgent : Bool) : Bool :=
  let required := if login == "instagram" then
    if privateReply then ["instagram_business_basic", "instagram_business_manage_comments"]
    else ["instagram_business_basic", "instagram_business_manage_messages"]
  else if privateReply then ["instagram_basic", "instagram_manage_comments", "pages_read_engagement"]
  else ["instagram_basic", "instagram_manage_messages", "pages_manage_metadata"]
  required.all scopes.contains && (!humanAgent || features.contains "human_agent")

theorem messaging_requires_scope_and_feature (login : String) (p : Bool) (s f : List String)
    (h : messagingAllowed login p s f true = true) : f.contains "human_agent" = true := by
  simp_all [messagingAllowed, Bool.and_eq_true]

theorem messaging_required_scopes (login : String) (p : Bool) (s f : List String) (human : Bool)
    (h : messagingAllowed login p s f human = true) :
    (if login == "instagram" then
      if p then ["instagram_business_basic", "instagram_business_manage_comments"]
      else ["instagram_business_basic", "instagram_business_manage_messages"]
    else if p then ["instagram_basic", "instagram_manage_comments", "pages_read_engagement"]
      else ["instagram_basic", "instagram_manage_messages", "pages_manage_metadata"]).all s.contains = true := by
  simp_all [messagingAllowed, Bool.and_eq_true]

def confirmationAllowed (confirmed : Bool) : Bool := confirmed


def jsonAllowed (byteCount : Nat) (syntaxValid : Bool) : Bool := byteCount <= 262144 && syntaxValid

theorem json_size_capped (n : Nat) (valid : Bool) (h : jsonAllowed n valid = true) : n ≤ 262144 := by
  simp_all [jsonAllowed, Bool.and_eq_true]

def readerProfileAllowed (accessMode : String) : Bool := accessMode == "read"

theorem reader_profile_cannot_mutate (mode : String) (h : mode ≠ "read") :
    readerProfileAllowed mode = false := by simp [readerProfileAllowed, h]

def identifierAllowed (identifier : String) : Bool :=
  !identifier.isEmpty && identifier.toList.all (fun c =>
    (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
    (c >= '0' && c <= '9') || c == '_' || c == '-')

theorem identifier_charset_safe (id : String) (h : identifierAllowed id = true) :
    id.toList.all (fun c =>
      (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
      (c >= '0' && c <= '9') || c == '_' || c == '-') = true := by
  simp_all [identifierAllowed, Bool.and_eq_true]

def pagingAllowed (limit : Nat) : Bool := limit > 0 && limit <= 4294967295

theorem paging_bounds (limit : Nat) (h : pagingAllowed limit = true) :
    0 < limit ∧ limit ≤ 4294967295 := by simp_all [pagingAllowed, Bool.and_eq_true]

def duplicateOptionsAllowed (count : Nat) : Bool := count <= 1

theorem duplicate_cli_option_rejected (count : Nat) (h : 1 < count) :
    duplicateOptionsAllowed count = false := by simp [duplicateOptionsAllowed, Nat.not_le_of_gt h]

/-- URI admission modeled over the textual URL forms used by this slice. -/
def ruploadAllowed (raw : String) : Bool :=
  raw.startsWith "https://" &&
  (((String.ofList (raw.toList.drop 8)).splitOn "/").head!).toLower == "rupload.facebook.com" &&
  !(raw.contains '?') && !(raw.contains '#')

theorem rupload_uri_host_and_scheme_pinned (raw : String) (h : ruploadAllowed raw = true) :
    raw.startsWith "https://" = true ∧
    (((String.ofList (raw.toList.drop 8)).splitOn "/").head!).toLower = "rupload.facebook.com" := by
  simp_all [ruploadAllowed, Bool.and_eq_true]

/-- Single-token case of the length-sorted replacement routine. -/
def redactSingle (message secret : String) : String :=
  if secret.isEmpty then message else message.replace secret "[REDACTED]"

def writerPreflight (command : List String) (offline confirmed : Bool) : String :=
  if command == ["config", "validate"] || (command == ["doctor"] && offline) then "diagnostic"
  else if ["publish", "upload", "moderate", "send", "template", "ice-breakers",
           "persistent-menu", "shopping"].contains command.head! then
    if confirmed then "mutation" else "confirmation"
  else "unsupported"

theorem every_mutation_requires_confirmation (command : List String) (offline : Bool) :
    writerPreflight command offline false ≠ "mutation" := by
  simp [writerPreflight]
  split <;> simp_all
  split <;> simp_all

def readerPreflight (command : List String) (offline : Bool) : Bool :=
  command == ["config", "validate"] || (command == ["doctor"] && offline) ||
  ["accounts", "publishing-limit", "live-media", "tagged-media", "account", "media",
   "comments", "insights", "stories", "oembed", "hashtags", "mentions", "shopping",
   "messaging"].contains command.head!

def mutationAllowed (command : List String) : Bool :=
  match command with
  | kind :: action :: target :: rest =>
    let needsRecipient := (kind, action) ∈ [("send", "quick-replies"), ("template", "button")]
    let noInput := (kind, action) == ("moderate", "delete")
    let supported := [("publish", "create"), ("publish", "publish"), ("moderate", "reply"),
      ("moderate", "hide"), ("moderate", "delete"), ("send", "message"),
      ("send", "quick-replies"), ("template", "button"), ("ice-breakers", "set"),
      ("persistent-menu", "set"), ("shopping", "tags"), ("shopping", "appeal")].contains (kind, action)
    supported && !target.isEmpty &&
      if needsRecipient then rest.length == 2 && !(rest.head!).isEmpty
      else if noInput then rest.isEmpty else rest.length == 1
  | _ => false

def readPlanAllowed (identifier : String) (cursor : Option String) : Bool :=
  identifierAllowed identifier && cursor.all safeCursor

def subscriptionAllowed (account token : String) (fields : Option (List String)) : Bool :=
  let safe := fun (s : String) => !s.isEmpty && s.toList.all (fun c =>
    (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
    (c >= '0' && c <= '9') || c == '_')
  safe account && !token.isEmpty &&
    match fields with
    | none => true
    | some fs => !fs.isEmpty && fs.all safe

def configSecretAllowed (value : String) : Bool :=
  (value.startsWith "env:" && value.utf8ByteSize > 4) ||
  (value.startsWith "kinko:" && value.utf8ByteSize > 6)

/-- Product-tags schema projection with absent coordinates and ASCII IDs. -/
def productTagsAllowed (count : Nat) (productId : String) (unknownOuter unknownItem : Bool) : Bool :=
  count >= 1 && count <= 5 && !productId.trimAscii.toString.isEmpty && !unknownOuter && !unknownItem

theorem schema_rejects_unknown_fields (n : Nat) (id : String) (outer inner : Bool)
    (h : productTagsAllowed n id outer inner = true) : outer = false ∧ inner = false := by
  simp_all [productTagsAllowed, Bool.and_eq_true]

def readDecodeAllowed (syntaxValid isObject hasError : Bool) : Bool :=
  syntaxValid && isObject && !hasError

/-- A conservative relative-path grammar, together with the known HTTP defect. -/
private def graphSafePath (path : String) : Bool :=
  !path.isEmpty && (path.splitOn "/").all (fun segment =>
    !segment.isEmpty && segment.toList.all (fun c =>
      (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
      (c >= '0' && c <= '9') || c == '_' || c == '-'))

def graphScheme (instagram : Bool) (path : String) : Option (String × String × String) :=
  let host := if instagram then "graph.instagram.com" else "graph.facebook.com"
  -- An absolute `http://` path is rejected: the Rust builder requires the
  -- https scheme, no port and no userinfo (architect D-P9-IG-HTTPS).
  if graphSafePath path || path == "me/%2F" then some ("https", host, "/v26.0/" ++ path)
  else none

theorem graph_origin_pinned (instagram : Bool) (path scheme host resultPath : String)
    (h : graphScheme instagram path = some (scheme, host, resultPath)) :
    scheme = "https" ∧ host = (if instagram then "graph.instagram.com" else "graph.facebook.com") ∧
    ∃ suffix, resultPath = "/v26.0/" ++ suffix := by
  cases instagram <;> simp only [graphScheme, Bool.false_eq_true, ite_false, ite_true] at h ⊢ <;>
    split at h <;> simp_all <;> exact ⟨path, h.2.2.symm⟩

def authenticatedDecodeAllowed (signature : String) (bodySize : Nat)
    (macOk secretNonempty decoded : Bool) : Bool :=
  secretNonempty && signatureAllowed signature bodySize macOk && decoded

/-- Delete-comment service path for an empty object payload. -/
def deleteRequestPath (target : String) (payloadEmpty : Bool) : Option String :=
  if identifierAllowed target && payloadEmpty then some ("/v26.0/" ++ target) else none

/-- Fixed valid entries with variable count and unknown-key injection. -/
def schemaListAllowed (schema : String) (count : Nat) (unknownOuter unknownItem : Bool) : Bool :=
  let max := if schema == "quick_replies" then 13 else if schema == "ice_breakers" then 4
    else if schema == "button_template" || schema == "persistent_menu" then 3 else 0
  count >= 1 && count <= max && !unknownOuter && !unknownItem

/-- Credential decision for a single scalar profile and optional duplicate. -/
def configProfileAllowed (id provider accessMode secretRef : String)
    (duplicateId unknownKey : Bool) : Bool :=
  !id.isEmpty && provider == "meta-instagram" && (accessMode == "read" || accessMode == "write") &&
  configSecretAllowed secretRef && !duplicateId && !unknownKey

/-- Media plan preserves a validated identifier and form-encodes cursor equals signs. -/
def readMediaPath (identifier : String) (cursor : Option String) : Option String :=
  if readPlanAllowed identifier cursor then
    some (identifier ++ "/media" ++ match cursor with
      | none => ""
      | some c => "?after=" ++ c.replace "=" "%3D")
  else none

/-- Flat and changes-array webhook shape decisions with a present field/value. -/
def webhookDecodeAllowed (shape field : String) (valueObject : Bool) : Bool :=
  (shape == "single" || shape == "array") && (field != "story_insights" || valueObject)

theorem path_segments_encoded (id cursor : String) (h : readPlanAllowed id (some cursor) = true) :
    readMediaPath id (some cursor) = some (id ++ "/media" ++ ("?after=" ++ cursor.replace "=" "%3D")) := by
  simp [readMediaPath, h, String.append_assoc]

/-- Paths for non-messaging service operations with valid fixed payloads. -/
def servicePath (operation target : String) : Option String :=
  let suffix := if operation == "create" || operation == "resumable" then some "/media"
    else if operation == "publish" then some "/media_publish"
    else if operation == "reply" then some "/replies"
    else if operation == "mention" then some "/mentions"
    else if operation == "appeal" then some "/product_appeal"
    else if ["send", "privateReply", "react", "senderAction"].contains operation then some "/messages"
    else if operation == "uploadAttachment" then some "/message_attachments"
    else if operation == "profile" then some "/messenger_profile"
    else if operation == "productTags" then some "/product_tags"
    else if ["hide", "unhide", "comments", "delete"].contains operation then some ""
    else none
  if identifierAllowed target then suffix.map (fun s => "/v26.0/" ++ target ++ s) else none

/-- Profile lookup prefers an explicit ID, then a configured default, then first. -/
def configProfileSelect (ids modes : List String) (defaultId selectedId : Option String)
    (mode : String) : String :=
  let profiles := ids.zip modes
  let chosen := match selectedId.orElse (fun _ => defaultId) with
    | some id => profiles.find? (fun (p : String × String) => p.1 == id)
    | none => profiles.head?
  match chosen with
  | none => "CONFIG_INVALID"
  | some p => if p.2 == mode then "ok" else "CAPABILITY_DENIED"

/-- Sequential longest-first token replacement, including repeated occurrences. -/
def redactTokens (message : String) (secrets : List String) : String :=
  let ordered := secrets.mergeSort (fun a b => a.utf8ByteSize >= b.utf8ByteSize)
  ordered.foldl (fun output secret => if secret.isEmpty then output else output.replace secret "[REDACTED]") message

/-- All ReaderService::plan operations and their fixed edge paths. -/
def readPlanPath (operation identifier : String) (cursor : Option String) : Option String :=
  let edge := if operation == "account" then some ""
    else if operation == "media" then some "/media"
    else if operation == "comments" then some "/comments"
    else if operation == "insights" then some "/insights"
    else if operation == "stories" then some "/stories"
    else if operation == "oembed" then some "/oembed"
    else if operation == "hashtags" then some "/recent_media"
    else if operation == "mentions" then some "/mentioned_media"
    else if operation == "shopping" then some "/product_tags"
    else if operation == "messaging" then some "/conversations"
    else none
  if readPlanAllowed identifier cursor then
    edge.map (fun e => identifier ++ e ++ match cursor with
      | none => ""
      | some c => "?after=" ++ c.replace "=" "%3D")
  else none

end NokoSpec.Plugins.Social.Instagram
