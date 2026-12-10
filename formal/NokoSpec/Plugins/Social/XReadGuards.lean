import Std

/-! Projections of X read admission decisions. Filesystem containment assumes that
    the filesystem layer has separately rejected symlinks. -/
namespace NokoSpec.Plugins.Social.XReadGuards

/-- A validated relative path has no empty, current-directory, or parent segment. -/
def relativePathAllowed (parts : List String) (allowRoot : Bool) : Bool :=
  (allowRoot || !parts.isEmpty) &&
    parts.all (fun part => !part.isEmpty && part != "." && part != "..")

theorem digest_state_within_root (parts : List String) (allowRoot : Bool)
    (h : relativePathAllowed parts allowRoot = true) :
    parts.all (fun part => !part.isEmpty && part != "." && part != "..") = true := by
  simp_all [relativePathAllowed, Bool.and_eq_true]

/-- `bytes` includes JSON array brackets and separators. -/
def cacheDeltaAllowed (rows bytes maxRows maxBytes : Nat) : Bool :=
  rows <= maxRows && bytes <= maxBytes

theorem cache_budget_never_exceeded (rows bytes maxRows maxBytes : Nat)
    (h : cacheDeltaAllowed rows bytes maxRows maxBytes = true) :
    rows ≤ maxRows ∧ bytes ≤ maxBytes := by
  simp_all [cacheDeltaAllowed, Bool.and_eq_true]

/-- Top-level selection projection; recursive field shape and aliases are
    validated separately by the parser and selection validator. -/
def lookupSelectionAllowed (fields : List String) : Bool :=
  !fields.isEmpty && (fields.eraseDups == fields) &&
    fields.all (fun f => ["posts", "pageInfo", "lookupAvailability"].contains f)

theorem lookup_selection_subset_of_allowed (fields : List String)
    (h : lookupSelectionAllowed fields = true) (f : String) (member : f ∈ fields) :
    f ∈ ["posts", "pageInfo", "lookupAvailability"] := by
  simp_all [lookupSelectionAllowed, Bool.and_eq_true, List.all_eq_true]

/-- Cursor properties projected from token validation; hash validity and token
    hashing are supplied by the implementation. -/
def pageTokensAllowed (pageCount : Nat) (visited : List String) (hashesValid unique : Bool)
    (next : Option String) (nextUnseen : Bool) (maxCursorBytes : Nat) : Bool :=
  visited.length == pageCount && hashesValid && unique &&
    match next with
    | none => pageCount == 0
    | some token => pageCount > 0 && token.utf8ByteSize > 0 &&
        token.utf8ByteSize <= maxCursorBytes && nextUnseen

def validatedNextToken (pageCount : Nat) (visited : List String) (hashesValid unique : Bool)
    (next : Option String) (nextUnseen : Bool) (maxCursorBytes : Nat) : Option String :=
  if pageTokensAllowed pageCount visited hashesValid unique next nextUnseen maxCursorBytes
  then next else none

theorem page_tokens_validated_before_use (n : Nat) (visited : List String) (valid unique : Bool)
    (next : Option String) (unseen : Bool) (cap : Nat) (token : String)
    (h : validatedNextToken n visited valid unique next unseen cap = some token) :
    pageTokensAllowed n visited valid unique next unseen cap = true := by
  unfold validatedNextToken at h
  split at h
  · assumption
  · simp at h

/-- SDK admission projected to two valid fixed request forms and a deadline. -/
def sdkValidate (operation template : Bool) (timeout remaining : Nat) : Bool :=
  (operation != template) && timeout > 0 && remaining > 0

theorem sdk_deadline_positive (operation template : Bool) (timeout remaining : Nat)
    (h : sdkValidate operation template timeout remaining = true) :
    timeout > 0 ∧ remaining > 0 := by
  simp_all [sdkValidate, Bool.and_eq_true]

end NokoSpec.Plugins.Social.XReadGuards
