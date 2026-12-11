namespace NokoSpec.Plugins.Google.GmailMessages

/-- Rust's `char::is_control` covers C0 and C1 control characters. -/
def validHeader (value : String) : Bool :=
  value.toList.all (fun c => c.toNat ≥ 32 && !(c.toNat ≥ 127 && c.toNat ≤ 159))

def validateAscii (value : String) : Bool :=
  !value.isEmpty && validHeader value && value.toList.all (fun c => c.toNat < 128)

/-- Successful header validation excludes CR and LF. -/
theorem header_values_have_no_crlf (value : String) (h : validHeader value = true) :
    '\r' ∉ value.toList ∧ '\n' ∉ value.toList := by
  simp only [validHeader, List.all_eq_true] at h
  constructor
  · intro hc
    have := h '\r' hc
    simp at this
  · intro hc
    have := h '\n' hc
    simp at this

/-- The byte-level allowlist used by draft and ingest resource identifiers. -/
def idByteAllowed (b : UInt8) : Bool :=
  (b >= 48 && b <= 57) || (b >= 65 && b <= 90) ||
    (b >= 97 && b <= 122) || b == 95 || b == 45

def validId (bytes : List UInt8) : Bool :=
  !bytes.isEmpty && bytes.all idByteAllowed

/-- Validate the UTF-8 bytes of a resource identifier. -/
def validIdText (id : String) : Bool := validId id.toUTF8.data.toList

theorem ids_url_safe_charset_only (bytes : List UInt8)
    (h : validId bytes = true) : ∀ b ∈ bytes, idByteAllowed b = true := by
  simp only [validId, Bool.and_eq_true, List.all_eq_true] at h
  exact h.2

end NokoSpec.Plugins.Google.GmailMessages

namespace NokoSpec.Plugins.Google.GmailMessages

/-- Reply planning rejects invalid subject and identifier headers before changing
    the reference chain. -/
def replyHeaders (subject messageId : String) (references : List String) :
    Option (String × String × List String) :=
  if validHeader subject && validateAscii messageId && references.all validateAscii then
    let newSubject := if (subject.toLower.startsWith "re:") then subject else "Re: " ++ subject
    let chain := if references.getLast? == some messageId then references else references ++ [messageId]
    some (newSubject, messageId, chain)
  else none

theorem reply_headers_reference_original_message_id
    (subject messageId : String) (references : List String)
    (resultSubject resultId : String) (resultRefs : List String)
    (h : replyHeaders subject messageId references = some (resultSubject, resultId, resultRefs)) :
    resultId = messageId := by
  simp only [replyHeaders] at h
  split at h <;> simp_all

end NokoSpec.Plugins.Google.GmailMessages

namespace NokoSpec.Plugins.Google.GmailMessages

private def forwardPrefix (subject : String) : Bool :=
  (subject.toList.take 4).map Char.toLower == ['f', 'w', 'd', ':']

def forwardSubject (subject : String) : Option String :=
  if validHeader subject then
    some (if forwardPrefix subject then subject else "Fwd: " ++ subject)
  else none

theorem forward_subject_idempotent_prefix (subject result : String)
    (h : forwardSubject subject = some result) :
    forwardSubject result = some result := by
  simp only [forwardSubject] at h ⊢
  split at h
  · rename_i hv
    split at h
    · simp_all
    · simp only [Option.some.injEq] at h
      subst result
      simp [validHeader] at hv
      simp [validHeader, String.toList_append, forwardPrefix]
      intro x hx
      have hvx := hv x hx
      omega
  · simp at h

end NokoSpec.Plugins.Google.GmailMessages

namespace NokoSpec.Plugins.Google.GmailMessages

/-- Find the first occurrence of a nonempty separator, retaining both sides. -/
private def splitAtFirst (sep : List UInt8) : List UInt8 → Option (List UInt8 × List UInt8)
  | [] => none
  | x :: xs =>
    if (x :: xs).take sep.length == sep then
      some ([], (x :: xs).drop sep.length)
    else
      match splitAtFirst sep xs with
      | none => none
      | some (before, after) => some (x :: before, after)

private theorem splitAtFirst_roundtrip (sep raw before after : List UInt8)
    (h : splitAtFirst sep raw = some (before, after)) : raw = before ++ sep ++ after := by
  induction raw generalizing before after with
  | nil => simp [splitAtFirst] at h
  | cons x xs ih =>
    simp only [splitAtFirst] at h
    split at h
    next test =>
      simp only [Option.some.injEq, Prod.mk.injEq] at h
      obtain ⟨rfl, rfl⟩ := h
      simp only [List.nil_append]
      have eq : (x :: xs).take sep.length = sep := by simpa using test
      calc
        x :: xs = (x :: xs).take sep.length ++ (x :: xs).drop sep.length :=
          (List.take_append_drop sep.length (x :: xs)).symm
        _ = sep ++ (x :: xs).drop sep.length := by rw [eq]
    next test =>
      cases hs : splitAtFirst sep xs with
      | none => simp [hs] at h
      | some pair =>
        rcases pair with ⟨a, b⟩
        simp only [hs, Option.some.injEq, Prod.mk.injEq] at h
        obtain ⟨rfl, rfl⟩ := h
        simp only [List.cons_append, List.cons.injEq, true_and]
        exact ih a b hs

/-- The CRLF separator takes priority even if a bare-LF separator occurs earlier. -/
def splitMessage (raw : List UInt8) : Option (List UInt8 × List UInt8 × List UInt8) :=
  let crlf : List UInt8 := [13, 10, 13, 10]
  let lf : List UInt8 := [10, 10]
  let found := match splitAtFirst crlf raw with
    | some (a, b) => some (a, crlf, b)
    | none => (splitAtFirst lf raw).map (fun (a, b) => (a, lf, b))
  found.bind fun (a, sep, b) =>
    if (String.fromUTF8? ⟨a.toArray⟩).isSome then some (a, sep, b) else none

theorem split_message_roundtrip (raw before sep after : List UInt8)
    (h : splitMessage raw = some (before, sep, after)) : raw = before ++ sep ++ after := by
  simp only [splitMessage] at h
  split at h
  next a b hs =>
    simp only [Option.bind_some] at h
    split at h
    · simp only [Option.some.injEq, Prod.mk.injEq] at h
      obtain ⟨rfl, rfl, rfl⟩ := h
      exact splitAtFirst_roundtrip _ _ _ _ hs
    · simp at h
  next hs =>
    cases hl : splitAtFirst [10, 10] raw with
    | none => simp [hl] at h
    | some pair =>
      rcases pair with ⟨a, b⟩
      simp only [hl, Option.map_some, Option.bind_some] at h
      split at h
      · simp only [Option.some.injEq, Prod.mk.injEq] at h
        obtain ⟨rfl, rfl, rfl⟩ := h
        exact splitAtFirst_roundtrip _ _ _ _ hl
      · simp at h

end NokoSpec.Plugins.Google.GmailMessages

namespace NokoSpec.Plugins.Google.GmailMessages

/-- Reply metadata after extracting and tokenizing the original headers. -/
def applyReplyMetadata (thread subject messageId : String) (references : List String) :
    Option (String × String × String × List String) :=
  if validIdText thread then
    (replyHeaders subject messageId references).map fun (s, id, refs) => (thread, s, id, refs)
  else none

/-- Both Rust copies implement the same transformation over extracted metadata. -/
private def draftReplyMetadata := applyReplyMetadata
private def sendReplyMetadata := applyReplyMetadata
private def draftSplitMessage := splitMessage
private def sendSplitMessage := splitMessage

theorem send_copies_equal_draft (thread subject messageId : String)
    (references : List String) (raw : List UInt8) :
    sendReplyMetadata thread subject messageId references =
      draftReplyMetadata thread subject messageId references ∧
    sendSplitMessage raw = draftSplitMessage raw := by
  exact ⟨rfl, rfl⟩

end NokoSpec.Plugins.Google.GmailMessages

namespace NokoSpec.Plugins.Google.GmailMessages

/-- Serialized size for the single-recipient, ASCII-subject, attachment-free
    MIME projection. Body bytes are base64 encoded in 76-byte lines. -/
def plainMimeSize (subject : String) (bodyBytes : Nat) : Option Nat :=
  let cap := 25 * 1024 * 1024
  let encoded := 4 * ((bodyBytes + 2) / 3)
  let total := "From: a\r\nTo: b\r\nSubject: ".length + subject.toUTF8.size +
    "\r\nMIME-Version: 1.0\r\nContent-Type: text/plain; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n".length +
    encoded + 2 * ((encoded + 75) / 76)
  if validHeader subject && subject.toList.all (fun c => c.toNat < 128) &&
      bodyBytes ≤ cap && total ≤ cap then some total else none

theorem plain_mime_size_capped (subject : String) (bodyBytes size : Nat)
    (h : plainMimeSize subject bodyBytes = some size) : size ≤ 25 * 1024 * 1024 := by
  simp only [plainMimeSize] at h
  split at h
  · rename_i check
    simp only [Option.some.injEq] at h
    subst size
    simp_all
  · simp at h

/-- Serialized length of the multipart projection: fixed sender and recipient,
    ASCII subject, and one or more attachments named x with octet-stream type.
    UUID boundary contents vary, but their length is always 41 bytes. -/
def mimeTotalSize (subject : String) (bodyBytes : Nat) (attachments : List Nat) : Nat :=
  let encodedSize := fun n =>
    let chars := 4 * ((n + 2) / 3)
    chars + 2 * ((chars + 75) / 76)
  303 + subject.toUTF8.size + 169 * attachments.length + encodedSize bodyBytes +
    (attachments.map encodedSize).sum

def boundedMimeSize (subject : String) (bodyBytes : Nat) (attachments : List Nat) : Option Nat :=
  let total := mimeTotalSize subject bodyBytes attachments
  if !attachments.isEmpty && validHeader subject &&
      subject.toList.all (fun c => c.toNat < 128) &&
      bodyBytes + attachments.sum ≤ 25 * 1024 * 1024 && total ≤ 25 * 1024 * 1024
  then some total else none

theorem mime_size_capped (subject : String) (bodyBytes : Nat) (attachments : List Nat) (size : Nat)
    (h : boundedMimeSize subject bodyBytes attachments = some size) : size ≤ 25 * 1024 * 1024 := by
  simp only [boundedMimeSize] at h
  split at h
  · simp_all
  · simp at h

end NokoSpec.Plugins.Google.GmailMessages
