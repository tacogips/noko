import NokoSpec.Plugins.Google.GmailMessages
import NokoSpec.Plugins.Google.GmailTier

namespace NokoSpec.Plugins.Google.GmailMailbox

open NokoSpec.Plugins.Google.GmailMessages

/-- The existing transaction projection reaches a fixed point after recovery. -/
theorem recover_idempotent (s : NokoSpec.Plugins.Google.GmailTier.TxnState) :
    NokoSpec.Plugins.Google.GmailTier.recoverTxn
      (NokoSpec.Plugins.Google.GmailTier.recoverTxn s) =
      NokoSpec.Plugins.Google.GmailTier.recoverTxn s :=
  NokoSpec.Plugins.Google.GmailTier.recoverTxn_idempotent s

/-- In the transaction projection, a committed replacement retains the new
    token. This does not establish filesystem identity or journal validity. -/
theorem recover_never_loses_committed_token
    (s : NokoSpec.Plugins.Google.GmailTier.TxnState)
    (op : s.op = .replace) (phase : s.phase = .applied ∨ s.phase = .cleaned) :
    (NokoSpec.Plugins.Google.GmailTier.recoverTxn s).live = .new := by
  cases s with
  | mk operation stage live backup =>
    cases operation <;> cases stage <;>
      simp_all [NokoSpec.Plugins.Google.GmailTier.recoverTxn]

/-- An accepted abstract preflight decision never exceeds its request budget. -/
theorem prepare_budget_never_exceeded (syntaxValid : Bool)
    (mode : NokoSpec.Plugins.Google.GmailTier.GmailMode)
    (ops : List NokoSpec.Plugins.Google.GmailTier.GmailOpKind) (requests : Nat)
    (h : NokoSpec.Plugins.Google.GmailTier.preflightDecision syntaxValid mode ops requests = .ok) :
    requests ≤ 1000 := by
  by_cases over : requests > 1000
  · simp only [NokoSpec.Plugins.Google.GmailTier.preflightDecision, over, ite_true] at h
    split at h <;> simp_all
    split at h <;> simp_all
  · exact Nat.le_of_not_gt over

/-- The successful body of a bounded GET consists of all received chunks;
    cancellation or an excessive accumulated size rejects the response. -/
def boundedGet (cancelled : Bool) (limit : Nat) (chunks : List (List UInt8)) :
    Option (List UInt8) :=
  let body := chunks.flatten
  if !cancelled && body.length ≤ limit then some body else none

theorem bounded_get_body_limit (cancelled : Bool) (limit : Nat)
    (chunks : List (List UInt8)) (body : List UInt8)
    (h : boundedGet cancelled limit chunks = some body) : body.length ≤ limit := by
  simp only [boundedGet] at h
  split at h
  · rename_i accepted
    simp only [Option.some.injEq] at h
    subst body
    simp_all
  · simp at h

/-- Public Gmail JSON requests use a fixed 32 MiB response limit.  The
    relational oracle supplies valid JSON of the given byte length. -/
def fixedGetAccepted (length : Nat) (cancelled : Bool) : Bool :=
  !cancelled && length ≤ 32 * 1024 * 1024

/-- The labels protected from deletion by the mailbox planner. -/
def systemLabel (id : String) : Bool :=
  ["INBOX", "SPAM", "TRASH", "UNREAD", "STARRED", "IMPORTANT", "SENT",
   "DRAFT", "CHAT", "ALL_MAIL", "CATEGORY_PERSONAL", "CATEGORY_SOCIAL",
   "CATEGORY_PROMOTIONS", "CATEGORY_UPDATES", "CATEGORY_FORUMS",
   "CATEGORY_PURCHASES", "CATEGORY_RESERVATIONS"].contains id

/-- The private confirmation helper accepts only an explicit true value. -/
def confirm (value : Option Bool) : Bool := value == some true

/-- Validation performed on a present array by the mailbox ids helper. -/
def validIds (ids : List String) (max : Nat) (required : Bool) : Bool :=
  ids.length <= max && (!required || !ids.isEmpty) &&
    ids.all validIdText && ids.eraseDups.length == ids.length

/-- Batch operations put the entire validated id list in one request body. -/
private def batchIds (ids : List String) : Option (List String) :=
  if validIds ids 1000 true then some ids else none

theorem segments_bounded_and_cover_ids (ids output : List String)
    (h : batchIds ids = some output) : output = ids ∧ output.length ≤ 1000 := by
  unfold batchIds at h
  split at h
  next accepted =>
    simp only [Option.some.injEq] at h
    subst output
    simp only [validIds, Bool.and_eq_true, decide_eq_true_eq] at accepted
    exact ⟨rfl, accepted.1.1.1⟩
  next => simp at h

/-- Label lists on modify requests must each be bounded and disjoint. -/
private def validLabelBody (add remove : List String) : Bool :=
  validIds add 100 false && validIds remove 100 false &&
    !add.any (fun id => remove.contains id)

/-- Acceptance of the mailbox planner for well-typed arguments. The label
    argument is a JSON object and all array fields are present. -/
def planMailboxAccepted (operation id : String) (ids add remove : List String)
    (confirmed : Bool) : Bool :=
  if operation == "modifyMessageLabels" || operation == "modifyThreadLabels" then
    validIdText id && validLabelBody add remove
  else if operation == "batchModifyMessageLabels" then
    validLabelBody add remove && validIds ids 1000 true
  else if operation == "trashMessage" || operation == "untrashMessage" ||
      operation == "trashThread" || operation == "untrashThread" then
    validIdText id
  else if operation == "deleteMessage" || operation == "deleteThread" then
    confirmed && validIdText id
  else if operation == "batchDeleteMessages" then
    confirmed && validIds ids 1000 true
  else if operation == "createLabel" then true
  else if operation == "updateLabel" then validIdText id && !systemLabel id
  else if operation == "deleteLabel" then validIdText id && !systemLabel id
  else false

/-- Type-level rejection for the selected mailbox and ingest argument fields.
    Other fields in these oracle cases are held valid. -/
def malformedPlannerRejected (kind : String) (wellTyped : Bool) : Bool :=
  (kind == "mailboxId" || kind == "mailboxIds" || kind == "mailboxLabels" ||
    kind == "ingestFile" || kind == "ingestThread" || kind == "ingestLabels") && !wellTyped

/-- Expected observations from the isolated read containment fixtures. -/
def readOutcome (scenario : String) : String :=
  if scenario == "normal" then "inspected"
  else if scenario == "symlink" || scenario == "outside" then "rejected"
  else if scenario == "oversizedPdf" then "skipped_too_large"
  else "invalid"

/-- An output path is described by its root-relative components and the
    filesystem observations made while resolving them. Parent components are
    rejected, as are absolute paths and symlinks at any component. -/
structure ReadPath where
  root : String
  components : List String
  absolute : Bool
  symlinks : List Bool
  isPdf : Bool
  size : Nat
  pdfBound : Nat

def insideRoot (p : ReadPath) : Bool :=
  !p.root.isEmpty && !p.absolute && p.components.all (fun c =>
    !c.isEmpty && c != "." && c != ".." && !c.contains '/')

def readPathAccepted (p : ReadPath) : Bool :=
  insideRoot p && p.symlinks.length == p.components.length &&
    p.symlinks.all (fun link => !link) && (!p.isPdf || p.size ≤ p.pdfBound)

theorem read_output_contained_no_symlink (p : ReadPath)
    (h : readPathAccepted p = true) :
    insideRoot p = true ∧ p.symlinks.length = p.components.length ∧
    (∀ link ∈ p.symlinks, link = false) ∧
    (p.isPdf = true → p.size ≤ p.pdfBound) := by
  simp only [readPathAccepted, Bool.and_eq_true, beq_iff_eq,
    List.all_eq_true, Bool.or_eq_true, decide_eq_true_eq] at h
  refine ⟨h.1.1.1, h.1.1.2, ?_, ?_⟩
  · intro link member
    have hl := h.1.2 link member
    cases link <;> simp_all
  intro pdf
  simpa [pdf] using h.2

/-- The planner's deleteLabel branch rejects system labels unconditionally. -/
def canDeleteLabel (id : String) : Bool := validIdText id && !systemLabel id

theorem system_labels_cannot_be_deleted (id : String)
    (h : systemLabel id = true) : canDeleteLabel id = false := by
  simp [canDeleteLabel, h]

/-- Updates and deletions both reject system labels, regardless of confirmation. -/
def planLabel (_update : Bool) (id : String) : Bool :=
  validIdText id && !systemLabel id

/-- Confirmation does not permit mutation of system labels. -/
def confirmedLabelPolicy (_update : Bool) (id : String) (_confirmed : Bool) : Bool :=
  validIdText id && !systemLabel id

theorem confirmed_policy_protects_system_labels (update : Bool) (id : String)
    (confirmed : Bool) (h : systemLabel id = true) :
    confirmedLabelPolicy update id confirmed = false := by
  simp [confirmedLabelPolicy, h]

theorem system_labels_never_mutated_without_confirm (id : String)
    (h : systemLabel id = true) : planLabel false id = false := by
  simp [planLabel, h]

#guard !planLabel true "INBOX"

/-- Identifier checks on the ingest planner when all other inputs, including
    the in-memory RFC822 file, are valid. -/
def ingestIdsAccepted (thread : Option String) (labels : List String) : Bool :=
  (match thread with | none => true | some id => validIdText id) &&
    labels.all validIdText

/-- Ingesting a synthetic file with a known length and optional header/body
    separator, holding optional query parameters absent. -/
def ingestFileOutcome (operation : String) (thread : Option String) (labels : List String)
    (length : Nat) (separator : Bool) : String :=
  if !(operation == "insertMessage" || operation == "importMessage") ||
      !ingestIdsAccepted thread labels || length > 25 * 1024 * 1024 ||
      !separator || length < 4 then "rejected"
  else if length ≤ 5 * 1024 * 1024 then "json" else "upload"

theorem ingest_rejects_invalid_ids (thread : Option String) (labels : List String)
    (h : ingestIdsAccepted thread labels = true) :
    (∀ id, thread = some id → validIdText id = true) ∧
      (∀ id ∈ labels, validIdText id = true) := by
  simp only [ingestIdsAccepted, Bool.and_eq_true, List.all_eq_true] at h
  constructor
  · intro id hi
    subst thread
    exact h.1
  · exact h.2

#guard systemLabel "INBOX"
#guard !canDeleteLabel "INBOX"
#guard validIds ["one"] 1000 true
#guard !validIds ["one", "one"] 1000 true

/-- Gmail's 403 response is rate limited only for a nonempty list of
    exclusively recognized rate-limit reasons. -/
def rateLimitReason (reason : String) : Bool :=
  reason == "rateLimitExceeded" || reason == "userRateLimitExceeded"

def rateLimited403 (reasons : List String) : Bool :=
  !reasons.isEmpty && reasons.all rateLimitReason

theorem rate_limited_only_if_all_reasons_qualify (reasons : List String)
    (h : rateLimited403 reasons = true) :
    reasons ≠ [] ∧ ∀ reason ∈ reasons, rateLimitReason reason = true := by
  simp only [rateLimited403, Bool.and_eq_true, List.all_eq_true] at h
  exact ⟨by simpa using h.1, h.2⟩

#guard rateLimited403 ["rateLimitExceeded", "insufficientPermissions"] == false

end NokoSpec.Plugins.Google.GmailMailbox
