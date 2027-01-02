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

namespace Redispatch

inductive Phase where
  | absent | bound | issued | confirmed | published
deriving DecidableEq

structure Ticket where
  phase : Phase := .absent
  binding : Nat := 0
  creator : Option Nat := none
  right : Option Nat := none
  issued : Nat := 0
  consumed : Nat := 0
  starts : Nat := 0
  rows : Nat := 0

/-- One root-local key. Two contenders have distinct caller numbers. Missing
durability preserves no volatile right when a process is lost. -/
inductive Transition : Ticket → Ticket → Prop where
  | bind (s : Ticket) (caller binding : Nat)
      (absent : s.phase = .absent) (authorized room : Bool)
      (allowed : (authorized && room) = true) :
      Transition s { s with phase := .bound, binding, creator := some caller }
  | issue (s : Ticket) (caller binding : Nat)
      (phase : s.phase = .bound) (owner : s.creator = some caller)
      (agrees : s.binding = binding) (authorized synced : Bool)
      (allowed : (authorized && synced) = true) :
      Transition s { s with phase := .issued, right := some caller, issued := s.issued + 1 }
  | start (s : Ticket) (caller : Nat) (phase : s.phase = .issued)
      (right : s.right = some caller) :
      Transition s { s with right := none, consumed := s.consumed + 1, starts := s.starts + 1 }
  | lose (s : Ticket) :
      Transition s { s with creator := none, right := none }
  | confirm (s : Ticket) (phase : s.phase = .issued) (right : s.right = none)
      (started : s.starts = 1) :
      Transition s { s with phase := .confirmed }
  | append (s : Ticket) (phase : s.phase = .confirmed) (absent : s.rows = 0) :
      Transition s { s with rows := 1 }
  | publish (s : Ticket) (phase : s.phase = .confirmed) (present : s.rows = 1)
      (receiptSynced journalSynced : Bool) (durable : (receiptSynced && journalSynced) = true) :
      Transition s { s with phase := .published }
  | unchanged (s : Ticket) :
      Transition s s -- denial, conflict, failed append or sync with no durable transition

def Safe (s : Ticket) : Prop :=
  s.starts ≤ s.consumed ∧ s.consumed ≤ s.issued ∧ s.issued ≤ 1 ∧ s.rows ≤ 1 ∧
  ((s.phase = .absent ∨ s.phase = .bound) → s.issued = 0) ∧
  (s.right ≠ none → s.consumed = 0 ∧ s.issued = 1)

theorem transition_preserves (h : Transition s t) (inv : Safe s) : Safe t := by
  rcases inv with ⟨hs, hc, hi, hr, hp, hn⟩
  cases h with
  | bind caller binding absent authorized room allowed =>
    have hz := hp (Or.inl absent)
    have hnone : s.right = none := by
      by_cases h : s.right = none
      · exact h
      · have := (hn h).2
        omega
    have hc0 : s.consumed = 0 := by omega
    have hs0 : s.starts = 0 := by omega
    simp [Safe, hz, hc0, hs0, hr, hnone]
  | issue caller binding phase owner agrees authorized synced allowed =>
    have hz := hp (Or.inr phase)
    have hc0 : s.consumed = 0 := by omega
    have hs0 : s.starts = 0 := by omega
    simp [Safe, hz, hc0, hs0, hr]
  | start caller phase right =>
    have ⟨hz, hi1⟩ := hn (by simp [right])
    have hs0 : s.starts = 0 := by omega
    simp [Safe, hs0, hz, hi1, hr, phase]
  | lose => exact ⟨hs, hc, hi, hr, hp, by simp⟩
  | confirm phase right started =>
    exact ⟨hs, hc, hi, hr, by simp, by simp [right]⟩
  | append phase absent => exact ⟨hs, hc, hi, Nat.le_refl 1, hp, hn⟩
  | publish phase present receiptSynced journalSynced durable =>
    exact ⟨hs, hc, hi, hr, by simp, hn⟩
  | unchanged => exact ⟨hs, hc, hi, hr, hp, hn⟩

inductive History : Ticket → Prop where
  | init : History {}
  | next (past : History s) (step : Transition s t) : History t

theorem redispatch_prefix (h : History s) : Safe s := by
  induction h with
  | init => simp [Safe]
  | next _ step inv => exact transition_preserves step inv

theorem redispatch_unique_publication (h : History s) : s.rows ≤ 1 :=
  (redispatch_prefix h).2.2.2.1

theorem redispatch_binding_immutable (h : Transition s t) (retained : s.phase ≠ .absent) :
    s.binding = t.binding := by
  cases h <;> simp_all

theorem redispatch_reopen_revokes_start (s : Ticket) (caller : Nat) :
    ({ s with creator := none, right := none } : Ticket).right ≠ some caller := by simp

theorem redispatch_no_issue_on_retry (s : Ticket) (caller : Nat) :
    ({ s with creator := none, right := none } : Ticket).creator ≠ some caller := by simp

def ordinary (rows : List (Key × Bool)) : List Key :=
  (rows.filter (fun row => !row.2)).map Prod.fst

theorem redispatch_erasure (rows : List (Key × Bool)) (child incoming : Key) :
    emit (ordinary (rows ++ [(child, true)])) incoming = emit (ordinary rows) incoming := by
  simp [ordinary, List.filter_append]

#print axioms redispatch_prefix
#print axioms redispatch_unique_publication
#print axioms redispatch_binding_immutable
#print axioms redispatch_reopen_revokes_start
#print axioms redispatch_no_issue_on_retry
#print axioms redispatch_erasure

end Redispatch

end EventsServe
