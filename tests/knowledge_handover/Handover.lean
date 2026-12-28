/-! The selected close's recovery decision and revision bound. Native IO
supplies the authority and publication facts assumed by these theorems. -/
namespace NokoKnowledgeHandover

inductive Phase where
  | claimed | sending | done
  deriving DecidableEq

inductive Image where
  | exact | vacantAtVersion | unknown
  deriving DecidableEq

inductive Decision where
  | arm | record | disclose | refuse
  deriving DecidableEq

def decide (phase : Phase) (image : Image) (authority : Bool) : Decision :=
  if !authority then .refuse else
    match phase, image with
    | .claimed, .vacantAtVersion => .arm
    | .sending, .exact => .record
    | .done, .exact => .disclose
    | _, _ => .refuse

theorem revocation_refuses (p : Phase) (i : Image) :
    decide p i false = .refuse := by
  rfl

theorem send_requires_unarmed_claim (p : Phase) (i : Image) (a : Bool) :
    decide p i a = .arm ↔ p = .claimed ∧ i = .vacantAtVersion ∧ a = true := by
  cases p <;> cases i <;> cases a <;> decide

theorem lost_ack_cannot_rearm (i : Image) (a : Bool) :
    decide .sending i a ≠ .arm ∧ decide .done i a ≠ .arm := by
  cases i <;> cases a <;> decide

theorem recovery_requires_exact_effect (p : Phase) (i : Image) (a : Bool) :
    decide p i a = .record ↔ p = .sending ∧ i = .exact ∧ a = true := by
  cases p <;> cases i <;> cases a <;> decide

theorem disclosure_requires_exact_done (p : Phase) (i : Image) (a : Bool) :
    decide p i a = .disclose ↔ p = .done ∧ i = .exact ∧ a = true := by
  cases p <;> cases i <;> cases a <;> decide

theorem revision_bound (rev : Nat) :
    rev ≤ 9223372036854775807 - 2 ↔ rev + 2 ≤ 9223372036854775807 := by
  omega

end NokoKnowledgeHandover
