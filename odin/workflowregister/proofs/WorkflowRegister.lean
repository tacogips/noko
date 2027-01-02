-- Obligations of `noko workflow register|self-improve`
-- (docs/migration/noko-legacy-workflow-register.md).
--
-- The definitions mirror odin/workflowregister/decide.odin.
-- (1) A dry run changes nothing. (2) Registration of an existing workflow
-- mutates exactly when overwrite is requested on a live, owned, unclaimed one.
-- (3) An apply mutates only with every verified fact and the pinned digest.
-- No `sorry`, no admits and no added axioms.

namespace WorkflowRegister

structure Workflow where
  present : Bool
  live : Bool
  userOwned : Bool
  claimed : Bool
  active : Bool
  revision : Nat
  digest : Nat
  settled : Bool
  deriving DecidableEq

inductive RegisterDecision where
  | create
  | overwriteHead
  | duplicateRefused
  | ownershipConflict
  | deletedRefused
  deriving DecidableEq

def decideRegister (w : Workflow) (overwrite : Bool) : RegisterDecision :=
  if w.present = false then .create
  else if w.live = false then .deletedRefused
  else if w.userOwned = false ∨ w.claimed = true then .ownershipConflict
  else if overwrite = false then .duplicateRefused
  else .overwriteHead

def registerStep (w : Workflow) (overwrite : Bool) (content : Nat) : Workflow × Bool :=
  match decideRegister w overwrite with
  | .create =>
    ({ w with present := true, live := true, userOwned := true, active := true,
              revision := w.revision + 1, digest := content }, true)
  | .overwriteHead => ({ w with revision := w.revision + 1, digest := content }, true)
  | .duplicateRefused => (w, false)
  | .ownershipConflict => (w, false)
  | .deletedRefused => (w, false)

inductive Mode where
  | dryRun
  | apply
  deriving DecidableEq

structure Request where
  mode : Mode
  sessionConfirmed : Bool
  sessionSucceeded : Bool
  evidenceMatches : Bool
  proposalMatches : Bool
  changeSetPresent : Bool
  expectedPresent : Bool
  reasonNonBlank : Bool
  changeSetMatches : Bool
  baseRevisionMatches : Bool
  expectedDigest : Nat
  derivedDigest : Nat

inductive Outcome where
  | propose
  | applyCommit
  | replayedApplied
  | definitionConflict
  | changeSetMismatch
  | proposalMismatch
  | digestMismatch
  | missingApplyArguments
  | sessionEvidenceMissing
  | workflowUnavailable
  deriving DecidableEq

def available (w : Workflow) : Bool := w.present && w.live && w.userOwned && w.active

def decideSelfImprove (w : Workflow) (q : Request) : Outcome :=
  if q.sessionConfirmed = false ∨ q.sessionSucceeded = false ∨ q.evidenceMatches = false then
    .sessionEvidenceMissing
  else if available w = false then .workflowUnavailable
  else if q.proposalMatches = false then .proposalMismatch
  else if q.mode = .dryRun then
    if q.baseRevisionMatches = false then .definitionConflict else .propose
  else if q.changeSetPresent = false ∨ q.expectedPresent = false ∨ q.reasonNonBlank = false then
    .missingApplyArguments
  else if q.changeSetMatches = false then .changeSetMismatch
  else if w.settled = true then .replayedApplied
  else if q.baseRevisionMatches = false then .definitionConflict
  else if q.expectedDigest ≠ q.derivedDigest then .digestMismatch
  else .applyCommit

def selfImproveStep (w : Workflow) (q : Request) : Workflow × Bool :=
  if decideSelfImprove w q = .applyCommit then
    ({ w with revision := w.revision + 1, digest := q.expectedDigest, settled := true }, true)
  else (w, false)

theorem dry_run_immutable (w : Workflow) (q : Request) (h : q.mode = .dryRun) :
    selfImproveStep w q = (w, false) := by
  have never : decideSelfImprove w q ≠ .applyCommit := by
    unfold decideSelfImprove
    repeat' split
    all_goals simp_all
  simp [selfImproveStep, never]

theorem overwrite_gating (w : Workflow) (overwrite : Bool) (content : Nat) (h : w.present = true) :
    ((registerStep w overwrite content).2 = true ↔
      overwrite = true ∧ w.userOwned = true ∧ w.live = true ∧ w.claimed = false) ∧
    ((registerStep w overwrite content).2 = false → (registerStep w overwrite content).1 = w) ∧
    ((registerStep w overwrite content).2 = true →
      (registerStep w overwrite content).1.revision = w.revision + 1) := by
  obtain ⟨present, live, userOwned, claimed, active, revision, digest, settled⟩ := w
  cases present <;> cases live <;> cases userOwned <;> cases claimed <;> cases overwrite <;>
    simp_all [registerStep, decideRegister]

theorem digest_pinned_apply (w : Workflow) (q : Request) (mutated : (selfImproveStep w q).2 = true) :
    q.sessionConfirmed = true ∧ q.sessionSucceeded = true ∧ q.evidenceMatches = true ∧
    q.changeSetMatches = true ∧ q.expectedDigest = q.derivedDigest ∧ q.reasonNonBlank = true ∧
    q.baseRevisionMatches = true ∧ (selfImproveStep w q).1.digest = q.expectedDigest ∧
    (selfImproveStep w q).1.revision = w.revision + 1 := by
  have commit : decideSelfImprove w q = .applyCommit := by
    unfold selfImproveStep at mutated
    split at mutated
    · assumption
    · simp at mutated
  have facts : q.sessionConfirmed = true ∧ q.sessionSucceeded = true ∧ q.evidenceMatches = true ∧
      q.changeSetMatches = true ∧ q.expectedDigest = q.derivedDigest ∧ q.reasonNonBlank = true ∧
      q.baseRevisionMatches = true := by
    unfold decideSelfImprove at commit
    repeat' split at commit
    all_goals simp_all
  obtain ⟨confirmed, succeeded, evidence, changeSet, pinned, reason, base⟩ := facts
  refine ⟨confirmed, succeeded, evidence, changeSet, pinned, reason, base, ?_, ?_⟩ <;>
    simp [selfImproveStep, commit]

end WorkflowRegister
