import NokoSpec.Common.GoogleTokenSource
import NokoSpec.Common.WriteRetry

namespace NokoSpec.Plugins.Productivity.OcrYoutubePolicy

inductive OcrExecutable where | ocrReader | ocrWriter | ocrDeleter | ocrFull
  deriving Repr, DecidableEq
inductive OcrCrate where | core | auth | read | write | delete | cli
  deriving Repr, DecidableEq

def ocrLinkedCrates : OcrExecutable → List OcrCrate
  | .ocrReader => [.core, .auth, .read, .cli]
  | .ocrWriter => [.core, .auth, .read, .write, .cli]
  | .ocrDeleter => [.core, .auth, .read, .delete, .cli]
  | .ocrFull => [.core, .auth, .read, .write, .delete, .cli]

inductive OcrCapability where | reader | writer | deleter
  deriving Repr, DecidableEq
inductive OcrHttpMethod where | get | post | patch | put | delete
  deriving Repr, DecidableEq

def classifyOcrMethod (method : OcrHttpMethod) (isBatchDeleteDocuments isListDocuments : Bool) : OcrCapability :=
  if method == .delete || isBatchDeleteDocuments then .deleter
  else if method == .get || isListDocuments then .reader else .writer

def clientAllows (clientCap methodCap : OcrCapability) : Bool := clientCap == methodCap

def ocrHostForLocation (location : String) : String :=
  if location == "global" then "documentai.googleapis.com" else location ++ "-documentai.googleapis.com"

def canSpliceRawDocument (hasRawDocument hasInlineDocument hasGcsDocument : Bool) : Bool :=
  !hasRawDocument && !hasInlineDocument && !hasGcsDocument

inductive OcrPageDecision where | fetchNext | done | errorNonReader | errorPageLimit | errorRepeatedToken
  deriving Repr, DecidableEq

def ocrAllPagesStep (cap : OcrCapability) (pageCount maxPages : Nat)
    (seenTokens : List String) (nextToken : String) : OcrPageDecision :=
  if cap != .reader then .errorNonReader
  else if nextToken == "" then .done
  else if pageCount ≥ maxPages then .errorPageLimit
  else if seenTokens.contains nextToken then .errorRepeatedToken else .fetchNext

def ocrPollStep (now deadline interval : Nat) : Option Nat :=
  if now ≥ deadline then none else some (min interval (deadline - now))

def jwtClaimsValid (iat exp : Nat) : Bool := exp == iat + 3600

structure OcrFailureOutcome where
  outcomeUnknown : Bool
  retry : Bool
  deriving Repr, DecidableEq

def ocrWriteFailureOutcome (cap : OcrCapability) (isTransportOr5xx : Bool) : OcrFailureOutcome :=
  { outcomeUnknown := (cap == .writer || cap == .deleter) && isTransportOr5xx, retry := false }

inductive YouTubeExecutable where | youtubeReader | youtubeFull
  deriving Repr, DecidableEq
inductive YouTubeCrate where | core | read | write | cli
  deriving Repr, DecidableEq

def youtubeLinkedCrates : YouTubeExecutable → List YouTubeCrate
  | .youtubeReader => [.core, .read, .cli]
  | .youtubeFull => [.core, .read, .write, .cli]
inductive YouTubeAction where | read | collect | write
  deriving Repr, DecidableEq

def youtubePinnedExecutable : YouTubeAction → YouTubeExecutable
  | .read | .collect => .youtubeReader
  | .write => .youtubeFull
inductive YouTubeScope where | readonly | forceSsl
  deriving Repr, DecidableEq
inductive YouTubeOpKind where | readOp | writeOp
  deriving Repr, DecidableEq

def youtubeScopeAllows : YouTubeScope → YouTubeOpKind → Bool
  | .readonly, op => op == .readOp
  | .forceSsl, _ => true

def channelGuard (authenticatedChannelId targetChannelId : String) : Bool :=
  !authenticatedChannelId.isEmpty && authenticatedChannelId == targetChannelId

def validUploadSessionUrl (scheme host path : String) (hasUserinfo hasPort : Bool) : Bool :=
  scheme == "https" && host == "www.googleapis.com" && path == "/upload/youtube/v3/videos" && !hasUserinfo && !hasPort

def validVideoUpload (sizeBytes titleLen descBytes : Nat) : Bool :=
  sizeBytes ≤ 256 * 1024 * 1024 * 1024 && 1 ≤ titleLen && titleLen ≤ 100 && descBytes ≤ 5000

def validCaptionUpload (sizeBytes nameLen : Nat) : Bool :=
  sizeBytes ≤ 100 * 1024 * 1024 && 1 ≤ nameLen && nameLen ≤ 150

def youtubeChunkFailureDecision : Common.WriteRetry.Decision := Common.WriteRetry.decide .sending true false

def youtubeCredPrecedence (hasAccessToken hasTokenStoreJson hasSavedFile : Bool) : Common.GoogleTokenSource.Source :=
  Common.GoogleTokenSource.select hasAccessToken hasTokenStoreJson hasSavedFile false

theorem ocrReader_forbids_write_delete : OcrCrate.write ∉ ocrLinkedCrates .ocrReader ∧ OcrCrate.delete ∉ ocrLinkedCrates .ocrReader := by simp [ocrLinkedCrates]
theorem ocrWriter_forbids_delete : OcrCrate.delete ∉ ocrLinkedCrates .ocrWriter := by simp [ocrLinkedCrates]
theorem ocrDeleter_forbids_write : OcrCrate.write ∉ ocrLinkedCrates .ocrDeleter := by simp [ocrLinkedCrates]
theorem ocr_delete_and_batchDelete_always_deleter (m : OcrHttpMethod) (b l : Bool) :
    classifyOcrMethod .delete b l = .deleter ∧ classifyOcrMethod m true l = .deleter := by cases m <;> cases b <;> cases l <;> decide
theorem clientAllows_exact_match (a b : OcrCapability) : clientAllows a b = true ↔ a = b := by cases a <;> cases b <;> decide

theorem canSpliceRawDocument_rejects_conflicts (a b c : Bool) :
    canSpliceRawDocument a b c = true ↔ a = false ∧ b = false ∧ c = false := by cases a <;> cases b <;> cases c <;> decide
theorem ocrAllPages_rejects_non_reader (cap : OcrCapability) (n max : Nat) (seen : List String) (token : String)
    (h : cap ≠ .reader) : ocrAllPagesStep cap n max seen token = .errorNonReader := by
  cases cap <;> simp_all [ocrAllPagesStep]
theorem ocrAllPages_rejects_repeated_token (n max : Nat) (seen : List String) (token : String)
    (hne : token ≠ "") (hlt : n < max) (hseen : seen.contains token = true) :
    ocrAllPagesStep .reader n max seen token = .errorRepeatedToken := by
  have hm : token ∈ seen := List.contains_iff_mem.mp hseen
  simp [ocrAllPagesStep, hne, Nat.not_le_of_gt hlt, hm]
theorem ocrAllPages_enforces_maxPages (n max : Nat) (seen : List String) (token : String)
    (hne : token ≠ "") (h : n ≥ max) : ocrAllPagesStep .reader n max seen token = .errorPageLimit := by
  simp [ocrAllPagesStep, hne, h]
theorem ocrPollStep_stops_at_deadline (now deadline interval : Nat) (h : now ≥ deadline) :
    ocrPollStep now deadline interval = none := by simp [ocrPollStep, h]
theorem ocrPollStep_bounds_sleep (now deadline interval sleep : Nat) (h : ocrPollStep now deadline interval = some sleep) :
    sleep ≤ interval ∧ sleep ≤ deadline - now := by
  unfold ocrPollStep at h
  split at h
  · simp at h
  · cases h
    exact ⟨Nat.min_le_left .., Nat.min_le_right ..⟩
theorem jwtClaimsValid_iff (iat exp : Nat) : jwtClaimsValid iat exp = true ↔ exp = iat + 3600 := by simp [jwtClaimsValid]
theorem ocr_write_delete_transport_5xx_unknown_no_retry (cap : OcrCapability)
    (h : cap = .writer ∨ cap = .deleter) : ocrWriteFailureOutcome cap true = ⟨true, false⟩ := by
  rcases h with rfl | rfl <;> decide

theorem youtube_read_collect_pin_reader : youtubePinnedExecutable .read = .youtubeReader ∧ youtubePinnedExecutable .collect = .youtubeReader := by decide
theorem youtubeReader_forbids_write : YouTubeCrate.write ∉ youtubeLinkedCrates .youtubeReader := by simp [youtubeLinkedCrates]
theorem youtube_readonly_forbids_write : youtubeScopeAllows .readonly .writeOp = false := by decide
theorem channelGuard_rejects_mismatch (a b : String) (h : a ≠ b) : channelGuard a b = false := by simp [channelGuard, h]
theorem validUploadSessionUrl_requires_https_google_path (s h p : String) (u port : Bool)
    (valid : validUploadSessionUrl s h p u port = true) :
    s = "https" ∧ h = "www.googleapis.com" ∧ p = "/upload/youtube/v3/videos" ∧ u = false ∧ port = false := by
  simpa [validUploadSessionUrl, and_assoc] using valid
theorem youtube_failed_chunk_never_retries : youtubeChunkFailureDecision ≠ .retry :=
  Common.WriteRetry.written_never_retries .sending false
theorem youtube_cred_precedence (stored saved : Bool) :
    youtubeCredPrecedence true stored saved = .explicit ∧ youtubeCredPrecedence false true saved = .stored := by
  exact ⟨Common.GoogleTokenSource.explicit_precedence stored saved false, Common.GoogleTokenSource.stored_precedence saved false⟩

#guard !(ocrLinkedCrates .ocrReader).contains .write && !(ocrLinkedCrates .ocrReader).contains .delete
#guard classifyOcrMethod .post true false == .deleter
#guard !canSpliceRawDocument true false false
#guard ocrPollStep 10 10 5 == none
#guard ocrWriteFailureOutcome .writer true == ⟨true, false⟩
#guard youtubePinnedExecutable .collect == .youtubeReader
#guard !channelGuard "ch1" "ch2"
#guard !validUploadSessionUrl "http" "www.googleapis.com" "/upload/youtube/v3/videos" false false

end NokoSpec.Plugins.Productivity.OcrYoutubePolicy
