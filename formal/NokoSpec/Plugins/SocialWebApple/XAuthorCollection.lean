namespace NokoSpec.Plugins.SocialWebApple.XAuthorCollection

/-- Preconditions for a paid search, after the collector has read the account.
`cursorPreflight` summarizes validation of all imported shard checkpoints. -/
structure SearchGate where
  ownerVerified : Bool
  cursorPreflight : Bool
  budgetAvailable : Bool
  deadlineAvailable : Bool

def canSearch (gate : SearchGate) : Bool :=
  gate.ownerVerified && gate.cursorPreflight && gate.budgetAvailable && gate.deadlineAvailable

theorem search_requires_owner_and_cursor_preflight (gate : SearchGate)
    (allowed : canSearch gate = true) :
    gate.ownerVerified = true ∧ gate.cursorPreflight = true := by
  simp [canSearch, Bool.and_eq_true] at allowed
  exact allowed.1.1

theorem exhausted_deadline_blocks_search (gate : SearchGate)
    (expired : gate.deadlineAvailable = false) : canSearch gate = false := by
  simp [canSearch, expired]

/-- Time boundaries are in a common UTC unit. The caller establishes that
the recorded coverage is complete and belongs to the same account and query. -/
structure Window where
  start : Nat
  stop : Nat
  deriving DecidableEq, Repr

def reusableCoverage (request covered : Window) (utcDayStart : Nat) : Option Window :=
  let start := max request.start covered.start
  let stop := min (min request.stop covered.stop) utcDayStart
  if start < stop then some ⟨start, stop⟩ else none

theorem reused_coverage_is_within_both_windows_and_older_than_billing_day
    (request covered : Window) (utcDayStart : Nat) (reuse : Window)
    (selected : reusableCoverage request covered utcDayStart = some reuse) :
    request.start ≤ reuse.start ∧ covered.start ≤ reuse.start ∧ reuse.start < reuse.stop ∧
    reuse.stop ≤ request.stop ∧ reuse.stop ≤ covered.stop ∧ reuse.stop ≤ utcDayStart := by
  dsimp [reusableCoverage] at selected
  split at selected
  next nonempty =>
    cases selected
    exact ⟨Nat.le_max_left .., Nat.le_max_right .., nonempty,
      Nat.le_trans (Nat.min_le_left ..) (Nat.min_le_left ..),
      Nat.le_trans (Nat.min_le_left ..) (Nat.min_le_right ..), Nat.min_le_right ..⟩
  next => contradiction

/-- The saved high-water mark advances only after a successful, finished scan.
An open cursor is returned separately so a later turn can resume it. -/
def savedSince (previous highWater : Option String) (finished failed : Bool) : Option String :=
  if finished && !failed then highWater else previous

theorem unfinished_scan_preserves_saved_since (previous highWater : Option String) (failed : Bool) :
    savedSince previous highWater false failed = previous := rfl

theorem failed_scan_preserves_saved_since (previous highWater : Option String) (finished : Bool) :
    savedSince previous highWater finished true = previous := by
  simp [savedSince]

#guard reusableCoverage ⟨10, 20⟩ ⟨5, 15⟩ 13 == some ⟨10, 13⟩
#guard reusableCoverage ⟨10, 20⟩ ⟨5, 15⟩ 10 == none

end NokoSpec.Plugins.SocialWebApple.XAuthorCollection
