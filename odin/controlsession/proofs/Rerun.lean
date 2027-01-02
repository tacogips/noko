-- Obligations of `noko workflow serve --rerun`
-- (docs/migration/noko-graphql-rerun.md, "Proof and integration").
--
-- Scope: the pure decision of odin/controlsession/rerun.odin and the counts of
-- one launch generation. (1) An admission implies that the requested, the
-- authorized and the observed tuple are equal, that the tuple is valid, that
-- the observed revision is the bound one and that the owner facts hold, and
-- that the generation is live. (2) A second admission in one generation is
-- impossible, by induction over every legal transition. (3) Rejection,
-- retirement and an ambiguous settlement never reply.
-- Assumptions, not proved here: the verified source, the free child names and
-- the live authority are observations of the host. Transport, disk and process
-- behavior are outside this proof. No `sorry`, no admits and no added axioms.

namespace RerunDecision

structure Tup where
  parent : Nat
  child : Nat
  rev : Nat
  step : Nat
  grant : Nat
  deriving DecidableEq

structure St where
  reserved : Nat
  dispatches : Nat
  admissions : Nat
  settlements : Nat
  replies : Nat
  retired : Bool

def ordered (s : St) : Prop :=
  s.replies ≤ s.settlements ∧ s.settlements ≤ s.admissions ∧
  s.admissions ≤ s.dispatches ∧ s.dispatches ≤ s.reserved ∧ s.reserved ≤ 1

def reserve (s : St) : Option St :=
  if s.retired = false ∧ s.reserved = 0 then some { s with reserved := 1 } else none

def dispatch (s : St) : Option St :=
  if s.retired = false ∧ s.reserved = 1 ∧ s.dispatches = 0 then some { s with dispatches := 1 } else none

def admit (s : St) (scope rev owner : Bool) : Option St :=
  if s.retired = false ∧ s.dispatches = 1 ∧ s.admissions = 0 ∧ scope = true ∧ rev = true ∧ owner = true
  then some { s with admissions := 1 } else none

-- A confirmed settlement needs an admission. A refused or ambiguous one closes
-- the attempt and records no settlement.
def settle (s : St) : Option St :=
  if s.admissions = 1 ∧ s.settlements = 0 then some { s with settlements := 1 } else none

def reply (s : St) : Option St :=
  if s.retired = false ∧ s.settlements = 1 ∧ s.replies = 0 then some { s with replies := 1 } else none

def retire (s : St) : Option St :=
  if s.retired = false then some { s with retired := true } else none

theorem reserve_ordered (s s' : St) (h : ordered s) (e : reserve s = some s') : ordered s' := by
  unfold reserve at e
  split at e
  · cases e; unfold ordered at *; simp; omega
  · cases e

theorem dispatch_ordered (s s' : St) (h : ordered s) (e : dispatch s = some s') : ordered s' := by
  unfold dispatch at e
  split at e
  · cases e; unfold ordered at *; simp at *; omega
  · cases e

theorem admit_ordered (s s' : St) (scope rev owner : Bool) (h : ordered s)
    (e : admit s scope rev owner = some s') : ordered s' := by
  unfold admit at e
  split at e
  · cases e; unfold ordered at *; simp at *; omega
  · cases e

theorem settle_ordered (s s' : St) (h : ordered s) (e : settle s = some s') : ordered s' := by
  unfold settle at e
  split at e
  · cases e; unfold ordered at *; simp at *; omega
  · cases e

theorem reply_ordered (s s' : St) (h : ordered s) (e : reply s = some s') : ordered s' := by
  unfold reply at e
  split at e
  · cases e; unfold ordered at *; simp at *; omega
  · cases e

theorem retire_ordered (s s' : St) (h : ordered s) (e : retire s = some s') : ordered s' := by
  unfold retire at e
  split at e
  · cases e; unfold ordered at *; simpa using h
  · cases e

-- The tuple decision. The first conjunct is the validity of the authorized tuple.
def decideT (r a o : Tup) (src free live : Bool) : Bool :=
  decide (a.parent ≠ 0 ∧ a.child ≠ 0 ∧ a.parent ≠ a.child ∧ a.rev ≠ 0 ∧ a.rev ≤ 4294967295 ∧ a.step ≠ 0 ∧
    r = a ∧ a = o) && src && free && live

theorem decideT_sound (r a o : Tup) (src free live : Bool) (h : decideT r a o src free live = true) :
    (a.parent ≠ 0 ∧ a.child ≠ 0 ∧ a.parent ≠ a.child ∧ a.rev ≠ 0 ∧ a.rev ≤ 4294967295 ∧ a.step ≠ 0 ∧
      r = a ∧ a = o) ∧ src = true ∧ free = true ∧ live = true := by
  unfold decideT at h
  simp only [Bool.and_eq_true, decide_eq_true_eq] at h
  exact ⟨h.1.1.1, h.1.1.2, h.1.2, h.2⟩

-- The rerun admission is the control admission with the scope fixed, the
-- revision compared with the bound one and the tuple decision as owner check.
def rerunAdmit (s : St) (bound r o : Tup) (src free live : Bool) : Option St :=
  admit s true (decide (o.rev = bound.rev)) (decideT r bound o src free live)

theorem admit_implies_exact (s s' : St) (scope rev owner : Bool)
    (e : admit s scope rev owner = some s') :
    s.retired = false ∧ scope = true ∧ rev = true ∧ owner = true := by
  unfold admit at e
  split at e
  · rename_i h; exact ⟨h.1, h.2.2.2.1, h.2.2.2.2.1, h.2.2.2.2.2⟩
  · cases e

/-- An admission implies three equal identities, one revision, a valid tuple and every fact. -/
theorem rerun_admit_sound (s s' : St) (bound r o : Tup) (src free live : Bool)
    (e : rerunAdmit s bound r o src free live = some s') :
    s.retired = false ∧ o.rev = bound.rev ∧
    (bound.parent ≠ 0 ∧ bound.child ≠ 0 ∧ bound.parent ≠ bound.child ∧ bound.rev ≠ 0 ∧
      bound.rev ≤ 4294967295 ∧ bound.step ≠ 0 ∧ r = bound ∧ bound = o) ∧
    src = true ∧ free = true ∧ live = true := by
  unfold rerunAdmit at e
  obtain ⟨hret, _, hrev, how⟩ := admit_implies_exact s s' true (decide (o.rev = bound.rev))
    (decideT r bound o src free live) e
  have hd := decideT_sound r bound o src free live how
  exact ⟨hret, of_decide_eq_true hrev, hd.1, hd.2.1, hd.2.2.1, hd.2.2.2⟩

/-- Any single mismatch refuses the admission. -/
theorem rerun_admit_refuses_mismatch (s : St) (bound r o : Tup) (src free live : Bool)
    (h : r ≠ bound ∨ bound ≠ o ∨ o.rev ≠ bound.rev ∨ src = false ∨ free = false ∨ live = false) :
    rerunAdmit s bound r o src free live = none := by
  cases e : rerunAdmit s bound r o src free live with
  | none => rfl
  | some s' =>
    have k := rerun_admit_sound s s' bound r o src free live e
    obtain ⟨_, hrev, ⟨_, _, _, _, _, _, hr, ho⟩, hs, hf, hl⟩ := k
    rcases h with h | h | h | h | h | h
    · exact absurd hr h
    · exact absurd ho h
    · exact absurd hrev h
    · simp [hs] at h
    · simp [hf] at h
    · simp [hl] at h

/-- A second admission in one generation is impossible. -/
theorem second_admit_impossible (s : St) (scope rev owner : Bool) (h : s.admissions = 1) :
    admit s scope rev owner = none := by
  unfold admit; simp [h]

/-- A retired generation can neither reserve, dispatch, admit nor reply. -/
theorem retired_refuses (s : St) (h : s.retired = true) :
    reserve s = none ∧ dispatch s = none ∧ reply s = none ∧
    (∀ a b c, admit s a b c = none) := by
  refine ⟨?_, ?_, ?_, ?_⟩
  · unfold reserve; simp [h]
  · unfold dispatch; simp [h]
  · unfold reply; simp [h]
  · intro a b c; unfold admit; simp [h]

/-- Without a settlement there is no reply: a rejected or ambiguous end never answers. -/
theorem no_reply_without_settlement (s : St) (h : s.settlements = 0) : reply s = none := by
  unfold reply; simp [h]

/-- The states reachable by legal transitions from a fresh generation. -/
inductive Legal : St → Prop where
  | init : Legal ⟨0, 0, 0, 0, 0, false⟩
  | c_reserve {s s' : St} : Legal s → reserve s = some s' → Legal s'
  | c_dispatch {s s' : St} : Legal s → dispatch s = some s' → Legal s'
  | c_admit {s s' : St} (scope rev owner : Bool) : Legal s → admit s scope rev owner = some s' → Legal s'
  | c_settle {s s' : St} : Legal s → settle s = some s' → Legal s'
  | c_reply {s s' : St} : Legal s → reply s = some s' → Legal s'
  | c_retire {s s' : St} : Legal s → retire s = some s' → Legal s'

theorem legal_ordered (s : St) (h : Legal s) : ordered s := by
  induction h with
  | init => unfold ordered; simp
  | c_reserve hs e ih => exact reserve_ordered _ _ ih e
  | c_dispatch hs e ih => exact dispatch_ordered _ _ ih e
  | c_admit scope rev owner hs e ih => exact admit_ordered _ _ scope rev owner ih e
  | c_settle hs e ih => exact settle_ordered _ _ ih e
  | c_reply hs e ih => exact reply_ordered _ _ ih e
  | c_retire hs e ih => exact retire_ordered _ _ ih e

/-- In every legal state there is at most one admission. -/
theorem legal_one_admission (s : St) (h : Legal s) : s.admissions ≤ 1 := by
  have o := legal_ordered s h
  unfold ordered at o
  omega

/-- In every legal state, once admitted, no transition admits again. -/
theorem legal_no_second_admit (s : St) (_h : Legal s) (hs : s.admissions = 1) (scope rev owner : Bool) :
    admit s scope rev owner = none := second_admit_impossible s scope rev owner hs

-- Boundary examples: zero, maximum and overflow revisions, equal ids, a foreign parent.
def good : Tup := ⟨7, 8, 12, 1, 5⟩

example : decideT good good good true true true = true := by decide
example : decideT good good { good with rev := 0 } true true true = false := by decide
example : decideT { good with rev := 0 } { good with rev := 0 } { good with rev := 0 } true true true = false := by decide
example : decideT { good with rev := 4294967295 } { good with rev := 4294967295 } { good with rev := 4294967295 }
    true true true = true := by decide
example : decideT { good with rev := 4294967296 } { good with rev := 4294967296 } { good with rev := 4294967296 }
    true true true = false := by decide
example : decideT { good with child := 7 } { good with child := 7 } { good with child := 7 } true true true = false := by decide
example : decideT { good with parent := 9 } good good true true true = false := by decide
example : decideT good good { good with grant := 6 } true true true = false := by decide
example : decideT good good good true false true = false := by decide

end RerunDecision

#print axioms RerunDecision.rerun_admit_sound
#print axioms RerunDecision.rerun_admit_refuses_mismatch
#print axioms RerunDecision.legal_no_second_admit
