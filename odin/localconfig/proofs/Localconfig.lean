-- Formal contract for `odin/localconfig` (see impl-plans/noko-config/design.md).
--
-- Proved here (core Lean only, no axioms):
--   * reload preserves the admitted snapshot by induction over any sequence
--     of read outcomes: a failed read or a rejected candidate keeps the
--     previous value, and a never-admitted state stays absent;
--   * the admitted revision never decreases across any reload sequence, and
--     every admitted snapshot has revision >= 1;
--   * an applied set requires the expected revision to equal the stored one,
--     moves the revision by exactly one and never passes the bound `M`
--     (u64 max in production), so exhaustion is rejected before incrementing;
--   * under serialization (the exclusive profile lock) a second writer holding
--     the same expected revision never also succeeds;
--   * the published disk value is always the whole old or the whole new one.
-- Filesystem facts (rename atomicity, lock exclusion, cooperating writers)
-- are explicit assumptions, covered by the process tests, not proved here.

namespace Localconfig

structure Snap where
  rev : Nat
  content : Nat
  deriving DecidableEq, Repr

def revOf : Option Snap → Nat
  | none => 0
  | some p => p.rev

-- Reload accepts identical rereads and strictly newer revisions only.
def reloadDecide (prev : Option Snap) (next : Snap) : Bool :=
  match prev with
  | none => true
  | some p => decide (p.rev < next.rev) || (p.rev == next.rev && p.content == next.content)

-- `none` is a failed read or failed admission; `some n` an admitted candidate.
def reloadStep (st : Option Snap) : Option Snap → Option Snap
  | none => st
  | some n => if reloadDecide st n = true then some n else st

def run : Option Snap → List (Option Snap) → Option Snap
  | st, [] => st
  | st, c :: cs => run (reloadStep st c) cs

theorem step_none (st : Option Snap) : reloadStep st none = st := rfl

theorem step_accept (st : Option Snap) (n : Snap) (h : reloadDecide st n = true) :
    reloadStep st (some n) = some n := by
  simp [reloadStep, h]

theorem step_reject (st : Option Snap) (n : Snap) (h : ¬ reloadDecide st n = true) :
    reloadStep st (some n) = st := by
  simp [reloadStep, h]

theorem decide_rev_le (p n : Snap) (h : reloadDecide (some p) n = true) : p.rev ≤ n.rev := by
  simp [reloadDecide] at h
  omega

-- Initial absence survives any run of failed reads.
theorem absent_stays (cs : List (Option Snap)) (h : ∀ c ∈ cs, c = none) : run none cs = none := by
  induction cs with
  | nil => rfl
  | cons c cs ih =>
    have hc : c = none := h c (List.mem_cons_self ..)
    have ht : ∀ d ∈ cs, d = none := fun d hd => h d (List.mem_cons_of_mem _ hd)
    subst hc
    exact ih ht

-- A failed or rejected candidate keeps every previous field.
theorem step_keeps (st : Option Snap) (n : Snap) (h : reloadDecide st n = false) :
    reloadStep st (some n) = st := by
  apply step_reject
  simp [h]

theorem step_mono (st c : Option Snap) : revOf st ≤ revOf (reloadStep st c) := by
  cases c with
  | none => exact Nat.le_refl _
  | some n =>
    by_cases h : reloadDecide st n = true
    · rw [step_accept st n h]
      cases st with
      | none => exact Nat.zero_le _
      | some p => exact decide_rev_le p n h
    · rw [step_reject st n h]
      exact Nat.le_refl _

-- The admitted revision never decreases over any sequence of reloads.
theorem run_mono (cs : List (Option Snap)) : ∀ st, revOf st ≤ revOf (run st cs) := by
  induction cs with
  | nil => intro st; exact Nat.le_refl _
  | cons c cs ih => intro st; exact Nat.le_trans (step_mono st c) (ih (reloadStep st c))

def Admitted : Option Snap → Prop
  | none => True
  | some p => 1 ≤ p.rev

-- Every candidate the parser can produce carries revision >= 1.
def Valid (c : Option Snap) : Prop := Admitted c

theorem step_admitted (st c : Option Snap) (hs : Admitted st) (hc : Valid c) :
    Admitted (reloadStep st c) := by
  cases c with
  | none => exact hs
  | some n =>
    by_cases h : reloadDecide st n = true
    · rw [step_accept st n h]
      exact hc
    · rw [step_reject st n h]
      exact hs

-- Admission is preserved by induction over every reload sequence.
theorem run_admitted (cs : List (Option Snap)) :
    ∀ st, Admitted st → (∀ c ∈ cs, Valid c) → Admitted (run st cs) := by
  induction cs with
  | nil => intro st hs _; exact hs
  | cons c cs ih =>
    intro st hs hv
    have hc : Valid c := hv c (List.mem_cons_self ..)
    have ht : ∀ d ∈ cs, Valid d := fun d hd => hv d (List.mem_cons_of_mem _ hd)
    exact ih (reloadStep st c) (step_admitted st c hs hc) ht

-- Expected-revision publication with bound M (u64 max in production).
inductive Out where
  | applied (n : Nat)
  | stale
  | exhausted
  deriving DecidableEq, Repr

def decideSet (M cur e : Nat) : Out :=
  if e ≠ cur then Out.stale else if M ≤ cur then Out.exhausted else Out.applied (cur + 1)

theorem applied_spec (M cur e n : Nat) (h : decideSet M cur e = Out.applied n) :
    e = cur ∧ n = cur + 1 ∧ cur < M := by
  by_cases h1 : e = cur
  · by_cases h2 : M ≤ cur
    · simp [decideSet, h1, h2] at h
    · simp [decideSet, h1, h2] at h
      omega
  · simp [decideSet, h1] at h

theorem exhausted_rejected (M cur : Nat) (h : M ≤ cur) : decideSet M cur cur = Out.exhausted := by
  simp [decideSet, h]

theorem stale_rejected (M cur e : Nat) (h : e ≠ cur) : decideSet M cur e = Out.stale := by
  simp [decideSet, h]

-- Under the exclusive lock, the same expected revision cannot win twice.
theorem no_second_success (M cur e n : Nat) (h : decideSet M cur e = Out.applied n) :
    decideSet M n e = Out.stale := by
  have hs := applied_spec M cur e n h
  have hne : e ≠ n := by omega
  simp [decideSet, hne]

theorem no_second_applied (M cur e n k : Nat) (h : decideSet M cur e = Out.applied n) :
    decideSet M n e ≠ Out.applied k := by
  rw [no_second_success M cur e n h]
  intro h'
  cases h'

-- Publication: before the rename the disk keeps the old value; the rename
-- installs the whole new value. There is no partial state.
inductive Publish where
  | failed
  | renamed (n : Nat)

def disk (old : Nat) : Publish → Nat
  | Publish.failed => old
  | Publish.renamed n => n

theorem disk_old_or_new (old : Nat) (p : Publish) :
    disk old p = old ∨ ∃ n, p = Publish.renamed n ∧ disk old p = n := by
  cases p with
  | failed => exact Or.inl rfl
  | renamed n => exact Or.inr ⟨n, rfl, rfl⟩

end Localconfig
