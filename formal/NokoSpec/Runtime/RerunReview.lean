import Std

namespace NokoSpec.Runtime.RerunReview

structure ReviewIdentity where
  owner : String
  session : String
  execution : String
  gate : String
  workflowDigest : String
  outputDigest : String
  deriving DecidableEq, Repr

structure Publication where
  identity : ReviewIdentity
  validatedGate : Bool
  acceptedOutput : Bool
  committed : Bool
  deriving DecidableEq, Repr

def receipt (publication : Publication) : Option ReviewIdentity :=
  if publication.validatedGate && publication.acceptedOutput && publication.committed
  then some publication.identity
  else none

-- The stored receipt is loaded from publisher-owned state. A review document
-- or an ordinary execution's payload contributes neither a receipt nor a grant.
def mayReplay (stored : Option ReviewIdentity) (expected : ReviewIdentity) : Bool :=
  decide (stored = some expected)

theorem uncommitted_review_cannot_replay (publication : Publication)
    (expected : ReviewIdentity) (uncommitted : publication.committed = false) :
    mayReplay (receipt publication) expected = false := by
  simp [receipt, mayReplay, uncommitted]

theorem ordinary_step_cannot_replay (publication : Publication)
    (expected : ReviewIdentity) (ordinary : publication.validatedGate = false) :
    mayReplay (receipt publication) expected = false := by
  simp [receipt, mayReplay, ordinary]

theorem replay_requires_exact_identity (stored expected : ReviewIdentity)
    (allowed : mayReplay (some stored) expected = true) : stored = expected := by
  simpa [mayReplay] using allowed

structure ReadWitness where
  session : String
  owner : String
  snapshotDigest : String
  deriving DecidableEq, Repr

-- The review read set includes ancestors outside the retained execution prefix.
def mayCommit (expectedPrefix livePrefix expectedReviews liveReviews : List ReadWitness) : Bool :=
  decide (expectedPrefix = livePrefix ∧ expectedReviews = liveReviews)

theorem unchanged_prefix_does_not_admit_changed_review_origin
    (retained expectedReviews liveReviews : List ReadWitness)
    (changed : expectedReviews ≠ liveReviews) :
    mayCommit retained retained expectedReviews liveReviews = false := by
  simp [mayCommit, changed]

theorem rerun_commit_requires_both_exact_read_sets
    (expectedPrefix livePrefix expectedReviews liveReviews : List ReadWitness)
    (allowed : mayCommit expectedPrefix livePrefix expectedReviews liveReviews = true) :
    expectedPrefix = livePrefix ∧ expectedReviews = liveReviews := by
  simpa [mayCommit] using allowed

end NokoSpec.Runtime.RerunReview
