namespace TurnProposal

inductive Choice where
  | approve
  | dismiss
  deriving DecidableEq

inductive Decision where
  | pending
  | approved
  | rejected
  deriving DecidableEq

def decide (decision : Decision) (choice : Choice) : Decision :=
  match decision, choice with
  | .pending, .approve => .approved
  | .pending, .dismiss => .rejected
  | settled, _ => settled

def rights (decision : Decision) : Nat × Nat :=
  if decision = .approved then (1, 1) else (0, 0)

theorem decision_once (first second : Choice) :
    decide (decide .pending first) second = decide .pending first := by
  cases first <;> cases second <;> rfl

theorem dismissal_has_no_rights (later : Choice) :
    rights (decide (decide .pending .dismiss) later) = (0, 0) := by
  cases later <;> rfl

inductive Observation where
  | missing
  | exact
  | unknown
  deriving DecidableEq

def dispatch (prepared approved token live : Bool) (observed : Observation) : Bool :=
  prepared && approved && token && live && (if observed = .missing then true else false)

theorem dispatch_requires_authoritative_absence
    (p a t l : Bool) (o : Observation) (h : dispatch p a t l o = true) :
    o = .missing := by
  cases o <;> simp_all [dispatch]

theorem dispatch_requires_original_token
    (p a t l : Bool) (o : Observation) (h : dispatch p a t l o = true) :
    t = true := by
  cases p <;> cases a <;> cases t <;> cases l <;> cases o <;> simp_all [dispatch]

inductive Delivery where
  | queued
  | prepared
  | published (revision : Nat)
  | acknowledged (revision : Nat)
  deriving DecidableEq

def publish (now : Delivery) (p a t l : Bool) (o : Observation) (revision : Nat) : Delivery :=
  match now with
  | .prepared => if dispatch p a t l o then .published revision else now
  | _ => now

def acknowledge (now : Delivery) (observed : Observation) (revision : Nat) : Delivery :=
  match now, observed with
  | .published expected, .exact =>
    if revision = expected then .acknowledged expected else now
  | _, _ => now

theorem publish_once (p a t l p' a' t' l' : Bool) (o o' : Observation) (r r' : Nat) :
    publish (publish .prepared p a t l o r) p' a' t' l' o' r' =
      if dispatch p a t l o then .published r else publish .prepared p' a' t' l' o' r' := by
  cases h : dispatch p a t l o <;> simp [publish, h]

theorem unknown_leaves_prepared (p a t l : Bool) (revision : Nat) :
    publish .prepared p a t l .unknown revision = .prepared := by
  simp [publish, dispatch]

theorem acknowledgement_requires_exact_receipt (now : Delivery) (o : Observation) (r : Nat)
    (h : acknowledge now o r ≠ now) : o = .exact := by
  cases now <;> cases o <;> simp_all [acknowledge]

theorem acknowledgement_preserves_revision (expected received : Nat) :
    acknowledge (.published expected) .exact received = .acknowledged expected ↔ received = expected := by
  simp [acknowledge]

#print axioms decision_once
#print axioms dismissal_has_no_rights
#print axioms dispatch_requires_authoritative_absence
#print axioms dispatch_requires_original_token
#print axioms publish_once
#print axioms unknown_leaves_prepared
#print axioms acknowledgement_requires_exact_receipt
#print axioms acknowledgement_preserves_revision

end TurnProposal
