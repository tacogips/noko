-- Executable equations over the unchanged `PromptAdmission.allowed`. They
-- expand parent safety, commitments, authority and machine ranges to the facts
-- `runprogress.admit_repair` reads. The proofs assume truthful observations.
-- Provenance, persistence and policy behavior are checked by the replay.

import PromptAdmission

namespace PromptRoute

def defaultFinalBytes : Nat := 262144
def maxBudget : Nat := 256
def u64Range : Nat := 18446744073709551616

structure Input where
  rejection : Nat -- 0 none, 1 local overflow, 2 provider refusal
  launches : Nat
  stopRefused : Bool
  terminal : Bool
  cleanup : Bool
  effects : Nat -- 0 unknown, 1 none outstanding, 2 reconciled
  repaired : Bool
  body : Nat -- commitments, zero means absent
  assembly : Nat
  inputRev : Nat
  frame : Nat
  newBody : Nat
  newAssembly : Nat
  newInputRev : Nat
  newFrame : Nat
  boundGrant : Nat
  suppliedGrant : Nat
  consent : Bool
  ownerOk : Bool
  revoked : Bool
  cancelled : Bool
  expired : Bool
  finalLimit : Nat
  scheduler : Nat
  charged : Nat
  stepLimit : Nat
  ceiling : Nat
  renewed : Nat
  stopped : Bool
  allowanceUsed : Nat
  maxReplacements : Nat
  attempt : Nat
  maxAttempts : Nat
  room : Bool

def parentSafe (i : Input) : Bool :=
  ((i.rejection == 1 && i.launches == 0 && !i.stopRefused) ||
   (i.rejection == 2 && i.launches == 1 && i.stopRefused && i.terminal && i.cleanup)) &&
  (i.effects == 1 || i.effects == 2)

def distinct (i : Input) : Bool :=
  i.newBody != 0 && i.newAssembly != 0 && i.newInputRev != 0 &&
  i.newBody != i.body && i.newAssembly != i.assembly && i.newInputRev != i.inputRev

def used (i : Input) : Nat := i.scheduler + i.charged

def facts (i : Input) : PromptAdmission.Facts :=
  { finalLimit := i.finalLimit, defaultLimit := defaultFinalBytes, parentSafe := parentSafe i,
    repaired := i.repaired, cancelled := i.cancelled, expired := i.expired, ownerOk := i.ownerOk,
    revoked := i.revoked, consent := i.consent, grantPresent := i.boundGrant != 0,
    grantMatches := i.suppliedGrant == i.boundGrant, inputDistinct := distinct i,
    oldFrame := i.frame, newFrame := i.newFrame, schedulerStopped := i.stopped,
    allowanceUsed := i.allowanceUsed, maxReplacements := i.maxReplacements,
    attempt := i.attempt, maxAttempts := i.maxAttempts, revisionRoom := i.room,
    used := used i, stepLimit := i.stepLimit, stepCeiling := i.ceiling, renewed := i.renewed }

-- The guards of the machine representation that `allowed` over Nat omits.
def inRange (i : Input) : Bool :=
  decide (used i < u64Range) && decide (i.ceiling ≤ maxBudget)

def accept (i : Input) : Bool := inRange i && PromptAdmission.allowed (facts i)

def limit (i : Input) : Nat :=
  if accept i then PromptAdmission.effectiveLimit (facts i) else 0

theorem accept_iff (i : Input) :
    accept i = true ↔
      (used i < u64Range ∧ i.ceiling ≤ maxBudget ∧ PromptAdmission.allowed (facts i) = true) := by
  simp only [accept, inRange, Bool.and_eq_true, decide_eq_true_eq, and_assoc]

theorem denial_seals_no_limit (i : Input) (h : accept i = false) : limit i = 0 := by
  simp [limit, h]

theorem accept_parent (i : Input) (h : accept i = true) :
    parentSafe i = true ∧ i.repaired = false := by
  have a := (accept_iff i).mp h
  exact PromptAdmission.accepted_parent_is_safe_and_unconsumed (facts i) a.2.2

-- Projections that the imported theorems do not state. They expand `allowed`
-- on arbitrary facts, before `facts i` replaces the fields by expressions.
theorem allowed_authority (f : PromptAdmission.Facts) (h : PromptAdmission.allowed f = true) :
    f.grantPresent = true ∧ f.ownerOk = true ∧ f.expired = false := by
  simp only [PromptAdmission.allowed, Bool.and_eq_true, Bool.not_eq_true'] at h
  simp [h]

theorem allowed_input (f : PromptAdmission.Facts) (h : PromptAdmission.allowed f = true) :
    f.inputDistinct = true ∧ 0 < f.newFrame ∧ f.newFrame < f.oldFrame ∧
    f.newFrame ≤ f.finalLimit ∧ f.finalLimit ≤ f.defaultLimit := by
  have s := PromptAdmission.accepted_frame_is_strictly_smaller_and_fits f h
  simp only [PromptAdmission.allowed, Bool.and_eq_true, decide_eq_true_eq] at h
  refine ⟨?_, ?_, s.1, s.2, ?_⟩
  · simp [h]
  all_goals omega

theorem allowed_attempt (f : PromptAdmission.Facts) (h : PromptAdmission.allowed f = true) :
    f.attempt < f.maxAttempts ∧ f.revisionRoom = true := by
  simp only [PromptAdmission.allowed, Bool.and_eq_true, decide_eq_true_eq] at h
  refine ⟨?_, ?_⟩
  · omega
  · simp [h]

theorem accept_authority (i : Input) (h : accept i = true) :
    i.boundGrant ≠ 0 ∧ i.suppliedGrant = i.boundGrant ∧ i.consent = true ∧ i.ownerOk = true ∧
    i.revoked = false ∧ i.cancelled = false ∧ i.expired = false := by
  have a := ((accept_iff i).mp h).2.2
  have g := allowed_authority (facts i) a
  have m := PromptAdmission.accepted_has_fresh_matching_authority (facts i) a
  exact ⟨bne_iff_ne.mp g.1, beq_iff_eq.mp m.2.1, m.1, g.2.1, m.2.2.1, m.2.2.2, g.2.2⟩

theorem accept_input (i : Input) (h : accept i = true) :
    distinct i = true ∧ 0 < i.newFrame ∧ i.newFrame < i.frame ∧
    i.newFrame ≤ i.finalLimit ∧ i.finalLimit ≤ defaultFinalBytes :=
  allowed_input (facts i) ((accept_iff i).mp h).2.2

theorem accept_bounds (i : Input) (h : accept i = true) :
    i.allowanceUsed + 1 ≤ i.maxReplacements ∧ used i + 1 ≤ limit i ∧ limit i ≤ i.ceiling ∧
    i.attempt < i.maxAttempts ∧ i.room = true := by
  have a := ((accept_iff i).mp h).2.2
  have c := PromptAdmission.accepted_charge_is_bounded (facts i) a
  have r := allowed_attempt (facts i) a
  have l : limit i = PromptAdmission.effectiveLimit (facts i) := by simp [limit, h]
  rw [l]
  exact ⟨c.2.2, c.1, c.2.1, r.1, r.2⟩

-- Below the header limit no renewal is admitted and the limit stays L.
theorem accept_below_limit (i : Input) (h : accept i = true) (b : used i < i.stepLimit) :
    i.renewed = 0 ∧ limit i = i.stepLimit := by
  have a := ((accept_iff i).mp h).2.2
  have u : (facts i).used < (facts i).stepLimit := b
  simp only [PromptAdmission.allowed, PromptAdmission.chargeAllowed, u, ite_true,
    Bool.and_eq_true, decide_eq_true_eq] at a
  refine ⟨?_, ?_⟩
  · have r : (facts i).renewed = 0 := by omega
    exact r
  · have l : limit i = PromptAdmission.effectiveLimit (facts i) := by simp [limit, h]
    rw [l]
    unfold PromptAdmission.effectiveLimit
    split
    · rfl
    · contradiction

theorem accept_depleted (i : Input) (h : accept i = true) (d : i.stepLimit ≤ used i) :
    i.stepLimit < i.renewed ∧ i.renewed ≤ i.ceiling ∧ used i < i.renewed ∧ limit i = i.renewed := by
  have a := ((accept_iff i).mp h).2.2
  have u : ¬ (facts i).used < (facts i).stepLimit := Nat.not_lt.mpr d
  have l : limit i = i.renewed := by
    have e : limit i = PromptAdmission.effectiveLimit (facts i) := by simp [limit, h]
    rw [e]
    unfold PromptAdmission.effectiveLimit
    split
    · contradiction
    · rfl
  simp only [PromptAdmission.allowed, PromptAdmission.chargeAllowed, u, ite_false,
    Bool.and_eq_true, decide_eq_true_eq] at a
  have x : (facts i).stepLimit < (facts i).renewed ∧ (facts i).renewed ≤ (facts i).stepCeiling ∧
      (facts i).used < (facts i).renewed := by omega
  exact ⟨x.1, x.2.1, x.2.2, l⟩

-- A successful reservation consumes the parent.
def reserve (i : Input) : Input := { i with repaired := accept i || i.repaired }

theorem reservation_consumes (i : Input) (h : accept i = true) : (reserve i).repaired = true := by
  simp [reserve, h]

-- No request against a consumed parent is accepted, whatever else it changes.
theorem consumed_excludes (j : Input) (h : j.repaired = true) : accept j = false := by
  have x : PromptAdmission.allowed (facts j) = false :=
    PromptAdmission.consumption_excludes_a_second_acceptance (facts j) h
  simp [accept, x]

-- One right per issue: fresh, held, spent.
inductive Issue where
  | fresh
  | held
  | spent

def canIssue : Issue → Bool
  | .fresh => true
  | _ => false

def spend : Issue → Issue
  | .held => .spent
  | s => s

theorem spent_precludes_reissue : canIssue (spend .held) = false := by decide

-- Rights are minted by acceptance only.
def rights (i : Input) : Nat := if accept i then 1 else 0

theorem failure_mints_nothing (i : Input) (h : accept i = false) : rights i = 0 := by
  simp [rights, h]

end PromptRoute
