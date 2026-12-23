-- Key invariant of docs/migration/noko-session-maintenance.md for one fixed
-- identity. A refusal preserves state, a committed terminal absorbs retries,
-- and an artifact is removed only under fresh ownership while the terminal
-- history is retained. The ownership marker decides before the layout.
-- IO, publication and the Odin binding are checked by the other gates.

namespace SessionMaintenance

inductive Marker where
  | absent
  | matched
  | foreign
  | unreadable

def owned : Marker → Bool → Bool
  | .matched, _ => true
  | .absent, exclusive => exclusive
  | .foreign, _ => false
  | .unreadable, _ => false

structure State where
  revision : Nat
  terminal : Bool
  present : Bool

inductive Op where
  | reconcile (fresh expired commit : Bool) (expected : Nat)
  | prune (fresh commit : Bool) (expected : Nat) (marker : Marker) (exclusive : Bool)

def commits (s : State) (fresh expired commit : Bool) (expected : Nat) : Bool :=
  fresh && expired && commit && (expected == s.revision) && !s.terminal

def removes (s : State) (fresh commit : Bool) (expected : Nat) (marker : Marker)
    (exclusive : Bool) : Bool :=
  fresh && commit && (expected == s.revision) && s.terminal && s.present && owned marker exclusive

def step (s : State) : Op → State
  | .reconcile fresh expired commit expected =>
    if commits s fresh expired commit expected then
      { s with revision := s.revision + 1, terminal := true }
    else s
  | .prune fresh commit expected marker exclusive =>
    if removes s fresh commit expected marker exclusive then { s with present := false } else s

def run (s : State) (ops : List Op) : State := ops.foldl step s

theorem refused_reconcile_preserves (s : State) (fresh expired commit : Bool) (expected : Nat)
    (h : commits s fresh expired commit expected = false) :
    step s (.reconcile fresh expired commit expected) = s := by
  simp [step, h]

theorem refused_prune_preserves (s : State) (fresh commit : Bool) (expected : Nat)
    (marker : Marker) (exclusive : Bool)
    (h : removes s fresh commit expected marker exclusive = false) :
    step s (.prune fresh commit expected marker exclusive) = s := by
  simp [step, h]

theorem terminal_step (s : State) (op : Op) (h : s.terminal = true) :
    (step s op).terminal = true ∧ (step s op).revision = s.revision := by
  cases op with
  | reconcile fresh expired commit expected =>
    have refused : commits s fresh expired commit expected = false := by
      simp [commits, h]
    rw [refused_reconcile_preserves s fresh expired commit expected refused]
    exact ⟨h, rfl⟩
  | prune fresh commit expected marker exclusive =>
    simp only [step]
    split <;> exact ⟨h, rfl⟩

theorem terminal_absorbs (ops : List Op) (s : State) (h : s.terminal = true) :
    (run s ops).terminal = true ∧ (run s ops).revision = s.revision := by
  induction ops generalizing s with
  | nil => exact ⟨h, rfl⟩
  | cons op ops ih =>
    have one := terminal_step s op h
    have rest := ih (step s op) one.1
    exact ⟨rest.1, rest.2.trans one.2⟩

theorem removes_sound (s : State) (fresh commit : Bool) (expected : Nat) (marker : Marker)
    (exclusive : Bool) (h : removes s fresh commit expected marker exclusive = true) :
    fresh = true ∧ s.terminal = true ∧ owned marker exclusive = true := by
  simp only [removes, Bool.and_eq_true] at h
  exact ⟨h.1.1.1.1.1, h.1.1.2, h.2⟩

def Retained (s : State) : Prop := s.present = false → s.terminal = true

theorem retention_step (s : State) (op : Op) (h : Retained s) : Retained (step s op) := by
  cases op with
  | reconcile fresh expired commit expected =>
    simp only [step]
    split
    · intro _; rfl
    · exact h
  | prune fresh commit expected marker exclusive =>
    simp only [step]
    split
    · rename_i removed
      intro _
      exact (removes_sound s fresh commit expected marker exclusive removed).2.1
    · exact h

theorem removal_keeps_history (ops : List Op) (s : State) (h : Retained s) :
    Retained (run s ops) := by
  induction ops generalizing s with
  | nil => exact h
  | cons op ops ih => exact ih (step s op) (retention_step s op h)

theorem foreign_marker_never_owned (exclusive : Bool) : owned .foreign exclusive = false := rfl

theorem matching_marker_overrides_layout : owned .matched false = true := rfl

/-- One row of the configured database. -/
inductive RowStatus where
  | running
  | stalled
  | other
  deriving DecidableEq

structure SqliteState where
  updatedAt : Nat
  status : RowStatus

def sqliteCommits (s : SqliteState) (localOwner blocked old apply : Bool)
    (seenUpdatedAt : Nat) (seenStatus : RowStatus) : Bool :=
  localOwner && !blocked && old && apply && (s.updatedAt == seenUpdatedAt) &&
    decide (s.status = seenStatus) && decide (s.status = .running)

def sqliteStep (s : SqliteState) (localOwner blocked old apply : Bool)
    (seenUpdatedAt : Nat) (seenStatus : RowStatus) : SqliteState :=
  if sqliteCommits s localOwner blocked old apply seenUpdatedAt seenStatus then
    ⟨s.updatedAt + 1, .stalled⟩
  else s

theorem sqlite_refusal_preserves (s : SqliteState) (localOwner blocked old apply : Bool)
    (seenUpdatedAt : Nat) (seenStatus : RowStatus)
    (h : sqliteCommits s localOwner blocked old apply seenUpdatedAt seenStatus = false) :
    sqliteStep s localOwner blocked old apply seenUpdatedAt seenStatus = s := by
  simp [sqliteStep, h]

theorem sqlite_stale_never_commits (s : SqliteState) (localOwner blocked old apply : Bool)
    (seenUpdatedAt : Nat) (seenStatus : RowStatus)
    (h : s.updatedAt ≠ seenUpdatedAt ∨ s.status ≠ seenStatus) :
    sqliteCommits s localOwner blocked old apply seenUpdatedAt seenStatus = false := by
  cases h with
  | inl time => simp [sqliteCommits, time]
  | inr status => simp [sqliteCommits, status]

theorem sqlite_stalled_absorbs (s : SqliteState) (localOwner blocked old apply : Bool)
    (seenUpdatedAt : Nat) (seenStatus : RowStatus) (h : s.status = .stalled) :
    sqliteStep s localOwner blocked old apply seenUpdatedAt seenStatus = s := by
  simp [sqliteStep, sqliteCommits, h]

-- Boundary examples.
example : (sqliteStep ⟨1, .running⟩ true false true true 1 .running).status = .stalled := by decide
example : (sqliteStep ⟨2, .running⟩ true false true true 1 .running).status = .running := by decide
example : (step ⟨1, false, true⟩ (.reconcile true true true 1)).revision = 2 := by decide
example : (step ⟨2, false, true⟩ (.reconcile true true true 1)).revision = 2 := by decide
example : (step ⟨2, true, true⟩ (.prune true true 2 .matched false)).present = false := by decide
example : (step ⟨2, true, true⟩ (.prune false true 2 .matched true)).present = true := by decide

#print axioms terminal_absorbs
#print axioms removal_keeps_history
#print axioms removes_sound

end SessionMaintenance
