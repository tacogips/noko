-- Proofs over the comparisons of odin/typedrun. They do not certify IO.
namespace Typed

inductive Refusal where
  | accept | validation | unsupported | resolver
  deriving DecidableEq

def decideExecute (nameEqual botBlank badObject badBudget unbound hasMax hasLocal maxEqual hasEntry entryEqual : Bool) : Refusal :=
  if botBlank || badObject || badBudget then .validation
  else if unbound || (hasMax && !hasLocal) then .unsupported
  else if !nameEqual || (hasMax && !maxEqual) || (hasEntry && !entryEqual) then .resolver
  else .accept

def decideRerun (workflow session step manager preserve badBudget hasMax hasLocal maxEqual : Bool) : Refusal :=
  if badBudget then .validation
  else if manager || preserve || (hasMax && !hasLocal) then .unsupported
  else if !workflow || !session || !step then .resolver
  else if hasLocal && (!hasMax || !maxEqual) then .resolver
  else .accept

theorem execute_accept_binds (n b o g u m l e h q : Bool)
    (ok : decideExecute n b o g u m l e h q = .accept) :
    n = true ∧ u = false ∧ (m = true → l = true ∧ e = true) ∧ (h = true → q = true) := by
  revert ok
  cases n <;> cases b <;> cases o <;> cases g <;> cases u <;> cases m <;> cases l <;> cases e <;> cases h <;> cases q <;> decide

theorem rerun_accept_binds (w s t a p g m l e : Bool)
    (ok : decideRerun w s t a p g m l e = .accept) :
    w = true ∧ s = true ∧ t = true ∧ a = false ∧ p = false ∧ m = l ∧ (l = true → e = true) := by
  revert ok
  cases w <;> cases s <;> cases t <;> cases a <;> cases p <;> cases g <;> cases m <;> cases l <;> cases e <;> decide

inductive ImportMode where
  | fresh | preserve
  deriving DecidableEq

structure PrefixEvidence where
  identity : Bool
  linear : Bool
  attempts : Bool
  receipts : Bool
  results : Bool
  provenance : Bool
  revision : Bool
  owner : Bool
  atomicImport : Bool

inductive HistoryState where
  | unchecked | candidate | measured (e : PrefixEvidence)

inductive RerunDecision where
  | refused (r : Refusal)
  | needsOwner
  | accepted (mode : ImportMode)
  deriving DecidableEq

def verified (e : PrefixEvidence) : Bool :=
  e.identity && e.linear && e.attempts && e.receipts && e.results &&
    e.provenance && e.revision && e.owner && e.atomicImport

def finishDecision (r : Refusal) (onAccept : RerunDecision) : RerunDecision :=
  if r = .accept then onAccept else .refused r

def decideWithPrefix (w s t manager preserve budget hasMax localMax equal : Bool)
    (history : HistoryState) : RerunDecision :=
  let unchecked := match history with
    | .unchecked => true
    | _ => false
  finishDecision (decideRerun w s t manager (preserve && unchecked) budget hasMax localMax equal)
    (if !preserve then .accepted .fresh
     else match history with
       | .unchecked => .refused .unsupported
       | .candidate => .needsOwner
       | .measured e => if verified e then .accepted .preserve else .refused .resolver)

def uncheckedDecision (r : Refusal) : RerunDecision :=
  finishDecision r (.accepted .fresh)

theorem unchecked_agrees (w s t a p g m l e : Bool) :
    decideWithPrefix w s t a p g m l e .unchecked =
      uncheckedDecision (decideRerun w s t a p g m l e) := by
  cases p
  · rfl
  · cases g <;> unfold decideWithPrefix uncheckedDecision finishDecision decideRerun <;> simp

theorem fresh_ignores_history (w s t a g m l e : Bool) (h : HistoryState) :
    decideWithPrefix w s t a false g m l e h =
      uncheckedDecision (decideRerun w s t a false g m l e) := rfl

theorem preserve_requires_all_evidence (w s t a p g m l e : Bool) (h : HistoryState)
    (accepted : decideWithPrefix w s t a p g m l e h = .accepted .preserve) :
    p = true ∧ ∃ v, h = .measured v ∧
      (w = true ∧ s = true ∧ t = true ∧ a = false ∧ m = l ∧ (l = true → e = true)) ∧
      (v.identity = true ∧ v.linear = true ∧ v.attempts = true ∧ v.receipts = true ∧
       v.results = true ∧ v.provenance = true ∧ v.revision = true ∧ v.owner = true ∧ v.atomicImport = true) := by
  cases p
  · rw [fresh_ignores_history] at accepted
    unfold uncheckedDecision finishDecision at accepted
    split at accepted <;> contradiction
  · cases h with
    | unchecked =>
      rw [unchecked_agrees] at accepted
      unfold uncheckedDecision finishDecision at accepted
      split at accepted <;> contradiction
    | candidate =>
      unfold decideWithPrefix finishDecision at accepted
      simp only [Bool.and_false, Bool.not_true, Bool.false_eq_true, ↓reduceIte] at accepted
      split at accepted <;> contradiction
    | measured v =>
      unfold decideWithPrefix finishDecision at accepted
      simp only [Bool.and_false, Bool.not_true, Bool.false_eq_true, ↓reduceIte] at accepted
      split at accepted
      · rename_i base
        have binds := rerun_accept_binds w s t a false g m l e base
        split at accepted
        · rename_i allVerified
          exact ⟨rfl, v, rfl, ⟨binds.1, binds.2.1, binds.2.2.1, binds.2.2.2.1,
            binds.2.2.2.2.2.1, binds.2.2.2.2.2.2⟩,
            by simpa [verified, Bool.and_eq_true, and_assoc] using allVerified⟩
        · contradiction
      · contradiction

theorem verified_true_selects_import (w s t manager badBudget hasMax localMax equal : Bool)
    (ev : PrefixEvidence)
    (request : decideRerun w s t manager false badBudget hasMax localMax equal = .accept)
    (evidence : verified ev = true) :
    decideWithPrefix w s t manager true badBudget hasMax localMax equal (.measured ev) =
      .accepted .preserve := by
  unfold decideWithPrefix
  simp only [Bool.and_false, Bool.not_true, Bool.false_eq_true, ↓reduceIte, evidence]
  rw [request]
  rfl

def selectPrefix (live unchanged vacant : Bool) (mode : ImportMode)
    (expected observed : List Nat) : Option (List Nat) :=
  if live && unchanged && vacant then
    match mode with
    | .fresh => if observed.isEmpty then some [] else none
    | .preserve =>
      if expected ≠ [] ∧ expected.length ≤ 3 ∧ expected.Nodup ∧ expected = observed
      then some observed else none
  else none

theorem selection_preserves_order (live unchanged vacant : Bool) (expected observed rows : List Nat)
    (selected : selectPrefix live unchanged vacant .preserve expected observed = some rows) :
    live = true ∧ unchanged = true ∧ vacant = true ∧ rows = expected := by
  simp only [selectPrefix] at selected
  split at selected
  · rename_i authority
    split at selected
    · rename_i valid
      injection selected with same
      rcases (by simpa [Bool.and_eq_true, and_assoc] using authority : live = true ∧ unchanged = true ∧ vacant = true) with ⟨l, u, v⟩
      exact ⟨l, u, v, same.symm.trans valid.2.2.2.symm⟩
    · contradiction
  · contradiction

-- The import initializer creates evidence entries and never adds dispatches.
def installPrefix (rows : List Nat) (starts : Nat) : List Nat × Nat := (rows, starts)

theorem import_creates_no_starts (rows : List Nat) (starts : Nat) :
    (installPrefix rows starts).2 = starts := rfl

structure SeededPrefix where
  imports : List Nat
  ready : Option Nat
  used : Nat
  starts : Nat

def seededPrefix (target base : Nat) (rows : List Nat) : SeededPrefix :=
  ⟨(installPrefix rows 0).1, some target, base, (installPrefix rows 0).2⟩

def appendLocal (seed : SeededPrefix) (localSteps : List Nat) : SeededPrefix :=
  localSteps.foldl
    (fun state _ => { state with ready := none, used := state.used + 1, starts := state.starts + 1 })
    seed

theorem append_local_counts (seed : SeededPrefix) (localSteps : List Nat) :
    (appendLocal seed localSteps).used = seed.used + localSteps.length ∧
    (appendLocal seed localSteps).starts = seed.starts + localSteps.length := by
  induction localSteps generalizing seed with
  | nil => simp [appendLocal]
  | cons step rest ih =>
    simpa [appendLocal, Nat.add_assoc, Nat.add_comm 1] using
      ih { seed with ready := none, used := seed.used + 1, starts := seed.starts + 1 }

theorem published_prefix_has_only_suffix_right (live unchanged vacant : Bool)
    (expected observed rows : List Nat) (target base : Nat) (localSteps : List Nat)
    (selected : selectPrefix live unchanged vacant .preserve expected observed = some rows) :
    (seededPrefix target base rows).imports = expected ∧
    (seededPrefix target base rows).ready = some target ∧
    (seededPrefix target base rows).starts = 0 ∧
    (appendLocal (seededPrefix target base rows) localSteps).used = base + localSteps.length ∧
    (appendLocal (seededPrefix target base rows) localSteps).starts = localSteps.length := by
  have order := (selection_preserves_order live unchanged vacant expected observed rows selected).2.2.2
  have counts := append_local_counts (seededPrefix target base rows) localSteps
  exact ⟨order, rfl, rfl, counts.1, by simpa [seededPrefix, installPrefix] using counts.2⟩

example : decideWithPrefix true true true false true false false false false
    (.measured ⟨true, true, true, true, true, true, true, true, true⟩) = .accepted .preserve := by decide

inductive PrefixEvent where
  | reserve | dispatch | close | patch | review | inbox
  deriving DecidableEq

def pureTriple : List PrefixEvent := [.reserve, .dispatch, .close]

theorem pure_stream_excludes_overlays (steps : Nat) :
    ∀ event ∈ (List.replicate steps pureTriple).flatten,
      event ≠ .patch ∧ event ≠ .review ∧ event ≠ .inbox := by
  induction steps with
  | zero => simp
  | succ n ih =>
    intro event present
    simp only [List.replicate_succ, List.flatten_cons, List.mem_append] at present
    rcases present with head | tail
    · simp [pureTriple] at head
      rcases head with h | h | h <;> subst event <;> decide
    · exact ih event tail

structure Family where
  parent : Nat
  root : Nat
  rows : List Nat

def preservingChild (source : Nat) (history : Family) : Family :=
  ⟨source, history.root, history.rows⟩

theorem preserving_grandchild (source child : Nat) (history : Family) :
    preservingChild child (preservingChild source history) = ⟨child, history.root, history.rows⟩ :=
  rfl

-- One measured JSONObject override. Parsing and measurement are assumed faithful.
structure Shape where
  present : Bool
  object : Bool
  members : Nat

def badShape (s : Shape) : Bool := s.present && !s.object

def unboundShape (s : Shape) : Bool := s.present && s.object && decide (0 < s.members)

def decideExecuteObjects (vars patch : Shape) (n b o g u m l e h q : Bool) : Refusal :=
  decideExecute n b (o || badShape vars || badShape patch) g (u || unboundShape vars || unboundShape patch) m l e h q

-- Omission and null, or a present empty object.
def emptyDefault (s : Shape) : Prop :=
  s.present = false ∨ (s.present = true ∧ s.object = true ∧ s.members = 0)

theorem default_shape_contributes_nothing (s : Shape) (held : emptyDefault s) :
    badShape s = false ∧ unboundShape s = false := by
  cases held with
  | inl absent => simp [badShape, unboundShape, absent]
  | inr empty => simp [badShape, unboundShape, empty.1, empty.2.1, empty.2.2]

theorem default_shapes_keep_the_decision (vars patch : Shape) (hv : emptyDefault vars) (hp : emptyDefault patch)
    (n b o g u m l e h q : Bool) :
    decideExecuteObjects vars patch n b o g u m l e h q = decideExecute n b o g u m l e h q := by
  unfold decideExecuteObjects
  rw [(default_shape_contributes_nothing vars hv).1, (default_shape_contributes_nothing vars hv).2,
    (default_shape_contributes_nothing patch hp).1, (default_shape_contributes_nothing patch hp).2]
  simp only [Bool.or_false]

theorem nonempty_is_never_admitted (vars patch : Shape) (n b o g u m l e h q : Bool)
    (full : unboundShape vars = true ∨ unboundShape patch = true) :
    decideExecuteObjects vars patch n b o g u m l e h q ≠ .accept := by
  intro ok
  unfold decideExecuteObjects at ok
  have unbound := (execute_accept_binds _ _ _ _ _ _ _ _ _ _ ok).2.1
  cases full with
  | inl hv => rw [hv] at unbound; simp at unbound
  | inr hp => rw [hp] at unbound; simp at unbound

theorem bad_shape_is_validation (vars patch : Shape) (n b o g u m l e h q : Bool)
    (full : badShape vars = true ∨ badShape patch = true) :
    decideExecuteObjects vars patch n b o g u m l e h q = .validation := by
  have held : (b || (o || badShape vars || badShape patch) || g) = true := by
    cases full with
    | inl hv => simp [hv]
    | inr hp => simp [hp]
  unfold decideExecuteObjects decideExecute
  split
  · rfl
  · rename_i other
    exact absurd held other

theorem nonempty_is_unsupported_unless_invalid (vars patch : Shape) (n b o g u m l e h q : Bool)
    (full : unboundShape vars = true ∨ unboundShape patch = true)
    (shape : (b || (o || badShape vars || badShape patch) || g) = false) :
    decideExecuteObjects vars patch n b o g u m l e h q = .unsupported := by
  have held : ((u || unboundShape vars || unboundShape patch) || (m && !l)) = true := by
    cases full with
    | inl hv => simp [hv]
    | inr hp => simp [hp]
  unfold decideExecuteObjects decideExecute
  split
  · rename_i invalid
    rw [shape] at invalid
    contradiction
  · rfl

example : unboundShape ⟨true, true, 0⟩ = false := by decide
example : unboundShape ⟨true, true, 1⟩ = true := by decide
example : unboundShape ⟨true, true, 9223372036854775807⟩ = true := by decide

def rerunLimit (requested parent base : Nat) : Option Nat :=
  let chosen := if requested = 0 then parent else requested
  if base < chosen ∧ chosen ≤ parent then some chosen else none

theorem inherited_limit (parent base : Nat) :
    rerunLimit 0 parent base = if base < parent then some parent else none := by
  simp [rerunLimit]

theorem explicit_limit (requested parent base : Nat) (supplied : requested ≠ 0) :
    rerunLimit requested parent base =
      if base < requested ∧ requested ≤ parent then some requested else none := by
  simp [rerunLimit, supplied]

theorem accepted_limit_has_room (requested parent base chosen : Nat)
    (accepted : rerunLimit requested parent base = some chosen) :
    base + 1 ≤ chosen ∧ chosen ≤ parent := by
  simp only [rerunLimit] at accepted
  split at accepted <;> split at accepted <;> simp_all <;> omega

theorem chosen_limit_is_strictly_above_base_and_within_parent (r p b v : Nat)
    (nonzero : r ≠ 0) (chosen : rerunLimit r p b = some v) : v = r ∧ b < v ∧ v ≤ p := by
  rw [explicit_limit r p b nonzero] at chosen
  split at chosen
  · rename_i valid
    injection chosen with same
    omega
  · contradiction

example : rerunLimit 0 1 1 = none := by decide
example : rerunLimit 1 5 0 = some 1 := by decide

example : rerunLimit 3 8 2 = some 3 := by decide
example : rerunLimit 8 8 2 = some 8 := by decide
example : rerunLimit 2 8 2 = none := by decide
example : rerunLimit 9 8 2 = none := by decide

inductive Terminal where
  | missing | succeeded | failed | cancelled | other
  deriving DecidableEq

def executeExit : Terminal → Option Nat
  | .succeeded => some 0
  | .cancelled => some 130
  | _ => none

theorem answered_execute_is_terminal (t : Terminal) (answered : executeExit t ≠ none) :
    t = .succeeded ∨ t = .cancelled := by
  revert answered
  cases t <;> decide

def publishable (confirmed identity lineage : Bool) : Bool := confirmed && identity && lineage

theorem publication_needs_all_evidence (c i l : Bool) (published : publishable c i l = true) :
    c = true ∧ i = true ∧ l = true := by
  revert published
  cases c <;> cases i <;> cases l <;> decide

-- One attempt. Every step consumes the right of the step before it.
structure Counts where
  attempts : Nat
  admissions : Nat
  starts : Nat
  terminals : Nat
  replies : Nat

def ordered (c : Counts) : Prop :=
  c.replies ≤ c.terminals ∧ c.terminals ≤ c.starts ∧ c.starts ≤ c.admissions ∧
    c.admissions ≤ c.attempts ∧ c.attempts ≤ 1

theorem at_most_one_reply (c : Counts) (held : ordered c) : c.replies ≤ 1 := by
  unfold ordered at held
  omega

-- Measured controls can discharge only an assertion whose value was compared.
inductive Control where
  | omitted | invalid | missing | different | matches
  deriving DecidableEq

def compared (c : Control) : Bool :=
  decide (c = .different ∨ c = .matches)

def decideEffective (invalid unbound differs variables patch : Bool)
    (v p : Control) (controls : List Control) : Refusal :=
  if invalid || decide (v = .invalid) || decide (p = .invalid) ||
      controls.contains .invalid then .validation
  else if unbound || decide (v = .missing) || decide (p = .missing) ||
      controls.contains .missing || (variables && !compared v) ||
      (patch && !compared p) then .unsupported
  else if differs || decide (v = .different) || decide (p = .different) ||
      controls.contains .different then .resolver
  else .accept

theorem effective_accept_requires_comparisons (invalid unbound differs variables patch : Bool)
    (v p : Control) (controls : List Control)
    (ok : decideEffective invalid unbound differs variables patch v p controls = .accept) :
    unbound = false ∧ (variables = true → v = .matches) ∧ (patch = true → p = .matches) ∧
      controls.contains .invalid = false ∧ controls.contains .missing = false ∧
      controls.contains .different = false := by
  unfold decideEffective at ok
  split at ok
  · contradiction
  split at ok
  · contradiction
  split at ok
  · contradiction
  rename_i valid bound equal
  simp at valid bound equal
  obtain ⟨_, noInvalid⟩ := valid
  obtain ⟨⟨⟨⟨⟨unboundFalse, _⟩, _⟩, noMissing⟩, vBound⟩, pBound⟩ := bound
  obtain ⟨⟨⟨_, vEqual⟩, pEqual⟩, noDifferent⟩ := equal
  refine ⟨unboundFalse, ?_, ?_, by simpa using noInvalid, by simpa using noMissing, by simpa using noDifferent⟩
  · intro supplied
    have h := vBound supplied
    cases v <;> simp_all [compared]
  · intro supplied
    have h := pBound supplied
    cases p <;> simp_all [compared]

def effectiveIssueLimit (steps authored host requested loops : Nat) : Nat :=
  min (if requested > 0 then requested else if loops > 0 then steps + loops else host)
    (min authored host)

theorem effective_issue_limit_bounded (steps authored host requested loops : Nat) :
    effectiveIssueLimit steps authored host requested loops ≤ authored ∧
    effectiveIssueLimit steps authored host requested loops ≤ host := by
  unfold effectiveIssueLimit
  omega

theorem explicit_step_limit_takes_precedence (steps authored host requested loops : Nat)
    (positive : requested > 0) :
    effectiveIssueLimit steps authored host requested loops = min requested (min authored host) := by
  simp [effectiveIssueLimit, positive]

end Typed
