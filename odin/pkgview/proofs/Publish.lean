-- Proofs for `decide_publish` in `odin/pkgview/publish.odin`:
--   1. A commit happens exactly when every admission predicate holds.
--   2. Any sequence of reads, checks, stale captures and interrupted precommit
--      attempts keeps the previously accepted value.
-- Out of scope: Odin compilation, file I/O, compression and hashing.

namespace Publish

inductive Kind where
  | pack | add | indexDefault | indexFile
  deriving DecidableEq

inductive Outcome where
  | refused | checked | unchanged | committed
  deriving DecidableEq

structure Attempt where
  kind : Kind
  check : Bool
  valid : Bool
  cancelled : Bool
  overwrite : Bool
  staged : Bool
  flushed : Bool
  identical : Bool
  captured : String
  current : String
  expected : String
  destination : String

def isIndex : Kind → Bool
  | .indexDefault => true
  | .indexFile => true
  | _ => false

def outcome (a : Attempt) : Outcome :=
  if a.cancelled = true then .refused
  else if a.valid = false then .refused
  else if a.captured ≠ a.current then .refused
  else if a.expected ≠ a.destination then .refused
  else if a.check = true then
    if isIndex a.kind = true ∧ a.identical = false then .refused else .checked
  else if a.kind = .indexDefault ∧ a.identical = true then .unchanged
  else if a.kind = .pack ∧ a.destination ≠ "" ∧ a.overwrite = false then .refused
  else if a.staged = false then .refused
  else if a.flushed = false then .refused
  else .committed

def Admitted (a : Attempt) : Prop :=
  a.cancelled = false ∧ a.valid = true ∧ a.captured = a.current ∧ a.expected = a.destination ∧
  a.check = false ∧ ¬(a.kind = .indexDefault ∧ a.identical = true) ∧
  ¬(a.kind = .pack ∧ a.destination ≠ "" ∧ a.overwrite = false) ∧
  a.staged = true ∧ a.flushed = true

theorem committed_admits (a : Attempt) (h : outcome a = .committed) : Admitted a := by
  unfold outcome at h
  repeat' split at h
  -- `cases h` also succeeds on the committed branch and would leave its goal
  -- open, so each branch must be closed completely by one alternative.
  all_goals first
    | (cases h; done)
    | (unfold Admitted; simp_all; done)

theorem admitted_commits (a : Attempt) (h : Admitted a) : outcome a = .committed := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9⟩ := h
  unfold outcome
  repeat' split
  all_goals first
    | rfl
    | (exfalso; simp_all)

theorem committed_iff (a : Attempt) : outcome a = .committed ↔ Admitted a :=
  ⟨committed_admits a, admitted_commits a⟩

theorem check_never_commits (a : Attempt) (h : a.check = true) : outcome a ≠ .committed := by
  intro c
  have admitted := committed_admits a c
  unfold Admitted at admitted
  simp_all

theorem stale_never_commits (a : Attempt) (h : a.captured ≠ a.current) : outcome a ≠ .committed := by
  intro c
  exact h (committed_admits a c).2.2.1

theorem unflushed_never_commits (a : Attempt) (h : a.flushed = false) : outcome a ≠ .committed := by
  intro c
  have admitted := committed_admits a c
  unfold Admitted at admitted
  simp_all

def publish (accepted next : Nat) (a : Attempt) : Nat :=
  if outcome a = .committed then next else accepted

def history (accepted : Nat) : List (Attempt × Nat) → Nat
  | [] => accepted
  | (a, next) :: rest => history (publish accepted next a) rest

theorem refusals_preserve (accepted : Nat) (attempts : List (Attempt × Nat))
    (h : ∀ p ∈ attempts, outcome p.1 ≠ .committed) : history accepted attempts = accepted := by
  induction attempts generalizing accepted with
  | nil => rfl
  | cons head rest ih =>
    obtain ⟨a, next⟩ := head
    have here : outcome a ≠ .committed := h (a, next) List.mem_cons_self
    have later : ∀ p ∈ rest, outcome p.1 ≠ .committed := fun p m => h p (List.mem_cons_of_mem _ m)
    have kept : publish accepted next a = accepted := by
      unfold publish
      split
      · contradiction
      · rfl
    unfold history
    rw [kept]
    exact ih accepted later

end Publish
