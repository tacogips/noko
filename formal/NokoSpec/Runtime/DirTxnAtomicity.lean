import Std

namespace NokoSpec.Runtime.DirTxnAtomicity

inductive TxnPhase where
  | preparing | prepared | committing | liveMoved | published | committed | failed | recovered
  deriving DecidableEq, Repr

def TxnPhase.isTerminal : TxnPhase → Bool
  | .committed | .failed | .recovered => true
  | _ => false

inductive TxnKind where | apply | restore deriving DecidableEq, Repr
inductive DirContent where | absent | before | after | corrupt deriving DecidableEq, Repr
inductive MarkerState where
  | absent | complete | sidecarOnly (digestMatchesOwner : Bool) | recordOnly | nonRegular
  deriving DecidableEq, Repr
structure DiskState where
  live : DirContent
  rollback : DirContent
  staging : DirContent
  stableMarker : MarkerState
  activeMarker : MarkerState
  deriving DecidableEq, Repr
inductive RecoveryAction where
  | noOp | rollbackPreCommit | restoreRollback | rollForward
  | cleanupCommitted | cleanupFailed | cleanupRecovered | ambiguousNoAction
  deriving DecidableEq, Repr

def validateTransition : TxnPhase → TxnPhase → Bool
  | .preparing, .prepared | .preparing, .failed | .preparing, .recovered
  | .prepared, .committing | .prepared, .failed | .prepared, .recovered
  | .committing, .liveMoved | .committing, .recovered
  | .liveMoved, .published | .liveMoved, .recovered
  | .published, .committed => true
  | _, _ => false

structure GenerationRecord where
  sequence : Nat
  phase : TxnPhase
  verification : Option String
  diagnostics : List String
  deriving DecidableEq, Repr

def validTail : GenerationRecord → List GenerationRecord → Bool
  | _, [] => true
  | prev, next :: rest =>
    next.sequence == prev.sequence + 1 && validateTransition prev.phase next.phase &&
    (next.verification == prev.verification ||
      (prev.phase == .preparing && prev.verification == none && next.verification != none)) &&
    prev.diagnostics.isPrefixOf next.diagnostics && validTail next rest

def validGenerationChain : List GenerationRecord → Bool
  | [] => false
  | first :: rest => first.sequence == 1 && first.phase == .preparing && first.verification == none && validTail first rest

def markerOK (terminal : Bool) : MarkerState → Bool
  | .absent | .complete => true
  | .sidecarOnly b => terminal && b
  | _ => false

def clean (live : DirContent) : DiskState := ⟨live, .absent, .absent, .absent, .absent⟩

def decideRecovery (p : TxnPhase) (d : DiskState) : RecoveryAction :=
  if !(markerOK p.isTerminal d.stableMarker && markerOK p.isTerminal d.activeMarker) then
    .ambiguousNoAction
  else if !p.isTerminal && (d.stableMarker != .complete || d.activeMarker != .complete) then
    .ambiguousNoAction
  else
    match p, d.live, d.rollback, d.staging with
    | .preparing, .before, .absent, .after
    | .prepared, .before, .absent, .after
    | .committing, .before, .absent, .after => .rollbackPreCommit
    | .committing, .absent, .before, .after
    | .liveMoved, .absent, .before, .after => .restoreRollback
    | .liveMoved, .after, .before, .absent
    | .published, .after, .before, .absent => .rollForward
    | .committed, .after, .absent, .absent =>
      if d.stableMarker == .absent && d.activeMarker == .absent then .noOp else .cleanupCommitted
    | .committed, .after, .before, .absent => .cleanupCommitted
    | .failed, .before, .absent, .absent =>
      if d.stableMarker == .absent && d.activeMarker == .absent then .noOp else .cleanupFailed
    | .failed, .before, .absent, .after => .cleanupFailed
    | .recovered, .before, .absent, .absent =>
      if d.stableMarker == .absent && d.activeMarker == .absent then .noOp else .cleanupRecovered
    | _, _, _, _ => .ambiguousNoAction

def decideDetachedRecovery (p : TxnPhase) (stored : Option String)
    (expected actual : String) : RecoveryAction :=
  if stored == some expected && expected == actual then
    match p with
    | .published => .rollForward
    | .preparing | .prepared | .committing | .liveMoved => .rollbackPreCommit
    | _ => .ambiguousNoAction
  else .ambiguousNoAction

def applyRecovery (p : TxnPhase) (d : DiskState) : TxnPhase × DiskState :=
  match decideRecovery p d with
  | .rollbackPreCommit | .restoreRollback => (if p.isTerminal then p else .recovered, clean .before)
  | .rollForward => (if p.isTerminal then p else .committed, clean .after)
  | .cleanupCommitted => (p, clean .after)
  | .cleanupFailed | .cleanupRecovered => (p, clean .before)
  | .noOp | .ambiguousNoAction => (p, d)

-- Each constructor is a physical crash boundary, including both rename/journal gaps.
inductive ReachableCrashState : TxnPhase → DiskState → Prop where
  | preparing : ReachableCrashState .preparing ⟨.before, .absent, .after, .complete, .complete⟩
  | prepared : ReachableCrashState .prepared ⟨.before, .absent, .after, .complete, .complete⟩
  | committing : ReachableCrashState .committing ⟨.before, .absent, .after, .complete, .complete⟩
  | movedGap : ReachableCrashState .committing ⟨.absent, .before, .after, .complete, .complete⟩
  | liveMoved : ReachableCrashState .liveMoved ⟨.absent, .before, .after, .complete, .complete⟩
  | publishGap : ReachableCrashState .liveMoved ⟨.after, .before, .absent, .complete, .complete⟩
  | published : ReachableCrashState .published ⟨.after, .before, .absent, .complete, .complete⟩
  | committed : ReachableCrashState .committed ⟨.after, .before, .absent, .complete, .complete⟩
  | committedRemoved : ReachableCrashState .committed ⟨.after, .absent, .absent, .complete, .complete⟩
  | committedStableSide : ReachableCrashState .committed ⟨.after, .absent, .absent, .sidecarOnly true, .complete⟩
  | committedStableGone : ReachableCrashState .committed ⟨.after, .absent, .absent, .absent, .complete⟩
  | committedActiveSide : ReachableCrashState .committed ⟨.after, .absent, .absent, .absent, .sidecarOnly true⟩
  | committedClean : ReachableCrashState .committed (clean .after)
  | failedStaging : ReachableCrashState .failed ⟨.before, .absent, .after, .complete, .complete⟩
  | failedRemoved : ReachableCrashState .failed ⟨.before, .absent, .absent, .complete, .complete⟩
  | failedStableSide : ReachableCrashState .failed ⟨.before, .absent, .absent, .sidecarOnly true, .complete⟩
  | failedStableGone : ReachableCrashState .failed ⟨.before, .absent, .absent, .absent, .complete⟩
  | failedActiveSide : ReachableCrashState .failed ⟨.before, .absent, .absent, .absent, .sidecarOnly true⟩
  | failedClean : ReachableCrashState .failed (clean .before)
  | recoveredMarkers : ReachableCrashState .recovered ⟨.before, .absent, .absent, .complete, .complete⟩
  | recoveredStableSide : ReachableCrashState .recovered ⟨.before, .absent, .absent, .sidecarOnly true, .complete⟩
  | recoveredStableGone : ReachableCrashState .recovered ⟨.before, .absent, .absent, .absent, .complete⟩
  | recoveredActiveSide : ReachableCrashState .recovered ⟨.before, .absent, .absent, .absent, .sidecarOnly true⟩
  | recoveredClean : ReachableCrashState .recovered (clean .before)

theorem terminal_no_outgoing_transition (p p' : TxnPhase) (h : p.isTerminal = true) :
    validateTransition p p' = false := by
  cases p <;> cases p' <;> simp_all [TxnPhase.isTerminal, validateTransition]

theorem applyRecovery_preserves_terminal_phase (p : TxnPhase) (d : DiskState)
    (h : p.isTerminal = true) : (applyRecovery p d).1 = p := by
  simp only [applyRecovery]
  cases heq : decideRecovery p d <;> simp [h]

theorem reachable_crash_recovers_atomically (p : TxnPhase) (d : DiskState)
    (h : ReachableCrashState p d) :
    decideRecovery p d ≠ .ambiguousNoAction ∧
    (applyRecovery p d).1.isTerminal = true ∧
    (p.isTerminal = true → (applyRecovery p d).1 = p) ∧
    ((applyRecovery p d).2.live = .before ↔ (applyRecovery p d).1 = .failed ∨ (applyRecovery p d).1 = .recovered) ∧
    ((applyRecovery p d).2.live = .after ↔ (applyRecovery p d).1 = .committed) ∧
    (applyRecovery p d).2.rollback = .absent ∧ (applyRecovery p d).2.staging = .absent ∧
    (applyRecovery p d).2.stableMarker = .absent ∧ (applyRecovery p d).2.activeMarker = .absent := by
  cases h <;> decide

theorem preCommit_rolls_back (p : TxnPhase) (d : DiskState) (h : ReachableCrashState p d)
    (hp : p = .preparing ∨ p = .prepared ∨ (p = .committing ∧ d.live = .before)) :
    (applyRecovery p d).2.live = .before ∧
    ((applyRecovery p d).1 = .failed ∨ (applyRecovery p d).1 = .recovered) := by
  cases h <;> simp_all [applyRecovery, decideRecovery, markerOK, clean, TxnPhase.isTerminal]

theorem postPublish_rolls_forward (p : TxnPhase) (d : DiskState) (h : ReachableCrashState p d)
    (hp : p = .published ∨ p = .committed ∨ (p = .liveMoved ∧ d.live = .after)) :
    (applyRecovery p d).2.live = .after ∧ (applyRecovery p d).1 = .committed := by
  cases h <;> simp_all [applyRecovery, decideRecovery, markerOK, clean, TxnPhase.isTerminal]

theorem ambiguous_leaves_disk_unchanged (p : TxnPhase) (d : DiskState)
    (h : decideRecovery p d = .ambiguousNoAction) : applyRecovery p d = (p, d) := by
  simp [applyRecovery, h]

theorem recover_idempotent (p : TxnPhase) (d : DiskState) (h : ReachableCrashState p d) :
    decideRecovery (applyRecovery p d).1 (applyRecovery p d).2 = .noOp ∧
    applyRecovery (applyRecovery p d).1 (applyRecovery p d).2 = applyRecovery p d := by
  cases h <;> decide

inductive MutablePhase where
  | prepared | movingOriginal | originalBackedUp | publishingReplacement | replacementPublished
  deriving DecidableEq, Repr
inductive ConsolidationPhase where
  | prepared | replacementPublished | retiringSources | committed deriving DecidableEq, Repr
inductive RegistryRecovery where
  | discard | restore | finish | ambiguous deriving DecidableEq, Repr

-- `replacement` denotes a destination authenticated as the replacement digest.
def decideMutableRecovery (p : MutablePhase) (digestMatches hadOriginal destination backup replacement : Bool) : RegistryRecovery :=
  if !digestMatches then .ambiguous
  else if replacement then
    if destination then .finish else .ambiguous
  else if backup then
    if destination then .ambiguous else .restore
  else if hadOriginal then
    if destination && (p == .prepared || p == .movingOriginal) then .discard else .ambiguous
  else if destination then .ambiguous else .discard

-- Delete recovery also depends on whether activation removal was durably recorded.
def decideMutableDeletionRecovery (p : MutablePhase) (digestMatches original backup activationRemoved : Bool) : RegistryRecovery :=
  if !digestMatches then .ambiguous else
  match p, original, backup, activationRemoved with
  | .replacementPublished, false, _, true => .finish
  | .replacementPublished, false, true, false => .restore
  | .replacementPublished, true, false, false => .discard
  | .replacementPublished, _, _, _ => .ambiguous
  | _, false, true, _ => .restore
  | .prepared, true, false, _ | .movingOriginal, true, false, _ => .discard
  | _, _, _, _ => .ambiguous

def decideConsolidationRecovery (p : ConsolidationPhase) (digestMatches replacement backups : Bool) : RegistryRecovery :=
  if !digestMatches then .ambiguous else
  match p, replacement, backups with
  | .prepared, false, _ => .discard
  | _, true, _ => .finish
  | _, false, true => .restore
  | _, false, false => .ambiguous

theorem decideMutableRecovery_mismatch_ambiguous (p : MutablePhase) (a b c d : Bool) :
    decideMutableRecovery p false a b c d = .ambiguous := by rfl

theorem decideConsolidationRecovery_mismatch_ambiguous (p : ConsolidationPhase) (a b : Bool) :
    decideConsolidationRecovery p false a b = .ambiguous := by rfl

#guard decideRecovery .failed ⟨.before, .absent, .after, .complete, .complete⟩ == .cleanupFailed
#guard decideRecovery .committed ⟨.after, .absent, .absent, .absent, .sidecarOnly true⟩ == .cleanupCommitted
#guard decideRecovery .failed ⟨.before, .absent, .absent, .absent, .sidecarOnly true⟩ == .cleanupFailed
#guard decideRecovery .recovered ⟨.before, .absent, .absent, .absent, .sidecarOnly true⟩ == .cleanupRecovered
#guard decideRecovery .recovered ⟨.before, .absent, .absent, .absent, .sidecarOnly false⟩ == .ambiguousNoAction
#guard decideRecovery .recovered ⟨.before, .absent, .after, .complete, .complete⟩ == .ambiguousNoAction
#guard decideRecovery .prepared ⟨.before, .absent, .after, .absent, .complete⟩ == .ambiguousNoAction
#guard decideRecovery .failed ⟨.before, .absent, .absent, .recordOnly, .complete⟩ == .ambiguousNoAction
#guard decideRecovery .failed ⟨.before, .absent, .absent, .nonRegular, .complete⟩ == .ambiguousNoAction
#guard decideRecovery .committing ⟨.absent, .absent, .after, .complete, .complete⟩ == .ambiguousNoAction
#guard decideDetachedRecovery .published (some "x") "x" "y" == .ambiguousNoAction
#guard validGenerationChain [⟨1, .preparing, none, []⟩, ⟨2, .prepared, some "ok", ["note"]⟩]
#guard !validGenerationChain [⟨1, .preparing, none, []⟩, ⟨3, .prepared, none, []⟩]
#guard !validGenerationChain [⟨1, .preparing, none, ["x"]⟩, ⟨2, .prepared, none, []⟩]
#guard decideMutableDeletionRecovery .replacementPublished true false true true == .finish
#guard decideMutableDeletionRecovery .replacementPublished true false true false == .restore
#guard decideMutableRecovery .replacementPublished false true true true true == .ambiguous
#guard decideMutableRecovery .prepared true false false false false == .discard
#guard decideMutableRecovery .publishingReplacement true true false true false == .restore
#guard decideMutableRecovery .replacementPublished true true true true true == .finish
#guard decideMutableRecovery .originalBackedUp true true true true false == .ambiguous
#guard decideConsolidationRecovery .committed false true true == .ambiguous

end NokoSpec.Runtime.DirTxnAtomicity
