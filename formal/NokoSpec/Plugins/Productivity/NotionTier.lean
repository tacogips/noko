import NokoSpec.Foundation.Httpx

namespace NokoSpec.Plugins.Productivity.NotionTier
open NokoSpec.Foundation.Httpx

inductive NotionRole | reader | writer deriving BEq, DecidableEq
inductive NotionCrate | core | read | write | cli deriving BEq, DecidableEq
inductive NotionOpKind | queryOp | mutationOp (destructive : Bool) | publishPage | uploadLocalFile deriving BEq, DecidableEq

def notionLinkedCrates : NotionRole → List NotionCrate
  | .reader => [.core, .read, .cli]
  | .writer => [.core, .read, .write, .cli]
def notionAllows (role : NotionRole) : NotionOpKind → Bool
  | .queryOp => true
  | _ => role == .writer

structure NotionFailure where
  outcome : Outcome
  retryable : Bool
  deriving Repr, DecidableEq

def isRetryableNotionRejection (status : Option Nat) (code : Option String) : Bool :=
  status == some 429 || status == some 409 || code == some "rate_limited" || code == some "conflict_error"
def classifyNotionFailure (_isMutation : Bool) (httpxOutcome : Option Outcome)
    (status : Option Nat) (code : Option String) : NotionFailure :=
  match httpxOutcome with
  | some .rejected => ⟨.rejected, isRetryableNotionRejection status code⟩
  | some .notDispatched => ⟨.notDispatched, false⟩
  | _ => ⟨.unknown, false⟩

structure PartialDisposition where
  retryable : Bool
  retryAfter : Option Nat
  outcome : Outcome
  deriving Repr, DecidableEq
def publishPagePartialDisposition (nonIdempotentSucceeded : Bool) (base : PartialDisposition) : PartialDisposition :=
  if nonIdempotentSucceeded then ⟨false, none, .unknown⟩ else base
def validPublishChunk (topBlocks totalNestedBlocks utf8Bytes : Nat) : Bool :=
  topBlocks ≤ 100 && totalNestedBlocks ≤ 900 && utf8Bytes ≤ 399488

abbrev PathSegs := List String
def isPathPrefix : PathSegs → PathSegs → Bool
  | [], _ => true
  | _ :: _, [] => false
  | p :: ps, c :: cs => p == c && isPathPrefix ps cs
def inAnyRoot (roots : List PathSegs) (p : PathSegs) : Bool := roots.any (fun r => isPathPrefix r p)
def resolveUploadPath (workflowWorkingDir _pluginCwd : PathSegs) (isAbsolute : Bool) (target : PathSegs) : PathSegs :=
  if isAbsolute then target else workflowWorkingDir ++ target
def hostAuthorizedRoots (workflowWorkingDir : PathSegs) (artifactDir : Option PathSegs)
    (allowedReadRoots : List PathSegs) : List PathSegs :=
  [workflowWorkingDir] ++ artifactDir.toList ++ allowedReadRoots
def effectiveUploadRoots (hostRoots baseRoots requestedLocalFileRoots : List PathSegs) : Option (List PathSegs) :=
  if requestedLocalFileRoots.all (fun r => inAnyRoot hostRoots r) then some (baseRoots ++ requestedLocalFileRoots) else none
def maxUploadBytes : Nat := 20 * 1024 * 1024
def checkConfinedUploadPath (hostRoots baseRoots requestedRoots : List PathSegs) (targetPath : PathSegs)
    (isRegularFile : Bool) (sizeBytes : Nat) : Bool :=
  match effectiveUploadRoots hostRoots baseRoots requestedRoots with
  | none => false
  | some eff => inAnyRoot eff targetPath && isRegularFile && (0 < sizeBytes) && (sizeBytes ≤ maxUploadBytes)

def safeFilename (s : String) : Bool :=
  !s.isEmpty && s.toList.all (fun c => c != '/' && c != '\\' && c.toNat ≥ 32 && c.toNat != 127)
def trustedFileUrl (scheme host : String) (allowedHosts : List String) : Bool := scheme == "https" && allowedHosts.contains host
def validRetryAfter (sec : Nat) : Bool := sec ≤ 86400
def validatePagePath (titles : List String) (scanPages : Nat) : Bool :=
  !titles.isEmpty && titles.length ≤ 10 && titles.all (fun t => !t.isEmpty && t.length ≤ 2000) && scanPages ≤ 100

structure LoopbackReq where
  method : String
  path : String
  host : String
  hasOrigin : Bool
  hasTransferEncoding : Bool
  hasContentLength : Bool
  expectedToken : Option String
  authHeader : Option String
inductive LoopbackResp | allow | reject400 | reject401 | reject403 | reject404 | reject405 deriving Repr, DecidableEq
def isLoopbackHost (h : String) : Bool := h.startsWith "127.0.0.1:" || h.startsWith "localhost:"
def checkLoopbackRequest (r : LoopbackReq) : LoopbackResp :=
  if r.hasOrigin then .reject403
  else if !isLoopbackHost r.host then .reject403
  else if r.hasTransferEncoding || !r.hasContentLength then .reject400
  else if r.method != "POST" then .reject405
  else if r.path != "/graphql" then .reject404
  else match r.expectedToken with
    | some tok => if r.authHeader != some ("Bearer " ++ tok) then .reject401 else .allow
    | none => .allow

theorem reader_denies_mutations_and_legacy_writes (op : NotionOpKind) (h : op ≠ .queryOp) : notionAllows .reader op = false := by
  cases op <;> simp_all [notionAllows] <;> decide
theorem reader_forbids_write_crate : NotionCrate.write ∉ notionLinkedCrates .reader := by simp [notionLinkedCrates]
theorem mutation_unknown_or_missing_not_retryable (o : Option Outcome) (s : Option Nat) (c : Option String)
    (h : o = some .unknown ∨ o = none) :
    (classifyNotionFailure true o s c).retryable = false ∧ (classifyNotionFailure true o s c).outcome = .unknown := by
  rcases h with h | h <;> simp [h, classifyNotionFailure]
theorem mutation_retry_requires_qualifying_rejection (o : Option Outcome) (s : Option Nat) (c : Option String)
    (h : (classifyNotionFailure true o s c).retryable = true) :
    o = some .rejected ∧ isRetryableNotionRejection s c = true := by
  cases o with
  | none => simp [classifyNotionFailure] at h
  | some x => cases x <;> simp_all [classifyNotionFailure]
theorem partial_write_forces_non_retryable_unknown (base : PartialDisposition) :
    (publishPagePartialDisposition true base).retryable = false ∧
    (publishPagePartialDisposition true base).retryAfter = none ∧
    (publishPagePartialDisposition true base).outcome = .unknown := by simp [publishPagePartialDisposition]
theorem resolveUploadPath_ignores_pluginCwd (wd cwd1 cwd2 t : PathSegs) (isAbs : Bool) :
    resolveUploadPath wd cwd1 isAbs t = resolveUploadPath wd cwd2 isAbs t := by rfl

theorem isPathPrefix_trans (a b c : PathSegs) (h₁ : isPathPrefix a b = true) (h₂ : isPathPrefix b c = true) : isPathPrefix a c = true := by
  induction a generalizing b c with
  | nil => simp [isPathPrefix]
  | cons x xs ih =>
    cases b with
    | nil => simp [isPathPrefix] at h₁
    | cons y ys =>
      cases c with
      | nil => simp [isPathPrefix] at h₂
      | cons z zs =>
        simp only [isPathPrefix, Bool.and_eq_true, beq_iff_eq] at h₁ h₂ ⊢
        exact ⟨h₁.1.trans h₂.1, ih ys zs h₁.2 h₂.2⟩

theorem requested_root_outside_host_denied (host base requested : List PathSegs) (p : PathSegs) (reg : Bool) (size : Nat)
    (h : ∃ r ∈ requested, inAnyRoot host r = false) : checkConfinedUploadPath host base requested p reg size = false := by
  obtain ⟨r, hr, hn⟩ := h
  have ha : requested.all (fun r => inAnyRoot host r) = false := by
    cases he : requested.all (fun r => inAnyRoot host r) with
    | false => rfl
    | true =>
      have := (List.all_eq_true.mp he) r hr
      simp [hn] at this
  simp [checkConfinedUploadPath, effectiveUploadRoots, ha]

theorem effective_roots_subset_of_host (host base requested eff : List PathSegs) (p : PathSegs)
    (hb : ∀ b ∈ base, inAnyRoot host b = true)
    (he : effectiveUploadRoots host base requested = some eff) (hp : inAnyRoot eff p = true) : inAnyRoot host p = true := by
  unfold effectiveUploadRoots at he
  split at he <;> simp_all
  rename_i h
  subst eff
  simp only [inAnyRoot, List.any_eq_true] at hp ⊢
  obtain ⟨r, hr, hpr⟩ := hp
  have hh : inAnyRoot host r = true := by
    rcases List.mem_append.mp hr with hr | hr
    · exact hb r hr
    · exact h r hr
  obtain ⟨root, hroot, hpref⟩ := (List.any_eq_true.mp hh)
  exact ⟨root, hroot, isPathPrefix_trans root r p hpref hpr⟩

theorem oversize_or_outside_target_denied (host base requested : List PathSegs) (p : PathSegs) (reg : Bool) (size : Nat)
    (h : size > maxUploadBytes ∨ ∀ eff, effectiveUploadRoots host base requested = some eff → inAnyRoot eff p = false) :
    checkConfinedUploadPath host base requested p reg size = false := by
  unfold checkConfinedUploadPath
  cases he : effectiveUploadRoots host base requested with
  | none => rfl
  | some eff =>
    rcases h with hs | ho
    · simp [show ¬ size ≤ maxUploadBytes by omega]
    · simp [ho eff he]

theorem safeFilename_rejects_forbidden_scalars (s : String)
    (h : '/' ∈ s.toList ∨ '\\' ∈ s.toList ∨ Char.ofNat 0 ∈ s.toList) : safeFilename s = false := by
  unfold safeFilename
  have hn : s.toList.all (fun c => c != '/' && c != '\\' && c.toNat ≥ 32 && c.toNat != 127) = false := by
    cases he : s.toList.all (fun c => c != '/' && c != '\\' && c.toNat ≥ 32 && c.toNat != 127) with
    | false => rfl
    | true =>
      rcases h with h | h | h
      · have := (List.all_eq_true.mp he) '/' h; simp at this
      · have := (List.all_eq_true.mp he) '\\' h; simp at this
      · have := (List.all_eq_true.mp he) (Char.ofNat 0) h; simp at this
  simp [hn]

theorem loopback_origin_rejected_403 (r : LoopbackReq) (h : r.hasOrigin = true) : checkLoopbackRequest r = .reject403 := by simp [checkLoopbackRequest, h]
theorem loopback_non_loopback_host_rejected (r : LoopbackReq) (h : isLoopbackHost r.host = false) : checkLoopbackRequest r = .reject403 := by simp [checkLoopbackRequest, h]
theorem loopback_transfer_encoding_rejected (r : LoopbackReq) (ho : r.hasOrigin = false) (hh : isLoopbackHost r.host = true) (ht : r.hasTransferEncoding = true) : checkLoopbackRequest r = .reject400 := by simp [checkLoopbackRequest, ho, hh, ht]
theorem loopback_bearer_mismatch_401 (r : LoopbackReq) (tok : String) (ho : r.hasOrigin = false) (hh : isLoopbackHost r.host = true) (ht : r.hasTransferEncoding = false) (hl : r.hasContentLength = true) (hm : r.method = "POST") (hp : r.path = "/graphql") (he : r.expectedToken = some tok) (ha : r.authHeader ≠ some ("Bearer " ++ tok)) : checkLoopbackRequest r = .reject401 := by simp [checkLoopbackRequest, ho, hh, ht, hl, hm, hp, he, ha]
theorem validatePagePath_rejects_empty_or_gt10_or_gt100_pages (titles : List String) (pages : Nat) (h : titles = [] ∨ titles.length > 10 ∨ pages > 100) : validatePagePath titles pages = false := by
  rcases h with h | h | h
  · simp [validatePagePath, h]
  · simp [validatePagePath, show ¬ titles.length ≤ 10 by omega]
  · simp [validatePagePath, show ¬ pages ≤ 100 by omega]

#guard notionAllows .reader .publishPage == false
#guard notionAllows .reader .uploadLocalFile == false
#guard (publishPagePartialDisposition true ⟨true, some 1, .rejected⟩) == ⟨false, none, .unknown⟩
#guard checkConfinedUploadPath [["home"]] [["home"]] [["else"]] ["home", "file"] true 1 == false
#guard checkConfinedUploadPath [["home"]] [["home"]] [] ["home", "file"] true (maxUploadBytes + 1) == false
#guard safeFilename "a/b" == false
#guard checkLoopbackRequest ⟨"POST", "/graphql", "localhost:8787", true, false, true, none, none⟩ == .reject403
end NokoSpec.Plugins.Productivity.NotionTier
