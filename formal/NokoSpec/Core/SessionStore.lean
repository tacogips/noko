import NokoSpec.Common.Rel
import NokoSpec.Common.ListLemmas

namespace NokoSpec.Core.SessionStore

def currentGeneration : Nat := 15
def registeredSources : List Nat := [2, 3, 9, 10, 11, 12, 13, 14]
def hasCompletePath (stamped target : Nat) (sources : List Nat) : Bool :=
  stamped == target || (stamped < target && (List.range (target - stamped)).all (fun n => sources.contains (stamped + n)))
def decideDiscard (writable : Bool) (stamped : Nat) (sources : List Nat)
    (hasDefinitionHeads hasQualifyingLegacyTable : Bool) : Bool :=
  writable && stamped < currentGeneration && !hasCompletePath stamped currentGeneration sources &&
    !hasDefinitionHeads && hasQualifyingLegacyTable

structure DiscardAuthority where
  exclusiveDirectoryControl : Bool
  holdsSchemaLock : Bool
  privateOwnerRoot : Bool
  dbEntryVerified : Bool
  sidecarsVerified : Bool
structure DiskFiles where
  mainDbPresent : Bool
  walPresent : Bool
  shmPresent : Bool
  walCommittedIntact : Bool
structure RemovalFaults where
  mainUnlinkFails : Bool
  walUnlinkFails : Bool
  shmUnlinkFails : Bool
inductive DiscardOutcome where
  | noOp | discarded | failed (isPartial : Bool)
  deriving DecidableEq, Repr

def canCreateFreshStore (f : DiskFiles) : Bool :=
  !f.mainDbPresent && !f.walPresent && !f.shmPresent

def executeDiscard (auth : DiscardAuthority) (eligible : Bool) (files : DiskFiles)
    (faults : RemovalFaults) : DiscardOutcome × DiskFiles :=
  if auth.exclusiveDirectoryControl && auth.holdsSchemaLock && auth.privateOwnerRoot &&
      auth.dbEntryVerified && auth.sidecarsVerified && eligible then
    if faults.mainUnlinkFails then (.failed false, files)
    else if files.walPresent && faults.walUnlinkFails then
      (.failed true, { files with mainDbPresent := false })
    else if files.shmPresent && faults.shmUnlinkFails then
      (.failed true, { files with mainDbPresent := false, walPresent := false, walCommittedIntact := false })
    else (.discarded, ⟨false, false, false, false⟩)
  else (.noOp, files)

def reopenOrphanSidecars (exclusiveDirectoryControl holdsLock privateRoot sidecarsVerified : Bool)
    (files : DiskFiles) (faults : RemovalFaults) : DiscardOutcome × DiskFiles :=
  if !files.mainDbPresent && (files.walPresent || files.shmPresent) &&
      exclusiveDirectoryControl && holdsLock && privateRoot && sidecarsVerified then
    if files.walPresent && faults.walUnlinkFails then (.failed true, files)
    else if files.shmPresent && faults.shmUnlinkFails then
      (.failed true, { files with walPresent := false, walCommittedIntact := false })
    else (.discarded, ⟨false, false, false, false⟩)
  else (.noOp, files)

theorem migratable_gens_complete :
    hasCompletePath 9 currentGeneration registeredSources = true ∧
    hasCompletePath 10 currentGeneration registeredSources = true ∧
    hasCompletePath 11 currentGeneration registeredSources = true ∧
    hasCompletePath 12 currentGeneration registeredSources = true ∧
    hasCompletePath 13 currentGeneration registeredSources = true ∧
    hasCompletePath 14 currentGeneration registeredSources = true ∧
    hasCompletePath 15 currentGeneration registeredSources = true := by decide

theorem legacy_two_three_no_path :
    hasCompletePath 2 currentGeneration registeredSources = false ∧
    hasCompletePath 3 currentGeneration registeredSources = false ∧
    hasCompletePath 0 currentGeneration registeredSources = false ∧
    hasCompletePath 1 currentGeneration registeredSources = false ∧
    hasCompletePath 4 currentGeneration registeredSources = false ∧
    hasCompletePath 5 currentGeneration registeredSources = false ∧
    hasCompletePath 6 currentGeneration registeredSources = false ∧
    hasCompletePath 7 currentGeneration registeredSources = false ∧
    hasCompletePath 8 currentGeneration registeredSources = false := by decide

theorem discard_requires_exclusive_control (auth : DiscardAuthority) (eligible : Bool)
    (files : DiskFiles) (faults : RemovalFaults) (h : auth.exclusiveDirectoryControl = false) :
    executeDiscard auth eligible files faults = (.noOp, files) := by simp [executeDiscard, h]

theorem discard_requires_verified_sidecars (auth : DiscardAuthority) (eligible : Bool)
    (files : DiskFiles) (faults : RemovalFaults) (h : auth.sidecarsVerified = false) :
    executeDiscard auth eligible files faults = (.noOp, files) := by simp [executeDiscard, h]

theorem discard_main_failure_preserves_db_and_wal (auth : DiscardAuthority) (eligible : Bool)
    (files : DiskFiles) (faults : RemovalFaults)
    (ha : (auth.exclusiveDirectoryControl && auth.holdsSchemaLock && auth.privateOwnerRoot &&
      auth.dbEntryVerified && auth.sidecarsVerified && eligible) = true)
    (hf : faults.mainUnlinkFails = true) : executeDiscard auth eligible files faults = (.failed false, files) := by
  simp [executeDiscard, ha, hf]

inductive SessionStatus where
  | created | running | suspended | completed | failed | cancelled
  deriving DecidableEq, BEq

def SessionStatus.isTerminal : SessionStatus → Bool
  | .completed | .failed | .cancelled => true
  | _ => false

inductive FailureKind where
  | stalled | cancelled | other
  deriving DecidableEq, BEq
structure SnapshotMeta where
  status : SessionStatus
  failureKind : Option FailureKind
  updatedAt : Nat
inductive TerminalWriteDecision where
  | allowed | cancellationPending | terminalSnapshotConflict
  deriving DecidableEq, Repr

def decideTerminalWrite (hasAttempt : Bool) (stored : Option SnapshotMeta)
    (incoming : SnapshotMeta) (pendingCancel pendingHandover isCancellation : Bool) : TerminalWriteDecision :=
  if !hasAttempt then .allowed
  else match stored with
    | some s =>
      if s.status.isTerminal then
        if incoming.status.isTerminal && incoming.status == s.status &&
           incoming.failureKind == s.failureKind && s.updatedAt ≤ incoming.updatedAt then .allowed
        else .terminalSnapshotConflict
      else if incoming.status.isTerminal && (pendingCancel || pendingHandover) &&
          !(isCancellation || (incoming.status == .failed && incoming.failureKind == some .stalled && pendingHandover))
        then .cancellationPending else .allowed
    | none =>
      if incoming.status.isTerminal && (pendingCancel || pendingHandover) &&
          !(isCancellation || (incoming.status == .failed && incoming.failureKind == some .stalled && pendingHandover))
        then .cancellationPending else .allowed

theorem no_attempt_bypasses_guard (stored : Option SnapshotMeta) (incoming : SnapshotMeta)
    (pc ph ic : Bool) : decideTerminalWrite false stored incoming pc ph ic = .allowed := by
  simp [decideTerminalWrite]

theorem non_terminal_cannot_overwrite_terminal (s incoming : SnapshotMeta) (pc ph ic : Bool)
    (hs : s.status.isTerminal = true) (hi : incoming.status.isTerminal = false) :
    decideTerminalWrite true (some s) incoming pc ph ic = .terminalSnapshotConflict := by
  simp [decideTerminalWrite, hs, hi]

theorem stale_timestamp_cannot_overwrite_terminal (s incoming : SnapshotMeta) (pc ph ic : Bool)
    (hs : s.status.isTerminal = true) (ht : incoming.updatedAt < s.updatedAt) :
    decideTerminalWrite true (some s) incoming pc ph ic = .terminalSnapshotConflict := by
  simp [decideTerminalWrite, hs, Nat.not_le_of_gt ht]

abbrev PayloadId := Nat

def isReferenced (directRefs : List PayloadId) (fragEdges : List (PayloadId × PayloadId))
    (p : PayloadId) : Bool :=
  directRefs.contains p || fragEdges.any (fun edge => edge.2 == p)

def sweepStep (directRefs payloads : List PayloadId) (fragEdges : List (PayloadId × PayloadId)) :
    List PayloadId × List (PayloadId × PayloadId) :=
  let survivors := payloads.filter (isReferenced directRefs fragEdges)
  (survivors, fragEdges.filter (fun edge => !payloads.contains edge.1 || survivors.contains edge.1))

def releaseFuel (directRefs : List PayloadId) : Nat → List PayloadId → List (PayloadId × PayloadId) → List PayloadId
  | 0, payloads, _ => payloads
  | fuel + 1, payloads, edges =>
    let next := sweepStep directRefs payloads edges
    releaseFuel directRefs fuel next.1 next.2

def releasePayloads (directRefs payloads : List PayloadId) (edges : List (PayloadId × PayloadId)) : List PayloadId :=
  releaseFuel directRefs payloads.length payloads edges

theorem sweep_never_deletes_referenced (directRefs payloads : List PayloadId)
    (edges : List (PayloadId × PayloadId)) (p : PayloadId) (hp : p ∈ payloads)
    (hr : isReferenced directRefs edges p = true) : p ∈ (sweepStep directRefs payloads edges).1 := by
  simp [sweepStep, hp, hr]

theorem releaseFuel_subset (directRefs : List PayloadId) (fuel : Nat) (payloads : List PayloadId)
    (edges : List (PayloadId × PayloadId)) : releaseFuel directRefs fuel payloads edges ⊆ payloads := by
  induction fuel generalizing payloads edges with
  | zero => simp [releaseFuel]
  | succ n ih =>
    intro p hp
    have h := ih (sweepStep directRefs payloads edges).1 (sweepStep directRefs payloads edges).2 hp
    exact (List.mem_filter.mp h).1

theorem releaseFuel_direct (directRefs : List PayloadId) (fuel : Nat) (payloads : List PayloadId)
    (edges : List (PayloadId × PayloadId)) (p : PayloadId) (hd : p ∈ directRefs) (hp : p ∈ payloads) :
    p ∈ releaseFuel directRefs fuel payloads edges := by
  induction fuel generalizing payloads edges with
  | zero => simpa [releaseFuel] using hp
  | succ n ih =>
    apply ih
    simp [sweepStep, isReferenced, hp, hd]

theorem release_never_deletes_direct_ref (directRefs payloads : List PayloadId)
    (edges : List (PayloadId × PayloadId)) (p : PayloadId) (hd : p ∈ directRefs) (hp : p ∈ payloads) :
    p ∈ releasePayloads directRefs payloads edges := by
  exact releaseFuel_direct directRefs payloads.length payloads edges p hd hp

theorem release_terminates_bounded (directRefs payloads : List PayloadId)
    (edges : List (PayloadId × PayloadId)) : releasePayloads directRefs payloads edges ⊆ payloads := by
  exact releaseFuel_subset directRefs payloads.length payloads edges

abbrev SessionId := Nat
structure SessionRow where
  running : Bool
  pinned : Bool
  references : List SessionId
abbrev SessionTable := NokoSpec.Common.Rel.Table SessionId SessionRow
inductive FamilyDeleteDecision where
  | allowed | blockedRunning | blockedPinned | blockedExternalRef
  deriving DecidableEq, Repr

def decideFamilyDeletion (family : List SessionId) (tbl : SessionTable) : FamilyDeleteDecision :=
  if tbl.any (fun row => family.contains row.1 && row.2.running) then .blockedRunning
  else if tbl.any (fun row => family.contains row.1 && row.2.pinned) then .blockedPinned
  else if tbl.any (fun row => !family.contains row.1 && row.2.references.any family.contains) then .blockedExternalRef
  else .allowed

def eraseFamily (family : List SessionId) (tbl : SessionTable) : SessionTable :=
  family.foldl (fun t id => NokoSpec.Common.Rel.Table.erase id t) tbl

def deleteFamily (family : List SessionId) (tbl : SessionTable) : SessionTable :=
  if decideFamilyDeletion family tbl == .allowed then eraseFamily family tbl else tbl

theorem family_delete_blocks_running_pinned_external (family : List SessionId) (tbl : SessionTable)
    (h : tbl.any (fun row => family.contains row.1 && row.2.running) = true ∨
      tbl.any (fun row => family.contains row.1 && row.2.pinned) = true ∨
      tbl.any (fun row => !family.contains row.1 && row.2.references.any family.contains) = true) :
    decideFamilyDeletion family tbl ≠ .allowed ∧ deleteFamily family tbl = tbl := by
  have hd : decideFamilyDeletion family tbl ≠ .allowed := by
    unfold decideFamilyDeletion
    split
    · decide
    · split
      · decide
      · split
        · decide
        · rcases h with h | h | h <;> contradiction
  exact ⟨hd, by simp [deleteFamily, hd]⟩

theorem eraseFamily_preserves_external (family : List SessionId) (tbl : SessionTable) (other : SessionId)
    (h : other ∉ family) : NokoSpec.Common.Rel.Table.lookup other (eraseFamily family tbl) =
      NokoSpec.Common.Rel.Table.lookup other tbl := by
  induction family generalizing tbl with
  | nil => rfl
  | cons id rest ih =>
    simp only [List.mem_cons, not_or] at h
    simp only [eraseFamily, List.foldl_cons]
    change NokoSpec.Common.Rel.Table.lookup other (eraseFamily rest (NokoSpec.Common.Rel.Table.erase id tbl)) = _
    rw [ih _ h.2]
    exact NokoSpec.Common.Rel.Table.erase_frame id other tbl h.1

theorem family_delete_preserves_external_sessions (family : List SessionId) (tbl : SessionTable)
    (other : SessionId) (h : other ∉ family) :
    NokoSpec.Common.Rel.Table.lookup other (deleteFamily family tbl) =
      NokoSpec.Common.Rel.Table.lookup other tbl := by
  simp only [deleteFamily]
  split
  · exact eraseFamily_preserves_external family tbl other h
  · rfl

theorem discard_never_readonly_or_defs_or_newer (writable : Bool) (stamped : Nat)
    (heads legacy : Bool) (h : writable = false ∨ heads = true ∨ stamped ≥ currentGeneration ∨
      hasCompletePath stamped currentGeneration registeredSources = true) :
    decideDiscard writable stamped registeredSources heads legacy = false := by
  rcases h with h | h | h | h <;> simp_all [decideDiscard, Nat.not_lt_of_ge]

theorem orphan_sidecars_block_fresh_without_authority (lock root verified : Bool)
    (files : DiskFiles) (faults : RemovalFaults) (hm : files.mainDbPresent = false)
    (ho : files.walPresent = true ∨ files.shmPresent = true) :
    canCreateFreshStore files = false ∧
      reopenOrphanSidecars false lock root verified files faults = (.noOp, files) := by
  rcases ho with hw | hs
  · simp [canCreateFreshStore, reopenOrphanSidecars, hm, hw]
  · simp [canCreateFreshStore, reopenOrphanSidecars, hm, hs]

theorem pending_cancel_allows_non_terminal (s incoming : SnapshotMeta) (pc ph ic : Bool)
    (hs : s.status.isTerminal = false) (hi : incoming.status.isTerminal = false) :
    decideTerminalWrite true (some s) incoming pc ph ic = .allowed := by
  simp [decideTerminalWrite, hs, hi]

theorem pending_handover_allows_stalled_failure (s incoming : SnapshotMeta) (pc ic : Bool)
    (hs : s.status.isTerminal = false) (hi : incoming.status = .failed)
    (hf : incoming.failureKind = some .stalled) :
    decideTerminalWrite true (some s) incoming pc true ic = .allowed := by
  simp only [decideTerminalWrite, Bool.not_true, Bool.false_eq_true, ↓reduceIte, hs]
  simp [hi, hf, SessionStatus.isTerminal]
  intro _
  decide

theorem pending_cancel_blocks_ordinary_terminal (s incoming : SnapshotMeta) (ph : Bool)
    (hs : s.status.isTerminal = false) (hi : incoming.status.isTerminal = true)
    (hex : (incoming.status == .failed && incoming.failureKind == some .stalled && ph) = false) :
    decideTerminalWrite true (some s) incoming true ph false = .cancellationPending := by
  simp [decideTerminalWrite, hs, hi, hex]

theorem discard_success_iff_clean_fresh (auth : DiscardAuthority) (eligible : Bool)
    (files : DiskFiles) (faults : RemovalFaults)
    (h : (executeDiscard auth eligible files faults).1 = .discarded) :
    canCreateFreshStore (executeDiscard auth eligible files faults).2 = true ∧
      auth.exclusiveDirectoryControl = true ∧ eligible = true := by
  simp only [executeDiscard] at h ⊢
  repeat' first | split at h | split
  all_goals simp_all [canCreateFreshStore]

theorem discard_sidecar_failure_blocks_fresh_and_retires_main (auth : DiscardAuthority)
    (eligible : Bool) (files : DiskFiles) (faults : RemovalFaults)
    (h : (executeDiscard auth eligible files faults).1 = .failed true) :
    (executeDiscard auth eligible files faults).2.mainDbPresent = false ∧
      canCreateFreshStore (executeDiscard auth eligible files faults).2 = false := by
  simp only [executeDiscard] at h ⊢
  repeat' first | split at h | split
  all_goals simp_all [canCreateFreshStore]

theorem sidecar_failure_is_partial (auth : DiscardAuthority) (eligible : Bool)
    (files : DiskFiles) (faults : RemovalFaults)
    (ha : (auth.exclusiveDirectoryControl && auth.holdsSchemaLock && auth.privateOwnerRoot &&
      auth.dbEntryVerified && auth.sidecarsVerified && eligible) = true)
    (hm : faults.mainUnlinkFails = false)
    (hf : (files.walPresent && faults.walUnlinkFails) = true ∨
      (files.shmPresent && faults.shmUnlinkFails) = true) :
    (executeDiscard auth eligible files faults).1 = .failed true := by
  rcases hf with hw | hs
  · simp [executeDiscard, ha, hm, hw]
  · simp only [executeDiscard, ha, ↓reduceIte, hm, Bool.false_eq_true]
    split <;> simp_all

section GitRecovery

-- The store and catalog supply these identities. The workflow cannot select them.
structure GitRecoveryBinding where
  owner : String
  rootRun : String
  revision : String
  execution : String
  capability : String
  deriving DecidableEq

def admitsGitRecovery (rootRun : Bool) (liveClaim : Option Nat) (requestedClaim : Nat)
    (persisted requested : GitRecoveryBinding) : Bool :=
  rootRun && decide (liveClaim = some requestedClaim) && decide (persisted = requested)

inductive GitRecoveryEvidence where
  | checkedNoEffect | attributedCommit | uncertain
  deriving DecidableEq

inductive GitRecoverySettlement where
  | retainAttempt | settleNoEffect | settleCommit
  deriving DecidableEq

def decideGitRecovery (admitted : Bool) (evidence : GitRecoveryEvidence) : GitRecoverySettlement :=
  if admitted then
    match evidence with
    | .checkedNoEffect => .settleNoEffect
    | .attributedCommit => .settleCommit
    | .uncertain => .retainAttempt
  else .retainAttempt

theorem stale_git_claim_retains_attempt (rootRun : Bool) (liveClaim : Option Nat) (requestedClaim : Nat)
    (persisted requested : GitRecoveryBinding) (evidence : GitRecoveryEvidence)
    (stale : liveClaim ≠ some requestedClaim) :
    decideGitRecovery (admitsGitRecovery rootRun liveClaim requestedClaim persisted requested)
      evidence = .retainAttempt := by
  simp [decideGitRecovery, admitsGitRecovery, stale]

theorem mismatched_git_binding_retains_attempt (rootRun : Bool) (liveClaim : Option Nat) (requestedClaim : Nat)
    (persisted requested : GitRecoveryBinding) (evidence : GitRecoveryEvidence)
    (mismatch : persisted ≠ requested) :
    decideGitRecovery (admitsGitRecovery rootRun liveClaim requestedClaim persisted requested)
      evidence = .retainAttempt := by
  simp [decideGitRecovery, admitsGitRecovery, mismatch]

theorem missing_git_claim_retains_attempt (requestedClaim : Nat)
    (persisted requested : GitRecoveryBinding) (evidence : GitRecoveryEvidence) :
    decideGitRecovery (admitsGitRecovery true none requestedClaim persisted requested)
      evidence = .retainAttempt := by
  simp [decideGitRecovery, admitsGitRecovery]

theorem nonroot_git_claim_retains_attempt (liveClaim : Option Nat) (requestedClaim : Nat)
    (persisted requested : GitRecoveryBinding) (evidence : GitRecoveryEvidence) :
    decideGitRecovery (admitsGitRecovery false liveClaim requestedClaim persisted requested)
      evidence = .retainAttempt := by
  simp [decideGitRecovery, admitsGitRecovery]

theorem current_git_claim_settles_exact_effect (generation : Nat) (binding : GitRecoveryBinding) :
    decideGitRecovery (admitsGitRecovery true (some generation) generation binding binding) .attributedCommit =
      .settleCommit := by
  simp [decideGitRecovery, admitsGitRecovery]

theorem checked_git_refusal_settles_without_effect :
    decideGitRecovery true .checkedNoEffect = .settleNoEffect := rfl

theorem uncertain_git_effect_retains_attempt (admitted : Bool) :
    decideGitRecovery admitted .uncertain = .retainAttempt := by
  cases admitted <;> rfl

end GitRecovery

section DispatchClaim

/-- The owner and executor identities come from the store and host registration. -/
structure DispatchBinding where
  session : String
  owner : String
  execution : String
  generation : String
  deriving DecidableEq

/-- Models the active-attempt and ancestor checks on direct route publication. -/
def admitsDirectRoute (active : Option DispatchBinding) (requested : DispatchBinding)
    (snapshotMatches executionRunning ancestorsActive : Bool) (hostIdentity : String) : Bool :=
  decide (active = some requested) && snapshotMatches && executionRunning && ancestorsActive &&
    !requested.generation.isEmpty && !hostIdentity.isEmpty

theorem stale_generation_denies_direct_route (active requested : DispatchBinding)
    (snapshotMatches executionRunning ancestorsActive : Bool) (identity : String)
    (stale : active.generation ≠ requested.generation) :
    admitsDirectRoute (some active) requested snapshotMatches executionRunning ancestorsActive
      identity = false := by
  have mismatch : active ≠ requested := fun equal => stale (congrArg DispatchBinding.generation equal)
  simp [admitsDirectRoute, mismatch]

theorem stale_execution_denies_direct_route (active requested : DispatchBinding)
    (snapshotMatches executionRunning ancestorsActive : Bool) (identity : String)
    (stale : active.execution ≠ requested.execution) :
    admitsDirectRoute (some active) requested snapshotMatches executionRunning ancestorsActive
      identity = false := by
  have mismatch : active ≠ requested := fun equal => stale (congrArg DispatchBinding.execution equal)
  simp [admitsDirectRoute, mismatch]

theorem inactive_ancestor_denies_direct_route (active : Option DispatchBinding)
    (requested : DispatchBinding) (snapshotMatches executionRunning : Bool) (identity : String) :
    admitsDirectRoute active requested snapshotMatches executionRunning false identity = false := by
  simp [admitsDirectRoute]

end DispatchClaim

end NokoSpec.Core.SessionStore
