-- Pure decision contract of the profile catalog
-- (docs/migration/noko-configuration-profiles.md).
--
-- Proved here with core Lean only:
--   * a successful fenced step required both expected values, keeps the active
--     profile a member, keeps the count within 1..256, advances the revision by
--     exactly one and never passes the Int bound;
--   * after a success no step holding the original revision can succeed;
--   * a refused step leaves the state unchanged.
-- Names are abstract numbers. Locks, descriptors, the index codec and
-- publication are covered by process and replay tests, not by this file.

namespace Profiles

def maxRevision : Nat := 2147483647
def capacity : Nat := 256

structure State where
  revision : Nat
  active : Nat
  members : List Nat
  deriving DecidableEq, Repr

inductive Op where
  | create (name : Nat)
  | switch (name : Nat)
  | remove (name : Nat)

def drop (name : Nat) : List Nat → List Nat
  | [] => []
  | x :: xs => if x = name then xs else x :: drop name xs

def rule (s : State) : Op → Option State
  | Op.create name =>
    if name ∈ s.members then none
    else if capacity ≤ s.members.length then none
    else some { revision := s.revision + 1, active := s.active, members := name :: s.members }
  | Op.switch name =>
    if name ∈ s.members then some { revision := s.revision + 1, active := name, members := s.members }
    else none
  | Op.remove name =>
    if name = s.active then none
    else if name ∈ s.members then
      some { revision := s.revision + 1, active := s.active, members := drop name s.members }
    else none

def step (s : State) (expectedRevision expectedActive : Nat) (op : Op) : Option State :=
  if maxRevision ≤ s.revision then none
  else if expectedRevision ≠ s.revision then none
  else if expectedActive ≠ s.active then none
  else rule s op

structure Good (s : State) : Prop where
  member : s.active ∈ s.members
  bounded : s.members.length ≤ capacity
  inRange : s.revision ≤ maxRevision

theorem drop_keeps (name other : Nat) (l : List Nat) (different : other ≠ name)
    (present : other ∈ l) : other ∈ drop name l := by
  induction l with
  | nil => cases present
  | cons x xs ih =>
    by_cases hit : x = name
    · have inTail : other ∈ xs := by
        cases List.mem_cons.mp present with
        | inl same => exact absurd (same.trans hit) different
        | inr h => exact h
      simpa [drop, hit] using inTail
    · have unfolded : drop name (x :: xs) = x :: drop name xs := by simp [drop, hit]
      rw [unfolded]
      cases List.mem_cons.mp present with
      | inl same => exact List.mem_cons.mpr (Or.inl same)
      | inr h => exact List.mem_cons.mpr (Or.inr (ih h))

theorem drop_length (name : Nat) (l : List Nat) : (drop name l).length ≤ l.length := by
  induction l with
  | nil => exact Nat.le_refl _
  | cons x xs ih =>
    by_cases hit : x = name
    · have unfolded : drop name (x :: xs) = xs := by simp [drop, hit]
      rw [unfolded]
      exact Nat.le_succ _
    · have unfolded : drop name (x :: xs) = x :: drop name xs := by simp [drop, hit]
      rw [unfolded]
      exact Nat.succ_le_succ ih

theorem step_fenced (s d : State) (er ea : Nat) (op : Op) (h : step s er ea op = some d) :
    s.revision < maxRevision ∧ er = s.revision ∧ ea = s.active ∧ rule s op = some d := by
  unfold step at h
  by_cases full : maxRevision ≤ s.revision
  · simp [full] at h
  · by_cases revision : er = s.revision
    · by_cases active : ea = s.active
      · simp [full, revision, active] at h
        exact ⟨by omega, revision, active, h⟩
      · simp [full, revision, active] at h
    · simp [full, revision] at h

theorem rule_advances (s d : State) (op : Op) (h : rule s op = some d) :
    d.revision = s.revision + 1 := by
  cases op with
  | create name =>
    by_cases present : name ∈ s.members
    · simp [rule, present] at h
    · by_cases full : capacity ≤ s.members.length
      · simp [rule, present, full] at h
      · simp [rule, present, full] at h
        subst h
        rfl
  | switch name =>
    by_cases present : name ∈ s.members
    · simp [rule, present] at h
      subst h
      rfl
    · simp [rule, present] at h
  | remove name =>
    by_cases isActive : name = s.active
    · simp [rule, isActive] at h
    · by_cases present : name ∈ s.members
      · simp [rule, isActive, present] at h
        subst h
        rfl
      · simp [rule, isActive, present] at h

theorem rule_good (s d : State) (op : Op) (good : Good s) (room : s.revision < maxRevision)
    (h : rule s op = some d) : Good d := by
  have advanced := rule_advances s d op h
  have inRange : d.revision ≤ maxRevision := by omega
  cases op with
  | create name =>
    by_cases present : name ∈ s.members
    · simp [rule, present] at h
    · by_cases full : capacity ≤ s.members.length
      · simp [rule, present, full] at h
      · simp [rule, present, full] at h
        subst h
        refine ⟨List.mem_cons.mpr (Or.inr good.member), ?_, inRange⟩
        show s.members.length + 1 ≤ capacity
        omega
  | switch name =>
    by_cases present : name ∈ s.members
    · simp [rule, present] at h
      subst h
      exact ⟨present, good.bounded, inRange⟩
    · simp [rule, present] at h
  | remove name =>
    by_cases isActive : name = s.active
    · simp [rule, isActive] at h
    · by_cases present : name ∈ s.members
      · simp [rule, isActive, present] at h
        subst h
        have different : s.active ≠ name := fun same => isActive same.symm
        exact ⟨drop_keeps name s.active s.members different good.member,
          Nat.le_trans (drop_length name s.members) good.bounded, inRange⟩
      · simp [rule, isActive, present] at h

/-- A success preserves the invariant and advances by exactly one. -/
theorem step_good (s d : State) (er ea : Nat) (op : Op) (good : Good s)
    (h : step s er ea op = some d) :
    Good d ∧ d.revision = s.revision + 1 ∧ er = s.revision ∧ ea = s.active := by
  have fenced := step_fenced s d er ea op h
  exact ⟨rule_good s d op good fenced.1 fenced.2.2.2,
    rule_advances s d op fenced.2.2.2, fenced.2.1, fenced.2.2.1⟩

/-- The member list of a good state is never empty. -/
theorem good_nonempty (s : State) (good : Good s) : 1 ≤ s.members.length :=
  List.length_pos_of_mem good.member

/-- The original revision never wins twice. -/
theorem no_second_success (s d : State) (er ea ea' : Nat) (op op' : Op)
    (h : step s er ea op = some d) : step d er ea' op' = none := by
  have fenced := step_fenced s d er ea op h
  have advanced := rule_advances s d op fenced.2.2.2
  have stale : er ≠ d.revision := by
    have same := fenced.2.1
    omega
  unfold step
  by_cases full : maxRevision ≤ d.revision
  · simp [full]
  · simp [full, stale]

def commit (s : State) (er ea : Nat) (op : Op) : State :=
  (step s er ea op).getD s

/-- A refusal leaves the whole state unchanged. -/
theorem rejected_preserves (s : State) (er ea : Nat) (op : Op)
    (h : step s er ea op = none) : commit s er ea op = s := by
  simp [commit, h]

end Profiles
