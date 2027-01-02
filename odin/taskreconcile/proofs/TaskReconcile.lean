-- The reconcile decision of one leased attempt. These statements cover the
-- guards and counters only, not SQLite atomicity, ownership or clock parsing.
namespace TaskReconcile

-- The largest counter that fits the signed database columns.
def maxCounter : Nat := 9223372036854775807

structure State where
  leaseActive : Bool
  expires : Nat
  attemptLive : Bool
  sessionOpen : Bool
  pendingRequest : Bool
  taskFence : Nat
  leaseFence : Nat
  version : Nat
deriving DecidableEq

structure Eligible (s : State) (now : Nat) : Prop where
  active : s.leaseActive = true
  expired : s.expires < now
  live : s.attemptLive = true
  isOpen : s.sessionOpen = true
  quiet : s.pendingRequest = false
  fenceRoom : max s.taskFence s.leaseFence < maxCounter
  versionRoom : s.version < maxCounter

def eligibleBool (s : State) (now : Nat) : Bool :=
  s.leaseActive && decide (s.expires < now) && s.attemptLive && s.sessionOpen && (s.pendingRequest == false) &&
    decide (max s.taskFence s.leaseFence < maxCounter) && decide (s.version < maxCounter)

def fenced (s : State) : State :=
  { s with
    leaseActive := false
    attemptLive := false
    sessionOpen := false
    taskFence := max s.taskFence s.leaseFence + 1
    version := s.version + 1 }

def reconcile (s : State) (now : Nat) : Option State :=
  if eligibleBool s now = true then some (fenced s) else none

-- A preview and a refusal leave the state alone.
def run (s : State) (now : Nat) (dryRun : Bool) : State :=
  if dryRun = true then s else (reconcile s now).getD s

theorem eligible_iff (s : State) (now : Nat) : eligibleBool s now = true ↔ Eligible s now := by
  constructor
  · intro h
    simp only [eligibleBool, Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq] at h
    obtain ⟨⟨⟨⟨⟨⟨a, b⟩, c⟩, d⟩, e⟩, f⟩, g⟩ := h
    exact ⟨a, b, c, d, e, f, g⟩
  · intro h
    simp only [eligibleBool, Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq]
    exact ⟨⟨⟨⟨⟨⟨h.active, h.expired⟩, h.live⟩, h.isOpen⟩, h.quiet⟩, h.fenceRoom⟩, h.versionRoom⟩

theorem repair_requires_every_guard {s next : State} {now : Nat} (done : reconcile s now = some next) :
    Eligible s now ∧ next = fenced s := by
  unfold reconcile at done
  split at done
  · rename_i h
    injection done with same
    exact ⟨(eligible_iff s now).mp h, same.symm⟩
  · cases done

theorem eligible_progresses {s : State} {now : Nat} (h : Eligible s now) : reconcile s now = some (fenced s) := by
  unfold reconcile
  rw [(eligible_iff s now).mpr h]
  rfl

theorem fence_exceeds_both {s next : State} {now : Nat} (done : reconcile s now = some next) :
    s.taskFence < next.taskFence ∧ s.leaseFence < next.taskFence ∧ next.taskFence ≤ maxCounter := by
  obtain ⟨h, same⟩ := repair_requires_every_guard done
  subst same
  have room := h.fenceRoom
  simp only [fenced]
  omega

theorem version_advances_once {s next : State} {now : Nat} (done : reconcile s now = some next) :
    next.version = s.version + 1 := by
  obtain ⟨_, same⟩ := repair_requires_every_guard done
  subst same
  rfl

theorem repair_is_not_repeated {s next : State} {now later : Nat} (done : reconcile s now = some next) :
    reconcile next later = none := by
  obtain ⟨_, same⟩ := repair_requires_every_guard done
  subst same
  have refused : eligibleBool (fenced s) later = false := by
    simp [eligibleBool, fenced]
  unfold reconcile
  rw [refused]
  rfl

theorem preview_preserves (s : State) (now : Nat) : run s now true = s := rfl

theorem refusal_preserves (s : State) (now : Nat) (refused : reconcile s now = none) : run s now false = s := by
  unfold run
  rw [refused]
  rfl

theorem expiry_is_strict (s : State) : reconcile s s.expires = none := by
  have refused : eligibleBool s s.expires = false := by
    simp [eligibleBool]
  unfold reconcile
  rw [refused]
  rfl

theorem pending_request_refused (s : State) (now : Nat) (pending : s.pendingRequest = true) :
    reconcile s now = none := by
  have refused : eligibleBool s now = false := by
    simp [eligibleBool, pending]
  unfold reconcile
  rw [refused]
  rfl

example : reconcile ⟨true, 150, true, true, false, 3, 4, 1⟩ 200 = some ⟨false, 150, false, false, false, 5, 4, 2⟩ := by decide

example : reconcile ⟨true, 150, true, true, false, 3, 4, 1⟩ 150 = none := by decide

end TaskReconcile
