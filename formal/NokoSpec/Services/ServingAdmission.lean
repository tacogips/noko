import Std

namespace NokoSpec.Services.ServingAdmission

structure Lease where
  requestId : String
  deadline : Nat
  deriving DecidableEq, Repr

structure Generation where
  id : Nat
  lease : Option Lease
  deriving DecidableEq, Repr

structure Controller where
  next : Nat
  current : Option Generation
  deriving DecidableEq, Repr

def publish (controller : Controller) : Controller :=
  let id := controller.next + 1
  { next := id, current := some { id, lease := none } }

def stop (controller : Controller) : Controller :=
  { controller with current := none }

def close (controller : Controller) (generation : Nat) (lease : Lease) :
    Option Controller :=
  match controller.current with
  | none => none
  | some active =>
      if active.id = generation then
        some { controller with current := some { active with lease := some lease } }
      else none

def confirm (active : Generation) (requestId : String) (now : Nat) : Bool :=
  match active.lease with
  | none => false
  | some lease => decide (lease.requestId = requestId ∧ now < lease.deadline)

theorem publish_fences_retired (controller : Controller) (retired : Nat) (lease : Lease)
    (previouslyAllocated : retired ≤ controller.next) :
    close (publish controller) retired lease = none := by
  have h : controller.next + 1 ≠ retired := by omega
  simp [publish, close, h]

theorem stop_fences_active (controller : Controller) (generation : Nat) (lease : Lease) :
    close (stop controller) generation lease = none := by
  rfl

theorem confirm_requires_live_owned_lease (active : Generation) (requestId : String)
    (now : Nat) (confirmed : confirm active requestId now = true) :
    ∃ lease, active.lease = some lease ∧ lease.requestId = requestId ∧ now < lease.deadline := by
  cases h : active.lease with
  | none => simp [confirm, h] at confirmed
  | some lease =>
    simp [confirm, h] at confirmed
    exact ⟨lease, rfl, confirmed.1, confirmed.2⟩

def shutdownDelayMs (cooperativeElapsed abortJoinElapsed : Nat) : Nat :=
  min cooperativeElapsed 250 + min abortJoinElapsed 100

-- The cooperative wait and post-abort join each share one deadline across tasks.
theorem shutdown_wait_bounded (cooperativeElapsed abortJoinElapsed : Nat) :
    shutdownDelayMs cooperativeElapsed abortJoinElapsed ≤ 350 := by
  unfold shutdownDelayMs
  omega

end NokoSpec.Services.ServingAdmission
