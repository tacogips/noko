/-!
Seal decision of local task handover packets. This covers decision logic only.
It says nothing about storage, clocks, processes or the run journal.
-/

namespace TaskHandover

structure Fence where
  root : Nat
  run : Nat
  generation : Nat
  attempt : Nat
  receipt : Nat
  deriving DecidableEq

/-- phase 1 is bound, 2 is requested and 3 is sealed. -/
structure Task where
  phase : Nat
  current : Bool
  fence : Fence
  packets : Nat

def sealStep (s : Task) (live : Fence) (liveOk requestMatches : Bool) : Option Task :=
  if s.phase = 2 ∧ s.current = true ∧ requestMatches = true ∧ s.fence = live ∧ liveOk = true then
    some { s with phase := 3, packets := s.packets + 1 }
  else
    none

def settle (s : Task) (live : Fence) (liveOk requestMatches : Bool) : Task :=
  (sealStep s live liveOk requestMatches).getD s

theorem seal_sound {s t : Task} {live : Fence} {liveOk requestMatches : Bool}
    (h : sealStep s live liveOk requestMatches = some t) :
    s.phase = 2 ∧ s.current = true ∧ requestMatches = true ∧ s.fence = live ∧ liveOk = true ∧
      t.packets = s.packets + 1 ∧ t.phase = 3 := by
  unfold sealStep at h
  split at h
  · rename_i guard
    injection h with h
    subst h
    exact ⟨guard.1, guard.2.1, guard.2.2.1, guard.2.2.2.1, guard.2.2.2.2, rfl, rfl⟩
  · cases h

theorem twice_adds_one_packet {s t : Task} {live : Fence} {liveOk requestMatches : Bool}
    (h : sealStep s live liveOk requestMatches = some t) :
    (settle (settle s live liveOk requestMatches) live liveOk requestMatches).packets = s.packets + 1 := by
  obtain ⟨_, _, _, _, _, counted, sealedPhase⟩ := seal_sound h
  have first : settle s live liveOk requestMatches = t := by simp [settle, h]
  have refused : sealStep t live liveOk requestMatches = none := by simp [sealStep, sealedPhase]
  rw [first]
  simp [settle, refused, counted]

theorem stale_fence_is_refused {s : Task} {live : Fence} {liveOk requestMatches : Bool}
    (stale : s.fence ≠ live) : sealStep s live liveOk requestMatches = none := by
  simp [sealStep, stale]

def witness : Fence := ⟨1, 2, 3, 4, 5⟩

theorem a_seal_succeeds : (sealStep ⟨2, true, witness, 0⟩ witness true true).isSome = true := by
  decide

theorem a_stale_attempt_fails :
    (sealStep ⟨2, true, witness, 0⟩ ⟨1, 2, 3, 9, 5⟩ true true).isSome = false := by
  decide

end TaskHandover
