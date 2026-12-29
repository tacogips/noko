/- Pure admission and custody obligations. Native paths independently check
   ownership, durable publication and the bytes the transport consumes. -/
namespace MediaSpeech

def canonicalMask (version value : Nat) : Prop :=
  version = 1 ∧ 1 ≤ value ∧ value ≤ 15

def admit (required requested resolved : Nat) : Prop :=
  canonicalMask 1 required ∧ required = requested ∧ required = resolved

theorem zero_or_unknown_refused (required requested resolved : Nat)
    (invalid : required = 0 ∨ 15 < required) : ¬ admit required requested resolved := by
  intro h
  have lo := h.1.2.1
  have hi := h.1.2.2
  omega

theorem extra_or_substituted_authority_refused (required requested resolved : Nat)
    (changed : requested ≠ required ∨ resolved ≠ required) :
    ¬ admit required requested resolved := by
  intro h
  exact changed.elim (fun neq => neq h.2.1.symm) (fun neq => neq h.2.2.symm)

inductive Disposition where
  | absent | reserved | dispatched | success | uncertain
  deriving DecidableEq

def canProject (state : Disposition) (run owner key digest : Bool) : Prop :=
  state = .success ∧ run = true ∧ owner = true ∧ key = true ∧ digest = true

theorem staged_or_uncertain_product_cannot_authorize (state : Disposition)
    (run owner key digest : Bool) (unsettled : state ≠ .success) :
    ¬ canProject state run owner key digest := fun h => unsettled h.1

def canDispatch (state : Disposition) (live : Bool) : Prop :=
  state = .reserved ∧ live = true

theorem recorded_dispatch_cannot_repeat (state : Disposition) (live : Bool)
    (issued : state = .dispatched ∨ state = .success ∨ state = .uncertain) :
    ¬ canDispatch state live := by
  intro h
  rw [h.1] at issued
  simp at issued

theorem bounded_custody (used next cap : Nat) (h : used ≤ cap)
    (room : next ≤ cap - used) : used + next ≤ cap := by omega

end MediaSpeech

namespace AppleLocalCustody

def validMeasurement (memory quota period soft hard requestedMiB cpus pids : Nat) : Prop :=
  memory = requestedMiB * 1048576 ∧ 0 < period ∧ period ≤ 1000000 ∧
  quota = period * cpus ∧ soft = pids ∧ hard = pids

theorem quota_and_both_limits_match {memory quota period soft hard mib cpus pids : Nat}
    (h : validMeasurement memory quota period soft hard mib cpus pids) :
    quota = period * cpus ∧ soft = pids ∧ hard = pids :=
  h.2.2.2

def canPublish (authorized matchingNonce stopped reaped cleaned : Bool) : Prop :=
  authorized = true ∧ matchingNonce = true ∧ stopped = true ∧ reaped = true ∧ cleaned = true

theorem reap_does_not_authorize_publication {authorized matchingNonce reaped cleaned : Bool} :
    ¬ canPublish authorized matchingNonce false reaped cleaned := by
  intro published
  cases published.2.2.1

theorem stale_or_unclean_refuses_publication {authorized nonce stopped reaped cleaned : Bool}
    (bad : nonce = false ∨ cleaned = false) :
    ¬ canPublish authorized nonce stopped reaped cleaned := by
  intro published
  rcases bad with bad | bad
  · rw [bad] at published
    cases published.2.1
  · rw [bad] at published
    cases published.2.2.2.2

end AppleLocalCustody
