import NokoSpec.Common.ListLemmas

namespace NokoSpec.Agents.CodexIsolatedResume

inductive CodexFlag where
  | config | enable | disable | strictConfig | sandbox | askForApprovalValid
  | askForApprovalOnFailure | fullAuto | dangerouslyBypass | profile | image | model
  | cd | outputSchema | ignoreUserConfig | ignoreRules | ephemeral
  | skipGitRepoCheck | json | color | unsupported (name : String)
  deriving DecidableEq, Repr

inductive TranslateOutcome where
  | mapped | noop | invalidParams
  deriving DecidableEq, Repr

def invalidParamsCode : Int := -32602

def translateFlag : CodexFlag → TranslateOutcome
  | .skipGitRepoCheck | .json | .color => .noop
  | .askForApprovalOnFailure | .unsupported _ => .invalidParams
  | _ => .mapped

def translateSession (flags : List CodexFlag) (hasResumeId : Bool) : TranslateOutcome :=
  if .ephemeral ∈ flags ∧ hasResumeId then .invalidParams
  else if flags.any (fun f => translateFlag f == .invalidParams) then .invalidParams
  else .mapped

theorem translate_total_no_silent_drop (f : CodexFlag) :
    translateFlag f = .mapped ∨
    (translateFlag f = .noop ∧ (f = .skipGitRepoCheck ∨ f = .json ∨ f = .color)) ∨
    translateFlag f = .invalidParams := by
  cases f <;> simp [translateFlag]

theorem ephemeral_resume_rejected (flags : List CodexFlag) (h : .ephemeral ∈ flags) :
    translateSession flags true = .invalidParams := by simp [translateSession, h]

inductive HomeEntry where
  | authJson | sessions | sessionIndex | threadWriterLocks | configToml | rules
  | agentsMd | prompts | skills | plugins | sqliteState
  deriving DecidableEq, Repr
inductive AuthStageMode where
  | privateFileCopy | absentOptional
  deriving DecidableEq, Repr
def authStagePermissions : AuthStageMode → Option Nat
  | .privateFileCopy => some 0o600
  | .absentOptional => none

structure IsolationPlan where
  privateHome : Bool
  ephemeral : Bool
  authStageMode : AuthStageMode
  linkedEntries : List HomeEntry
  deriving Repr

def planIsolation (flags : List CodexFlag) (authPresent : Bool) : IsolationPlan :=
  let privateHome := flags.contains .ignoreUserConfig || flags.contains .ignoreRules
  let ephemeral := flags.contains .ephemeral
  { privateHome, ephemeral, authStageMode := if authPresent then .privateFileCopy else .absentOptional,
    linkedEntries := if privateHome && !ephemeral then [.sessions, .sessionIndex, .threadWriterLocks] else [] }

theorem isolation_flags_imply_private_home (flags : List CodexFlag) (a : Bool)
    (h : .ignoreUserConfig ∈ flags ∨ .ignoreRules ∈ flags) :
    (planIsolation flags a).privateHome = true := by
  simp [planIsolation] at *; exact h

theorem isolated_links_exclude_user_config_and_auth (flags : List CodexFlag) (a : Bool) :
    ∀ e ∈ (planIsolation flags a).linkedEntries,
      e ≠ .authJson ∧ e ≠ .configToml ∧ e ≠ .rules ∧ e ≠ .agentsMd ∧
      e ≠ .prompts ∧ e ≠ .skills ∧ e ≠ .plugins ∧ e ≠ .sqliteState := by
  simp only [planIsolation]; split <;> simp

inductive ChildWriteKind where | inPlaceRewrite | atomicRename
  deriving DecidableEq
-- The private copy is the only child-writable credential; shared remains separate.
def applyChildWrite (shared privateDigest newDigest : Nat) (_kind : ChildWriteKind) : Nat × Nat :=
  (shared, if privateDigest = newDigest then privateDigest else newDigest)
theorem child_writes_confined_until_guarded_close (s p n : Nat) (k : ChildWriteKind) :
    (applyChildWrite s p n k).1 = s := rfl

theorem ephemeral_omits_thread_storage_links (flags : List CodexFlag) (a : Bool)
    (h : (planIsolation flags a).ephemeral = true) :
    .sessions ∉ (planIsolation flags a).linkedEntries ∧
    .sessionIndex ∉ (planIsolation flags a).linkedEntries ∧
    .threadWriterLocks ∉ (planIsolation flags a).linkedEntries := by
  simp [planIsolation] at h ⊢
  exact fun _ => h
theorem non_ephemeral_isolated_links_sessions (flags : List CodexFlag) (a : Bool)
    (hp : (planIsolation flags a).privateHome = true)
    (he : (planIsolation flags a).ephemeral = false) :
    .sessions ∈ (planIsolation flags a).linkedEntries := by
  simp [planIsolation] at hp he ⊢
  exact ⟨hp, he⟩

inductive StagedAuthState where | absent | unchanged | changedPrivateRegular | untrustedOrInvalid
  deriving DecidableEq
inductive CoordinationState where | verified | unavailable
  deriving DecidableEq
structure SharedAuthState where
  digest : Nat
  durable : Bool
  deriving DecidableEq, Repr
inductive WriteBackResult where | failedBeforePublish | publishedUnconfirmed | durable
  deriving DecidableEq
inductive SyncResult where | ok | failed
  deriving DecidableEq
inductive CleanupAction where | noWriteRemove | confirmAndRemove | writeAndRemove | keepHomeWithError
  deriving DecidableEq, Repr

def cleanup (baseline candidate : Nat) (stage : StagedAuthState) (coord : CoordinationState)
    (shared : SharedAuthState) (wb : WriteBackResult) (sync : SyncResult) : SharedAuthState × CleanupAction :=
  match stage with
  | .absent | .unchanged => (shared, .noWriteRemove)
  | .untrustedOrInvalid => (shared, .keepHomeWithError)
  | .changedPrivateRegular =>
    if coord = .unavailable then (shared, .keepHomeWithError)
    else if shared.digest = baseline then
      match wb with
      | .durable => (⟨candidate, true⟩, .writeAndRemove)
      | .publishedUnconfirmed => (⟨candidate, false⟩, .keepHomeWithError)
      | .failedBeforePublish => (shared, .keepHomeWithError)
    else if shared.digest = candidate then
      match sync with
      | .ok => (⟨candidate, true⟩, .confirmAndRemove)
      | .failed => (shared, .keepHomeWithError)
    else (shared, .keepHomeWithError)

theorem uncoordinated_shared_writer_refuses_publish_and_keeps_home (b c : Nat) (s : SharedAuthState) (w : WriteBackResult) (y : SyncResult) :
    cleanup b c .changedPrivateRegular .unavailable s w y = (s, .keepHomeWithError) := by simp [cleanup]

theorem credentials_never_discarded (b c : Nat) (st : StagedAuthState) (co : CoordinationState)
    (s : SharedAuthState) (w : WriteBackResult) (y : SyncResult)
    (h : (cleanup b c st co s w y).2 ≠ .keepHomeWithError) :
    st = .absent ∨ st = .unchanged ∨
    (st = .changedPrivateRegular ∧ co = .verified ∧
      ((s.digest = b ∧ w = .durable) ∨ (s.digest = c ∧ y = .ok)) ∧
      (cleanup b c st co s w y).1.digest = c ∧ (cleanup b c st co s w y).1.durable = true) := by
  cases st <;> cases co <;> cases w <;> cases y <;>
    simp_all [cleanup] <;> split at h <;> simp_all <;>
    split at h <;> simp_all

theorem post_rename_sync_failure_keeps_home (b c : Nat) (s : SharedAuthState) (y : SyncResult)
    (h : s.digest = b) :
    cleanup b c .changedPrivateRegular .verified s .publishedUnconfirmed y =
      (⟨c, false⟩, .keepHomeWithError) := by simp [cleanup, h]

theorem equal_retry_requires_durability_confirmation (b c : Nat) (s : SharedAuthState)
    (w : WriteBackResult) (y : SyncResult) (hne : c ≠ b) (h : s.digest = c) :
    (cleanup b c .changedPrivateRegular .verified s w y = (⟨c, true⟩, .confirmAndRemove) ↔ y = .ok) ∧
    (y = .failed → cleanup b c .changedPrivateRegular .verified s w y = (s, .keepHomeWithError)) := by
  cases y <;> simp [cleanup, h, hne]

theorem unchanged_stage_removes_home_and_preserves_shared (b c : Nat) (co : CoordinationState)
    (s : SharedAuthState) (w : WriteBackResult) (y : SyncResult) :
    cleanup b c .unchanged co s w y = (s, .noWriteRemove) := rfl

theorem untrusted_or_conflicted_preserves_shared_and_keeps_home (b c : Nat) (st : StagedAuthState)
    (co : CoordinationState) (s : SharedAuthState) (w : WriteBackResult) (y : SyncResult)
    (h : st = .untrustedOrInvalid ∨ (st = .changedPrivateRegular ∧ s.digest ≠ b ∧ s.digest ≠ c)) :
    cleanup b c st co s w y = (s, .keepHomeWithError) := by
  rcases h with h | ⟨h, hb, hc⟩ <;> subst st
  · rfl
  · cases co <;> simp [cleanup, hb, hc]

theorem serialized_concurrent_closes_never_clobber (b r1 r2 : Nat) (w1 w2 : WriteBackResult)
    (y1 y2 : SyncResult) (hne : r1 ≠ b)
    (hw : w1 = .durable ∨ w1 = .publishedUnconfirmed) :
    let s1 := (cleanup b r1 .changedPrivateRegular .verified ⟨b, true⟩ w1 y1).1
    (r2 ≠ r1 → (cleanup b r2 .changedPrivateRegular .verified s1 w2 y2).1.digest = r1 ∧
      (cleanup b r2 .changedPrivateRegular .verified s1 w2 y2).2 = .keepHomeWithError) ∧
    (r2 = r1 → ((cleanup b r2 .changedPrivateRegular .verified s1 w2 y2).2 = .confirmAndRemove ↔ y2 = .ok) ∧
      (y2 = .ok → (cleanup b r2 .changedPrivateRegular .verified s1 w2 y2).1.durable = true) ∧
      (y2 = .failed → (cleanup b r2 .changedPrivateRegular .verified s1 w2 y2).2 = .keepHomeWithError)) := by
  rcases hw with rfl | rfl <;> cases y2 <;> simp [cleanup, hne] <;> intros <;> simp_all [Ne.symm]

theorem pre_rename_failure_preserves_baseline_eligibility (b r1 r2 : Nat) (s : SharedAuthState)
    (w1 w2 : WriteBackResult) (y1 y2 : SyncResult) (h : s.digest = b)
    (st : StagedAuthState) (hs : st = .unchanged ∨ (st = .changedPrivateRegular ∧ w1 = .failedBeforePublish)) :
    let s1 := (cleanup b r1 st .verified s w1 y1).1
    s1.digest = b ∧ cleanup b r2 .unchanged .verified s1 w2 y2 = (s, .noWriteRemove) ∧
    cleanup b r2 .changedPrivateRegular .verified s1 w2 y2 =
      (match w2 with
       | .durable => (⟨r2, true⟩, .writeAndRemove)
       | .publishedUnconfirmed => (⟨r2, false⟩, .keepHomeWithError)
       | .failedBeforePublish => (s, .keepHomeWithError)) := by
  rcases hs with rfl | ⟨rfl, rfl⟩ <;> cases w2 <;> simp [cleanup, h]

inductive TeardownOp where | unlinkSymlink (e : HomeEntry) | removePrivateContainer
  deriving DecidableEq
def teardownPlan (links : List HomeEntry) : List TeardownOp :=
  links.map TeardownOp.unlinkSymlink ++ [.removePrivateContainer]
def applyTeardown (userHome : Nat) (_op : TeardownOp) : Nat := userHome
theorem symlinks_unlinked_before_destroy (links : List HomeEntry) (u : Nat) :
    teardownPlan links = links.map TeardownOp.unlinkSymlink ++ [.removePrivateContainer] ∧
    ∀ op ∈ teardownPlan links, applyTeardown u op = u := by simp [teardownPlan, applyTeardown]

inductive SessionPhase where | open_ | running | interrupted | crashed | dead | closed
  deriving DecidableEq
def onCrash (ephemeral : Bool) : SessionPhase := if ephemeral then .dead else .crashed
def canStartTurn : SessionPhase → Bool
  | .open_ | .interrupted | .crashed => true
  | _ => false
theorem ephemeral_crash_is_terminal : onCrash true = .dead ∧ onCrash false = .crashed ∧
    canStartTurn (onCrash true) = false ∧ canStartTurn (onCrash false) = true ∧
    canStartTurn .closed = false ∧ canStartTurn .dead = false := by decide
inductive ApprovalInput where | cancelled | unknownOption | permissionNone | approved | declined
inductive ApprovalResponse where | accept | refuseOrCancel deriving DecidableEq
def mapApproval : ApprovalInput → ApprovalResponse
  | .approved => .accept
  | _ => .refuseOrCancel
theorem approval_cancel_never_accepts : mapApproval .cancelled ≠ .accept ∧
    mapApproval .unknownOption ≠ .accept ∧ mapApproval .permissionNone ≠ .accept := by decide

end NokoSpec.Agents.CodexIsolatedResume
