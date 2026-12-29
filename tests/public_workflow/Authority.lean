/- The pure part of the public-workflow contract. The CLI and wire cases check
   that the flags below come from the sealed plan and the live coordinator. -/
namespace PublicWorkflow

inductive Route where
  | search | page
  deriving DecidableEq

structure Admission where
  route : Route
  selected : Route
  frozen : Bool
  sameOwner : Bool
  sameAttempt : Bool
  sameGeneration : Bool
  destinationAllowed : Bool
  inBudget : Bool
  stopped : Bool

def allows (a : Admission) : Prop :=
  a.route = a.selected ∧ a.frozen = true ∧ a.sameOwner = true ∧
  a.sameAttempt = true ∧ a.sameGeneration = true ∧
  a.destinationAllowed = true ∧ a.inBudget = true ∧ a.stopped = false

def credentialAllowed (a : Admission) : Prop :=
  allows a ∧ a.route = .search

theorem page_does_not_read_credentials (a : Admission) (h : a.route = .page) :
    ¬ credentialAllowed a := by
  intro permitted
  have impossible := permitted.2
  rw [h] at impossible
  cases impossible

theorem search_does_not_authorize_page (a : Admission)
    (h : a.route = .page) (grant : a.selected = .search) : ¬ allows a := by
  intro permitted
  have impossible := permitted.1
  rw [h, grant] at impossible
  cases impossible

theorem revoked_does_not_send (a : Admission) (revoked : a.sameGeneration = false) :
    ¬ allows a := by
  intro permitted
  have impossible := permitted.2.2.2.2.1
  rw [revoked] at impossible
  cases impossible

theorem stopped_does_not_publish (a : Admission) (cancelled : a.stopped = true) :
    ¬ allows a := by
  intro permitted
  have impossible := permitted.2.2.2.2.2.2.2
  rw [cancelled] at impossible
  cases impossible

theorem bounded_write (used count capacity : Nat)
    (fits : used ≤ capacity) (room : count ≤ capacity - used) :
    used + count ≤ capacity := by omega

end PublicWorkflow
