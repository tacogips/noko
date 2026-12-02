import NokoSpec.Services.ServerAuthSandbox

namespace NokoSpec.Services.RetainedScopePolicy

open NokoSpec.Services.ServerAuthSandbox

-- Phase 6 inventory.rs at 475af29: no delta for retired pairing, remote, Ask,
-- and flat bot roots; model/provider roots in that inventory remain retained.
def supersededRoots : List String := [
  "pairingGrants", "remotes", "mintPairingCode", "revokePairingGrant", "addRemote",
  "removeRemote", "useRemote", "askConversations", "askConversation", "askActivity",
  "startAsk", "sendAskMessage", "cancelAsk", "confirmAskAction", "dismissAskAction",
  "removeAskConversation", "bots", "bot", "botActivity", "botMemory", "botMemoryHistory",
  "botMemoryDiff", "botJobHistory", "botSuggestions", "createBot", "updateBot", "removeBot",
  "setBotPaused", "setBotListState", "answerBotRequest", "updateBotMemory",
  "undoBotMemoryChange", "captureBotFeedback", "runBotJob", "decideBotSuggestion"]

def retainedRequiredScope (root : RootKind) (field : String) : Option ApiScope :=
  if field ∈ supersededRoots then none else requiredScope root field

def authorizeRetained (scope : ApiScope) (root : RootKind) (field : String) : Bool :=
  match retainedRequiredScope root field with
  | none => false
  | some required => scopeAllows scope required

def authorizeRetainedDocument (scope : ApiScope) (ops : List (RootKind × List String)) : Bool :=
  ops.all fun op => op.2.all (authorizeRetained scope op.1)

theorem superseded_root_denied_all_scopes (s : ApiScope) (r : RootKind) (f : String)
    (h : f ∈ supersededRoots) : authorizeRetained s r f = false := by
  simp [authorizeRetained, retainedRequiredScope, h]

theorem retained_agrees_with_required_scope (r : RootKind) (f : String)
    (h : f ∉ supersededRoots) : retainedRequiredScope r f = requiredScope r f := by
  simp [retainedRequiredScope, h]

theorem retained_unknown_denied (s : ApiScope) (r : RootKind) (f : String)
    (h : requiredScope r f = none) : authorizeRetained s r f = false := by
  simp [authorizeRetained, retainedRequiredScope, h]

theorem retained_document_rejects_any_superseded_root (s : ApiScope)
    (ops : List (RootKind × List String)) (r : RootKind) (fields : List String) (f : String)
    (opMember : (r, fields) ∈ ops) (fieldMember : f ∈ fields) (h : f ∈ supersededRoots) :
    authorizeRetainedDocument s ops = false := by
  cases result : authorizeRetainedDocument s ops with
  | false => rfl
  | true =>
    simp only [authorizeRetainedDocument, List.all_eq_true] at result
    have allowed := result (r, fields) opMember f fieldMember
    simp [superseded_root_denied_all_scopes s r f h] at allowed

theorem retained_admin_can_call_every_retained_root (r : RootKind) (f : String)
    (required : ApiScope) (h : retainedRequiredScope r f = some required) :
    authorizeRetained .admin r f = true := by
  cases required <;> simp [authorizeRetained, h, scopeAllows, scopeRank]

end NokoSpec.Services.RetainedScopePolicy
