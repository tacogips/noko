/-! Admission decisions for bounded writes. The adapter supplies filesystem facts. -/
namespace NokoSpec.Plugins.Social.XWrite

def readBounded (advertised size limit : Nat) : Bool := advertised <= limit && size <= limit

theorem read_bounded_never_exceeds (advertised size limit : Nat)
    (h : readBounded advertised size limit = true) : size ≤ limit := by
  simp [readBounded] at h
  exact h.2

def attachmentAdmitted (absolute regular underRoot unique : Bool) (size limit : Nat) : Bool :=
  absolute && regular && underRoot && unique && size > 0 && size <= limit

theorem attachment_paths_absolute_regular_and_bounded
    (absolute regular underRoot unique : Bool) (size limit : Nat)
    (h : attachmentAdmitted absolute regular underRoot unique size limit = true) :
    absolute = true ∧ regular = true ∧ size ≤ limit := by
  simp [attachmentAdmitted, Bool.and_eq_true] at h
  exact ⟨h.1.1.1.1.1, h.1.1.1.1.2, h.2⟩

/-- The isolated fixture supplies a single JPEG and an authorized temporary root.
    Other fixture variants exercise path and file admission failures. -/
def attachmentFixture (scenario : String) : Bool := scenario == "regular"

def listSupports (field : String) : Bool :=
  ["createList", "updateList", "deleteList", "addListMember", "removeListMember",
   "followList", "unfollowList", "pinList", "unpinList"].contains field

def articleSupports (field : String) : Bool := ["createArticleDraft", "publishArticle"].contains field

def dmSupports (field : String) : Bool :=
  ["createDirectMessage", "createDirectMessageInConversation",
   "createDirectMessageConversation", "deleteDirectMessage"].contains field

def openapiSupports (field : String) : Bool :=
  ["hideReply", "blockDirectMessages", "unblockDirectMessages", "deleteCommunityNote",
   "deleteWebhook", "validateWebhook", "finalizeMediaUpload", "initializeChatConversationKeys",
   "markChatConversationRead", "sendChatTypingIndicator", "createComplianceJob",
   "createCommunityNote", "evaluateCommunityNote", "createMediaMetadata", "deleteMediaSubtitles",
   "createWebhook", "replayWebhook", "createAccountActivitySubscription", "deleteAccountActivitySubscription",
   "createActivitySubscription", "updateActivitySubscription", "deleteActivitySubscription",
   "sendEncryptedChatMessage", "initializeChatGroup"].contains field

def listSelection (field selection : String) : Bool :=
  let fields := match field with
    | "createList" => ["id", "name", "description", "private"]
    | "updateList" => ["id", "updated"]
    | "deleteList" => ["id", "deleted"]
    | "addListMember" | "removeListMember" => ["id", "isMember"]
    | "followList" | "unfollowList" => ["id", "following"]
    | "pinList" | "unpinList" => ["id", "pinned"]
    | _ => []
  fields.contains selection

def articleSelection (field selection : String) : Bool :=
  match field with
  | "createArticleDraft" => ["id", "title"].contains selection
  | "publishArticle" => selection == "postId"
  | _ => false

def dmSelection (field selection : String) : Bool :=
  if field == "deleteDirectMessage" then ["id", "deleted"].contains selection
  else ["id", "eventType", "text", "createdAt", "conversationId", "senderId",
        "participantIds", "referencedPostIds", "attachmentMediaKeys", "attachmentCardIds"].contains selection

def openapiSelection (selection : String) : Bool := ["ok", "payload"].contains selection

def admitMutation (supported decoded : Bool) : Bool := supported && decoded

theorem unsupported_mutation_rejected (decoded : Bool) : admitMutation false decoded = false := by
  simp [admitMutation]

def selectionAllowed (writer supported selection : Bool) : Bool := writer && supported && selection

theorem selection_allowed_respects_tier (supported selection : Bool) :
    selectionAllowed false supported selection = false := by simp [selectionAllowed]

def readerOptions (containsWriteOption optionsValid : Bool) : Bool := !containsWriteOption && optionsValid

theorem reader_options_deny_writes (optionsValid : Bool) :
    readerOptions true optionsValid = false := by simp [readerOptions]

def validId (value : String) : Bool :=
  !value.isEmpty && value.toList.all (fun c => c >= '0' && c <= '9')

theorem ids_digits_only (value : String) (h : validId value = true) :
    ∀ c ∈ value.toList, '0' ≤ c ∧ c ≤ '9' := by
  simp [validId, Bool.and_eq_true, List.all_eq_true] at h
  exact h.2

end NokoSpec.Plugins.Social.XWrite
