-- Restart and clock decisions of docs/migration/noko-progress-restart-cuts.md.
-- `consume` mirrors runhost.consume_start with the deadline observation made
-- explicit for wall and elapsed time. `issue` states the conditions under which
-- the host holds a right. The theorem assumes truthful durability and join
-- inputs. It does not prove IO.

namespace Restart

structure Right where
  present : Bool
  spent : Bool

structure Issue where
  claimApplied : Bool
  dispatchCarried : Bool
  appendDefinite : Bool
  chainAccepted : Bool
  receipt : Bool

structure Obs where
  keyMatches : Bool
  ownerOk : Bool
  authority : Bool
  cancelled : Bool
  clockOk : Bool
  terminal : Bool
  wall : Nat
  elapsed : Nat
  duration : Nat

def issue (i : Issue) : Right :=
  { present := i.claimApplied && i.dispatchCarried && i.appendDefinite && i.chainAccepted && i.receipt,
    spent := false }

-- Reopen rebuilds state from storage. No right survives it.
def reopen (_ : Right) : Right := { present := false, spent := false }

def inTime (o : Obs) : Bool :=
  decide (o.wall < o.duration) && decide (o.elapsed < o.duration)

def canConsume (r : Right) (o : Obs) : Bool :=
  r.present && !r.spent && o.keyMatches && o.ownerOk && o.authority && !o.cancelled &&
  o.clockOk && inTime o && !o.terminal

def consume (r : Right) (o : Obs) : Right × Bool :=
  if canConsume r o then ({ r with spent := true }, true) else (r, false)

theorem reopen_clears_the_right (r : Right) (o : Obs) : (consume (reopen r) o).2 = false := by
  simp [consume, canConsume, reopen]

theorem dispatch_alone_grants_nothing (i : Issue) (h : i.claimApplied = false) :
    (issue i).present = false := by
  simp [issue, h]

theorem missing_receipt_grants_nothing (i : Issue) (h : i.receipt = false) :
    (issue i).present = false := by
  simp [issue, h]

theorem unknown_append_grants_nothing (i : Issue) (h : i.appendDefinite = false) :
    (issue i).present = false := by
  simp [issue, h]

theorem no_second_consume (r : Right) (o o' : Obs) (h : (consume r o).2 = true) :
    (consume (consume r o).1 o').2 = false := by
  cases hc : canConsume r o
  · simp [consume, hc] at h
  · have spent : (consume r o).1 = { r with spent := true } := by simp [consume, hc]
    rw [spent]
    simp [consume, canConsume]

theorem consume_is_strictly_in_time (r : Right) (o : Obs) (h : canConsume r o = true) :
    o.wall < o.duration ∧ o.elapsed < o.duration := by
  have t : inTime o = true := by
    cases hi : inTime o
    · simp [canConsume, hi] at h
    · rfl
  simpa [inTime] using t

theorem cancel_excludes_consume (r : Right) (o : Obs) (h : o.cancelled = true) :
    canConsume r o = false := by
  simp [canConsume, h]

theorem lost_or_regressed_clock_excludes_consume (r : Right) (o : Obs) (h : o.clockOk = false) :
    canConsume r o = false := by
  simp [canConsume, h]

theorem wall_equality_is_expired (r : Right) (o : Obs) (h : o.wall = o.duration) :
    canConsume r o = false := by
  have t : inTime o = false := by simp [inTime, h]
  simp [canConsume, t]

theorem elapsed_equality_is_expired (r : Right) (o : Obs) (h : o.elapsed = o.duration) :
    canConsume r o = false := by
  have t : inTime o = false := by simp [inTime, h]
  simp [canConsume, t]

theorem zero_duration_admits_nothing (r : Right) (o : Obs) (h : o.duration = 0) :
    canConsume r o = false := by
  have t : inTime o = false := by simp [inTime, h]
  simp [canConsume, t]

theorem maximum_values_keep_the_boundary :
    inTime ⟨true, true, true, false, true, false, 18446744073709551614, 0, 18446744073709551615⟩ = true ∧
    inTime ⟨true, true, true, false, true, false, 18446744073709551615, 0, 18446744073709551615⟩ = false := by
  decide

end Restart
