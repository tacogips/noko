-- Proofs for the version decisions of `odin/memoryrecords`, over natural
-- counters bounded by the signed 64 bit maximum.
--   1. A stale expected head refuses undo, redo and restore without change.
--   2. A refused move leaves the head unchanged.
--   3. An accepted undo strictly lowers the selected version.
--   4. The child scan returns zero only without a child. Otherwise it returns
--      the greatest direct child.
--   5. An accepted restore appends above every earlier version within bounds.
--   6. Retirement never selects the current version.
-- Out of scope are SQLite atomicity and Odin compilation. Native boundary
-- vectors test the Odin procedures.

namespace MemoryVersions

def cap : Nat := 9223372036854775807

structure Head where
  current : Nat
  last : Nat
  revision : Nat

structure Move where
  accepted : Bool
  head : Head

def fenced (h : Head) (expected : Nat) : Bool :=
  decide (expected = h.current) && decide (0 < h.current) && decide (h.current ≤ h.last) &&
    decide (h.last ≤ h.revision)

def undoReady (h : Head) (expected target : Nat) : Bool :=
  fenced h expected && decide (0 < target) && decide (target < h.current) &&
    decide (h.revision < cap)

def redoReady (h : Head) (expected target : Nat) : Bool :=
  fenced h expected && decide (h.current < target) && decide (target ≤ h.last) &&
    decide (h.revision < cap)

def restoreReady (h : Head) (expected : Nat) : Bool :=
  fenced h expected && decide (h.last < cap) && decide (h.revision < cap)

def decideUndo (h : Head) (expected target : Nat) : Move :=
  match undoReady h expected target with
  | true => ⟨true, ⟨target, h.last, h.revision + 1⟩⟩
  | false => ⟨false, h⟩

def decideRedo (h : Head) (expected target : Nat) : Move :=
  match redoReady h expected target with
  | true => ⟨true, ⟨target, h.last, h.revision + 1⟩⟩
  | false => ⟨false, h⟩

def decideRestore (h : Head) (expected : Nat) : Move :=
  match restoreReady h expected with
  | true => ⟨true, ⟨h.last + 1, h.last + 1, h.revision + 1⟩⟩
  | false => ⟨false, h⟩

theorem stale_not_fenced (h : Head) (expected : Nat) (stale : expected ≠ h.current) :
    fenced h expected = false := by
  simp only [fenced, decide_eq_false stale, Bool.false_and]

theorem stale_undo_unchanged (h : Head) (expected target : Nat) (stale : expected ≠ h.current) :
    decideUndo h expected target = ⟨false, h⟩ := by
  have no : undoReady h expected target = false := by
    simp only [undoReady, stale_not_fenced h expected stale, Bool.false_and]
  simp only [decideUndo, no]

theorem stale_redo_unchanged (h : Head) (expected target : Nat) (stale : expected ≠ h.current) :
    decideRedo h expected target = ⟨false, h⟩ := by
  have no : redoReady h expected target = false := by
    simp only [redoReady, stale_not_fenced h expected stale, Bool.false_and]
  simp only [decideRedo, no]

theorem stale_restore_unchanged (h : Head) (expected : Nat) (stale : expected ≠ h.current) :
    decideRestore h expected = ⟨false, h⟩ := by
  have no : restoreReady h expected = false := by
    simp only [restoreReady, stale_not_fenced h expected stale, Bool.false_and]
  simp only [decideRestore, no]

theorem refused_undo_unchanged (h : Head) (expected target : Nat)
    (refused : (decideUndo h expected target).accepted = false) :
    (decideUndo h expected target).head = h := by
  unfold decideUndo at refused ⊢
  cases ready : undoReady h expected target with
  | false => rfl
  | true =>
    rw [ready] at refused
    cases refused

theorem undo_decreases (h : Head) (expected target : Nat)
    (accepted : (decideUndo h expected target).accepted = true) :
    (decideUndo h expected target).head.current < h.current ∧
    (decideUndo h expected target).head.last = h.last ∧
    (decideUndo h expected target).head.revision = h.revision + 1 ∧
    (decideUndo h expected target).head.revision ≤ cap := by
  cases ready : undoReady h expected target with
  | false =>
    unfold decideUndo at accepted
    rw [ready] at accepted
    cases accepted
  | true =>
    have facts := ready
    simp only [undoReady, Bool.and_eq_true, decide_eq_true_eq] at facts
    have result : decideUndo h expected target = ⟨true, ⟨target, h.last, h.revision + 1⟩⟩ := by
      simp only [decideUndo, ready]
    rw [result]
    exact ⟨facts.1.2, rfl, rfl, Nat.succ_le_of_lt facts.2⟩

theorem restore_appends (h : Head) (expected : Nat)
    (accepted : (decideRestore h expected).accepted = true) :
    (∀ v, v ≤ h.last → v < (decideRestore h expected).head.current) ∧
    (decideRestore h expected).head.current ≤ cap ∧
    (decideRestore h expected).head.revision = h.revision + 1 ∧
    (decideRestore h expected).head.revision ≤ cap := by
  cases ready : restoreReady h expected with
  | false =>
    unfold decideRestore at accepted
    rw [ready] at accepted
    cases accepted
  | true =>
    have facts := ready
    simp only [restoreReady, Bool.and_eq_true, decide_eq_true_eq] at facts
    have result : decideRestore h expected = ⟨true, ⟨h.last + 1, h.last + 1, h.revision + 1⟩⟩ := by
      simp only [decideRestore, ready]
    rw [result]
    exact ⟨fun _ bounded => Nat.lt_succ_of_le bounded, Nat.succ_le_of_lt facts.1.2, rfl,
      Nat.succ_le_of_lt facts.2⟩

-- A row is a version paired with its parent. Zero is the null parent.
def pick (current : Nat) (row : Nat × Nat) (best : Nat) : Nat :=
  match decide (row.2 = current) && decide (best < row.1) with
  | true => row.1
  | false => best

def redoChild (current : Nat) : List (Nat × Nat) → Nat
  | [] => 0
  | row :: rest => pick current row (redoChild current rest)

theorem pick_keeps_best (current : Nat) (row : Nat × Nat) (best : Nat) :
    best ≤ pick current row best := by
  unfold pick
  cases found : decide (row.2 = current) && decide (best < row.1) with
  | false => exact Nat.le_refl best
  | true =>
    have facts := found
    simp only [Bool.and_eq_true, decide_eq_true_eq] at facts
    exact Nat.le_of_lt facts.2

theorem pick_covers_child (current : Nat) (row : Nat × Nat) (best : Nat)
    (child : row.2 = current) : row.1 ≤ pick current row best := by
  unfold pick
  cases found : decide (row.2 = current) && decide (best < row.1) with
  | true => exact Nat.le_refl row.1
  | false =>
    have notAbove : ¬ best < row.1 := by
      intro above
      have both : (decide (row.2 = current) && decide (best < row.1)) = true := by
        rw [decide_eq_true child, decide_eq_true above]
        rfl
      rw [both] at found
      cases found
    exact Nat.le_of_not_lt notAbove

theorem pick_source (current : Nat) (row : Nat × Nat) (best : Nat) :
    pick current row best = best ∨ (pick current row best = row.1 ∧ row.2 = current) := by
  unfold pick
  cases found : decide (row.2 = current) && decide (best < row.1) with
  | false => exact Or.inl rfl
  | true =>
    have facts := found
    simp only [Bool.and_eq_true, decide_eq_true_eq] at facts
    exact Or.inr ⟨rfl, facts.1⟩

theorem redo_greatest (current : Nat) (rows : List (Nat × Nat)) :
    ∀ row ∈ rows, row.2 = current → row.1 ≤ redoChild current rows := by
  induction rows with
  | nil =>
    intro row member
    cases member
  | cons first rest ih =>
    intro row member child
    show row.1 ≤ pick current first (redoChild current rest)
    rw [List.mem_cons] at member
    cases member with
    | inl same =>
      rw [same] at child ⊢
      exact pick_covers_child current first _ child
    | inr inner => exact Nat.le_trans (ih row inner child) (pick_keeps_best current first _)

theorem redo_is_child (current : Nat) (rows : List (Nat × Nat))
    (found : redoChild current rows ≠ 0) : (redoChild current rows, current) ∈ rows := by
  induction rows with
  | nil => exact absurd rfl found
  | cons first rest ih =>
    show (pick current first (redoChild current rest), current) ∈ first :: rest
    cases pick_source current first (redoChild current rest) with
    | inl same =>
      rw [same]
      apply List.Mem.tail
      apply ih
      intro zero
      apply found
      show pick current first (redoChild current rest) = 0
      rw [same, zero]
    | inr chosen =>
      rw [chosen.1, ← chosen.2]
      exact List.Mem.head _

theorem redo_none (current : Nat) (rows : List (Nat × Nat))
    (empty : redoChild current rows = 0) :
    ∀ row ∈ rows, row.2 = current → row.1 = 0 := by
  intro row member child
  have bound := redo_greatest current rows row member child
  omega

def retires (version current through : Nat) : Bool :=
  decide (version ≤ through) && decide (version ≠ current)

theorem current_never_retired (current through : Nat) : retires current current through = false := by
  have no : decide (current ≠ current) = false := decide_eq_false (fun different => different rfl)
  simp only [retires, no, Bool.and_false]

end MemoryVersions
