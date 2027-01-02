-- Obligations of `noko workflow checkout|create`
-- (docs/migration/noko-workflow-new-and-checkout.md, "Acceptance evidence").
--
-- The definitions mirror odin/workflowcopy/policy.odin and identity.odin.
-- (1) The write permission holds exactly when the authority, ID, sequence,
-- commit, revision, instance and target comparisons hold. (2) Inventories are
-- equal exactly when the tree comparison accepts them. (3) The rename changes
-- only the root identifier span. (4) A refused decision authorizes no write.
-- (5) Recovery never moves a leaf that this run did not publish. Filesystem
-- atomicity and SQLite behavior are native obligations of the process checks.
-- No `sorry`, no admits and no added axioms.

namespace WorkflowCopy

structure Evidence where
  authority : Nat
  id : List UInt8
  sequence : Int
  commit : Int
  revision : Nat
  instanceDigest : Nat
  deriving DecidableEq

def present (a : Evidence) : Prop :=
  a.authority ≠ 0 ∧ a.id ≠ [] ∧ 0 < a.sequence ∧ 0 < a.commit

instance (a : Evidence) : Decidable (present a) :=
  inferInstanceAs (Decidable (a.authority ≠ 0 ∧ a.id ≠ [] ∧ 0 < a.sequence ∧ 0 < a.commit))

def sameEvidence (a b : Evidence) : Bool :=
  decide (present a) && decide (a.authority = b.authority) && decide (a.id = b.id) &&
  decide (a.sequence = b.sequence) && decide (a.commit = b.commit) &&
  decide (a.revision = b.revision) && decide (a.instanceDigest = b.instanceDigest)

theorem sameEvidence_iff (a b : Evidence) :
    sameEvidence a b = true ↔ present a ∧ a = b := by
  cases a
  cases b
  simp [sameEvidence, and_assoc]

inductive Target where
  | absent
  | owned
  | foreign
  deriving DecidableEq

inductive Decision where
  | stale
  | exists_
  | foreign
  | create
  | replace
  deriving DecidableEq

def decideCopy (selected head : Evidence) (target : Target) (overwrite : Bool) : Decision :=
  if sameEvidence selected head then
    match target with
    | .absent => .create
    | .owned => if overwrite then .replace else .exists_
    | .foreign => if overwrite then .foreign else .exists_
  else .stale

def authorizes : Decision → Bool
  | .create => true
  | .replace => true
  | _ => false

theorem permission_iff (selected head : Evidence) (target : Target) (overwrite : Bool) :
    authorizes (decideCopy selected head target overwrite) = true ↔
      (present selected ∧ selected = head) ∧
      (target = .absent ∨ (target = .owned ∧ overwrite = true)) := by
  rw [← sameEvidence_iff]
  cases h : sameEvidence selected head <;> cases target <;> cases overwrite <;>
    simp [decideCopy, authorizes, h]

theorem foreign_never_authorized (selected head : Evidence) (overwrite : Bool) :
    authorizes (decideCopy selected head .foreign overwrite) = false := by
  cases h : sameEvidence selected head <;> cases overwrite <;>
    simp [decideCopy, authorizes, h]

structure Entry where
  path : List UInt8
  kind : Nat
  executable : Bool
  bytes : List UInt8
  deriving DecidableEq

def sameEntries : List Entry → List Entry → Bool
  | [], [] => true
  | a :: as, b :: bs => decide (a = b) && sameEntries as bs
  | _, _ => false

theorem sameEntries_iff (a b : List Entry) : sameEntries a b = true ↔ a = b := by
  induction a generalizing b with
  | nil => cases b <;> simp [sameEntries]
  | cons x xs ih =>
    cases b with
    | nil => simp [sameEntries]
    | cons y ys => simp [sameEntries, ih]

theorem extra_entry_rejected (tree : List Entry) (extra : Entry) :
    sameEntries (extra :: tree) tree = false := by
  cases h : sameEntries (extra :: tree) tree with
  | false => rfl
  | true =>
    have equal := (sameEntries_iff _ _).mp h
    have lengths := congrArg List.length equal
    simp at lengths

/-- The source is split at the root identifier token. -/
structure Split where
  before : List UInt8
  token : List UInt8
  after : List UInt8

def original (s : Split) : List UInt8 := s.before ++ s.token ++ s.after

def rendered (s : Split) (replacement : List UInt8) : List UInt8 :=
  s.before ++ replacement ++ s.after

theorem rename_keeps_prefix (s : Split) (replacement : List UInt8) :
    (rendered s replacement).take s.before.length = (original s).take s.before.length := by
  simp only [rendered, original, List.append_assoc, List.take_left]

theorem rename_keeps_suffix (s : Split) (replacement : List UInt8) :
    (rendered s replacement).drop (s.before.length + replacement.length) =
      (original s).drop (s.before.length + s.token.length) := by
  have left : rendered s replacement = (s.before ++ replacement) ++ s.after := rfl
  have right : original s = (s.before ++ s.token) ++ s.after := rfl
  rw [left, right, ← List.length_append, ← List.length_append,
    List.drop_left, List.drop_left]

theorem same_token_is_identity (s : Split) : rendered s s.token = original s := rfl

/-- The bytes written by one decision. -/
def writes (d : Decision) (bytes : List UInt8) : Option (List UInt8) :=
  if authorizes d then some bytes else none

theorem refused_writes_nothing (d : Decision) (bytes : List UInt8)
    (refused : authorizes d = false) : writes d bytes = none := by
  simp [writes, refused]

inductive Recovery where
  | unchanged
  | withdrawNew
  | exchangeBack
  | reportCommitted
  | keepBoth
  deriving DecidableEq

def recover (published committed exchanged leafIsNew displacedIsOld : Bool) : Recovery :=
  if published = false then .unchanged
  else if committed = true then .reportCommitted
  else if leafIsNew = false then .keepBoth
  else if exchanged = false then .withdrawNew
  else if displacedIsOld = false then .keepBoth
  else .exchangeBack

theorem foreign_leaf_is_never_moved (published committed exchanged displaced : Bool) :
    recover published committed exchanged false displaced ≠ .withdrawNew ∧
    recover published committed exchanged false displaced ≠ .exchangeBack := by
  cases published <;> cases committed <;> cases exchanged <;> cases displaced <;> decide

theorem exchange_back_needs_both (published committed exchanged leaf displaced : Bool)
    (h : recover published committed exchanged leaf displaced = .exchangeBack) :
    leaf = true ∧ displaced = true ∧ committed = false := by
  revert h
  cases published <;> cases committed <;> cases exchanged <;> cases leaf <;>
    cases displaced <;> decide

def sample : Evidence := ⟨1, [111], 1, 1, 2, 3⟩

example : decideCopy sample sample .absent false = .create := by decide
example : decideCopy sample sample .owned false = .exists_ := by decide
example : decideCopy sample sample .owned true = .replace := by decide
example : decideCopy sample sample .foreign true = .foreign := by decide
example : decideCopy sample { sample with sequence := 3 } .owned true = .stale := by decide
example : decideCopy { sample with authority := 0 } { sample with authority := 0 }
    .absent true = .stale := by decide

#print axioms sameEvidence_iff
#print axioms permission_iff
#print axioms foreign_never_authorized
#print axioms sameEntries_iff
#print axioms extra_entry_rejected
#print axioms rename_keeps_prefix
#print axioms rename_keeps_suffix
#print axioms refused_writes_nothing
#print axioms foreign_leaf_is_never_moved
#print axioms exchange_back_needs_both

end WorkflowCopy
