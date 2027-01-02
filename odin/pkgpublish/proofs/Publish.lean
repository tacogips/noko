-- Proofs for `decide_commit` in `odin/pkgpublish/publish.odin`:
--   1. A commit happens exactly when every admission predicate holds.
--   2. Dry runs, deferred pull requests, dirty checkouts, stale sources and
--      invalid options never commit.
--   3. Any sequence of refused attempts keeps the published registry and the
--      write count.
-- Out of scope: Odin compilation, filesystem system calls, SHA-256 hashing and
-- git process execution remain native verification obligations.

namespace Publish

inductive Decision where
  | prBaseWithoutCreatePr | livePrDeferred | unconfirmed | invalidBranch
  | invalidSource | packageIdMismatch | invalidRegistry | noLocalPath | dryRun
  | dirtyCheckout | destinationExists | staleSource | notStaged | notFlushed | commit
  deriving DecidableEq

structure Attempt where
  prBaseWithoutCreatePr : Bool
  createPr : Bool
  dryRun : Bool
  confirmed : Bool
  validBranch : Bool
  sourceValid : Bool
  packageIdMatch : Bool
  validRegistryId : Bool
  hasLocalPath : Bool
  capturedDigest : String
  currentDigest : String
  dirtyCheckout : Bool
  destinationExists : Bool
  staged : Bool
  flushed : Bool

def decideCommit (a : Attempt) : Decision :=
  if a.prBaseWithoutCreatePr = true then .prBaseWithoutCreatePr
  else if a.createPr = true ∧ a.dryRun = false then .livePrDeferred
  else if a.dryRun = false ∧ a.confirmed = false then .unconfirmed
  else if a.validBranch = false then .invalidBranch
  else if a.sourceValid = false then .invalidSource
  else if a.packageIdMatch = false then .packageIdMismatch
  else if a.validRegistryId = false then .invalidRegistry
  else if a.hasLocalPath = false then .noLocalPath
  else if a.dryRun = true then .dryRun
  else if a.dirtyCheckout = true then .dirtyCheckout
  else if a.destinationExists = true then .destinationExists
  else if a.capturedDigest ≠ a.currentDigest then .staleSource
  else if a.staged = false then .notStaged
  else if a.flushed = false then .notFlushed
  else .commit

def Admitted (a : Attempt) : Prop :=
  a.prBaseWithoutCreatePr = false ∧ a.createPr = false ∧ a.dryRun = false ∧
  a.confirmed = true ∧ a.validBranch = true ∧ a.sourceValid = true ∧
  a.packageIdMatch = true ∧ a.validRegistryId = true ∧ a.hasLocalPath = true ∧
  a.dirtyCheckout = false ∧ a.destinationExists = false ∧
  a.capturedDigest = a.currentDigest ∧ a.staged = true ∧ a.flushed = true

-- A committing chain must have passed each refusing guard.
theorem passed_guard {c : Prop} [Decidable c] {refusal rest : Decision}
    (h : (if c then refusal else rest) = .commit) (differs : refusal ≠ .commit) :
    ¬c ∧ rest = .commit := by
  split at h
  · exact absurd h differs
  · exact ⟨‹¬c›, h⟩

theorem true_of_not_false {b : Bool} (h : ¬b = false) : b = true := by
  cases b
  · exact absurd rfl h
  · rfl

theorem false_of_not_true {b : Bool} (h : ¬b = true) : b = false := by
  cases b
  · rfl
  · exact absurd rfl h

theorem committed_iff_admitted (a : Attempt) : decideCommit a = .commit ↔ Admitted a := by
  unfold decideCommit Admitted
  constructor
  · intro h
    obtain ⟨noOrphanBase, h⟩ := passed_guard h (by decide)
    obtain ⟨noLivePr, h⟩ := passed_guard h (by decide)
    obtain ⟨notUnconfirmed, h⟩ := passed_guard h (by decide)
    obtain ⟨branchOk, h⟩ := passed_guard h (by decide)
    obtain ⟨sourceOk, h⟩ := passed_guard h (by decide)
    obtain ⟨idOk, h⟩ := passed_guard h (by decide)
    obtain ⟨registryOk, h⟩ := passed_guard h (by decide)
    obtain ⟨pathOk, h⟩ := passed_guard h (by decide)
    obtain ⟨notDryRun, h⟩ := passed_guard h (by decide)
    obtain ⟨clean, h⟩ := passed_guard h (by decide)
    obtain ⟨absent, h⟩ := passed_guard h (by decide)
    obtain ⟨fresh, h⟩ := passed_guard h (by decide)
    obtain ⟨staged, h⟩ := passed_guard h (by decide)
    obtain ⟨flushed, _⟩ := passed_guard h (by decide)
    have live : a.dryRun = false := false_of_not_true notDryRun
    have noPr : a.createPr = false := false_of_not_true (fun pr => noLivePr ⟨pr, live⟩)
    have confirmed : a.confirmed = true :=
      true_of_not_false (fun refused => notUnconfirmed ⟨live, refused⟩)
    exact ⟨false_of_not_true noOrphanBase, noPr, live, confirmed,
      true_of_not_false branchOk, true_of_not_false sourceOk, true_of_not_false idOk,
      true_of_not_false registryOk, true_of_not_false pathOk, false_of_not_true clean,
      false_of_not_true absent, Decidable.not_not.mp fresh, true_of_not_false staged,
      true_of_not_false flushed⟩
  · intro h
    obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14⟩ := h
    simp [h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14]

theorem dry_run_never_commits (a : Attempt) (h : a.dryRun = true) : decideCommit a ≠ .commit := by
  intro c
  have admitted := (committed_iff_admitted a).mp c
  unfold Admitted at admitted
  simp_all

theorem deferred_pr_never_commits (a : Attempt) (h : a.createPr = true ∧ a.dryRun = false) :
    decideCommit a ≠ .commit := by
  intro c
  have admitted := (committed_iff_admitted a).mp c
  unfold Admitted at admitted
  simp_all

theorem dirty_checkout_never_commits (a : Attempt) (h : a.dirtyCheckout = true) :
    decideCommit a ≠ .commit := by
  intro c
  have admitted := (committed_iff_admitted a).mp c
  unfold Admitted at admitted
  simp_all

theorem stale_source_never_commits (a : Attempt) (h : a.capturedDigest ≠ a.currentDigest) :
    decideCommit a ≠ .commit := by
  intro c
  have admitted := (committed_iff_admitted a).mp c
  unfold Admitted at admitted
  simp_all

theorem invalid_options_never_commit (a : Attempt)
    (h : a.prBaseWithoutCreatePr = true ∨ a.validBranch = false ∨ a.packageIdMatch = false ∨
      a.validRegistryId = false ∨ a.hasLocalPath = false) :
    decideCommit a ≠ .commit := by
  intro c
  have admitted := (committed_iff_admitted a).mp c
  unfold Admitted at admitted
  rcases h with h | h | h | h | h <;> simp_all

structure Registry where
  published : List String
  writes : Nat

def applyAttempt (r : Registry) (a : Attempt) : Registry :=
  if decideCommit a = .commit then
    { published := r.published ++ [a.currentDigest], writes := r.writes + 1 }
  else r

theorem refusals_preserve_registry (r : Registry) (attempts : List Attempt)
    (h : ∀ a ∈ attempts, decideCommit a ≠ .commit) : attempts.foldl applyAttempt r = r := by
  induction attempts generalizing r with
  | nil => rfl
  | cons a rest ih =>
    have first_refused : decideCommit a ≠ .commit := h a (by simp)
    have unchanged : applyAttempt r a = r := by simp [applyAttempt, first_refused]
    rw [List.foldl_cons, unchanged]
    exact ih r (fun b member => h b (by simp [member]))

end Publish
