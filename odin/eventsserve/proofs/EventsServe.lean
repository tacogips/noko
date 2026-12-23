/-!
Decisions of `noko events emit` and `noko events serve`: duplicate receipt
suppression, the `--limit` countdown and refusal of invalid events. The model
covers the pure decisions of odin/eventsserve. File locking, sockets and
workflow execution are native obligations and are not modeled.
-/

namespace EventsServe

structure Key where
  source : Nat
  event : Nat
  rule : Nat
deriving DecidableEq

structure Emitted where
  log : List Key
  duplicate : Bool

def emit (log : List Key) (k : Key) : Emitted :=
  if k ∈ log then ⟨log, true⟩ else ⟨log ++ [k], false⟩

theorem duplicate_emit_idempotent (log : List Key) (k : Key) (h : k ∈ log) :
    (emit log k).duplicate = true ∧ (emit log k).log = log := by
  simp [emit, h]

theorem emit_repeat_preserves_log (log : List Key) (k : Key) :
    (emit (emit log k).log k).log = (emit log k).log := by
  have present : k ∈ (emit log k).log := by
    unfold emit
    split
    · assumption
    · simp
  exact (duplicate_emit_idempotent _ k present).2

structure Tracker where
  remaining : Nat
  processed : Nat
  stopped : Bool

def start (n : Nat) : Tracker := ⟨n, 0, false⟩

/-- The flag says whether the event was dispatched or suppressed. -/
def step (t : Tracker) (_dispatched : Bool) : Tracker :=
  if t.stopped then t else ⟨t.remaining - 1, t.processed + 1, t.remaining - 1 == 0⟩

def run (t : Tracker) : List Bool → Tracker
  | [] => t
  | d :: ds => run (step t d) ds

theorem limit_step_decrements_both (t : Tracker) (live : t.stopped = false)
    (positive : t.remaining > 0) (dispatched : Bool) :
    (step t dispatched).remaining + 1 = t.remaining := by
  simp [step, live]
  omega

theorem stopped_refuses (t : Tracker) (h : t.stopped = true) (d : Bool) : step t d = t := by
  simp [step, h]

theorem run_exact : ∀ (ds : List Bool) (t : Tracker), t.stopped = false → t.remaining = ds.length →
    0 < ds.length → (run t ds).remaining = 0 ∧ (run t ds).stopped = true
  | [], _, _, _, positive => absurd positive (by simp)
  | [d], t, live, exact_count, _ => by
      have one : t.remaining = 1 := by simpa using exact_count
      simp [run, step, live, one]
  | d :: e :: es, t, live, exact_count, _ => by
      have two : t.remaining = es.length + 2 := by simpa using exact_count
      have less : t.remaining - 1 = es.length + 1 := by omega
      have after : (step t d).stopped = false ∧ (step t d).remaining = (e :: es).length := by
        refine ⟨?_, ?_⟩ <;> simp [step, live, less]
      exact run_exact (e :: es) (step t d) after.1 after.2 (by simp)

theorem limit_exact_termination (n : Nat) (at_least : 1 ≤ n) (ds : List Bool)
    (count : ds.length = n) (extra : Bool) :
    (run (start n) ds).remaining = 0 ∧ (run (start n) ds).stopped = true ∧
      step (run (start n) ds) extra = run (start n) ds := by
  have done := run_exact ds (start n) rfl (by simp [start, count]) (by omega)
  exact ⟨done.1, done.2, stopped_refuses _ done.2 extra⟩

def maxBytes : Nat := 1048576

inductive Admit where
  | ok
  | malformed
  | sourceMismatch
  | emptyId
  | tooLarge
deriving DecidableEq

def admit (wellFormed : Bool) (expected source idLength size : Nat) : Admit :=
  if wellFormed = false then .malformed
  else if source ≠ expected then .sourceMismatch
  else if idLength = 0 then .emptyId
  else if maxBytes < size then .tooLarge
  else .ok

structure State where
  log : List Key
  remaining : Nat

def offer (s : State) (wellFormed : Bool) (expected source event rule idLength size : Nat) : State :=
  if admit wellFormed expected source idLength size = .ok then
    ⟨(emit s.log ⟨source, event, rule⟩).log, s.remaining - 1⟩
  else s

theorem invalid_event_no_effect (s : State) (wellFormed : Bool)
    (expected source event rule idLength size : Nat)
    (invalid : wellFormed = false ∨ source ≠ expected ∨ idLength = 0 ∨ maxBytes < size) :
    offer s wellFormed expected source event rule idLength size = s := by
  have refused : admit wellFormed expected source idLength size ≠ .ok := by
    unfold admit
    split
    · simp
    · split
      · simp
      · split
        · simp
        · split
          · simp
          · rename_i formed matched named sized
            rcases invalid with h | h | h | h
            · exact absurd h formed
            · exact absurd h matched
            · exact absurd h named
            · exact absurd h sized
  unfold offer
  simp only [refused, ite_false]

#print axioms duplicate_emit_idempotent
#print axioms emit_repeat_preserves_log
#print axioms limit_step_decrements_both
#print axioms limit_exact_termination
#print axioms invalid_event_no_effect

end EventsServe
