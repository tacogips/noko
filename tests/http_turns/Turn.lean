/-
  HTTP provider turns: one send, one publication, absorbing failure.

  The model states the invariant of docs/migration/noko-http-turns.md over an
  independent state machine. `step` follows the production decision core of
  vendor/miko/httpturn/settle.odin (settle_step) as the host drives it. The
  state carries only what the invariant needs. A trace is a list of inputs with
  the latest first. Every theorem is proved with no `sorry`, no new axiom and no
  `native_decide`. Finite statements quantify over explicit lists, and the
  lemmas `mem_allSt` and `mem_allInput` connect those lists to every reachable
  state and input. Parsing, TLS, memory and I/O are not modeled and need native
  evidence (tests/http_turns/check.py and the Odin tests).

  tests/http_turns/Turn.qnt restates the same machine, and replay compares it
  with the production decisions.
-/
namespace HttpTurnProof

inductive St where
  | idle
  | sent
  | body (terminal : Bool)
  | success
  | failed (unknown sent : Bool)
  deriving DecidableEq, Repr

inductive Input where
  | admit
  | head
  | badStatus
  | delta
  | terminal
  | eof
  | fail (wrote : Bool)
  | stop (wrote : Bool)
  deriving DecidableEq, Repr

-- Settled states absorb every later input.
def isFinal : St → Bool
  | .success => true
  | .failed _ _ => true
  | _ => false

def step (s : St) (i : Input) : St :=
  match s with
  | .success => .success
  | .failed u d => .failed u d
  | .idle =>
    match i with
    | .admit => .sent
    | _ => .failed false false
  | .sent =>
    match i with
    | .head => .body false
    | .badStatus => .failed false true
    | .fail w => .failed w true
    | .stop w => .failed w true
    | _ => .failed true true
  | .body ev =>
    match i with
    | .delta => if ev then .failed true true else .body false
    | .terminal => if ev then .failed true true else .body true
    | .eof => if ev then .success else .failed true true
    | _ => .failed true true

-- Counts of observable effects, as functions of the state.
def sends : St → Nat
  | .idle => 0
  | .failed _ d => if d then 1 else 0
  | _ => 1

def published : St → Nat
  | .success => 1
  | _ => 0

def unknownOutcome : St → Bool
  | .failed u _ => u
  | _ => false

def run : List Input → St
  | [] => .idle
  | i :: tr => step (run tr) i

def allSt : List St :=
  [.idle, .sent, .body false, .body true, .success, .failed false false, .failed false true, .failed true false,
   .failed true true]

def allInput : List Input :=
  [.admit, .head, .badStatus, .delta, .terminal, .eof, .fail false, .fail true, .stop false, .stop true]

theorem mem_allSt (s : St) : s ∈ allSt := by
  cases s with
  | idle => decide
  | sent => decide
  | body b => cases b <;> decide
  | success => decide
  | failed u d => cases u <;> cases d <;> decide

theorem mem_allInput (i : Input) : i ∈ allInput := by
  cases i with
  | admit => decide
  | head => decide
  | badStatus => decide
  | delta => decide
  | terminal => decide
  | eof => decide
  | fail w => cases w <;> decide
  | stop w => cases w <;> decide

theorem step_closed : ∀ s ∈ allSt, ∀ i ∈ allInput, step s i ∈ allSt := by decide

theorem run_mem (tr : List Input) : run tr ∈ allSt := by
  induction tr with
  | nil => decide
  | cons i tr ih => exact step_closed (run tr) ih i (mem_allInput i)

-- A finite fact about every state and input is a fact about every trace.
theorem step_all (P : St → Input → Prop)
    (h : ∀ s ∈ allSt, ∀ i ∈ allInput, P s i) (s : St) (i : Input) (hs : s ∈ allSt) : P s i :=
  h s hs i (mem_allInput i)

/- Single spend and no second send -/

theorem sends_le_one (s : St) : sends s ≤ 1 := by
  have : ∀ s ∈ allSt, sends s ≤ 1 := by decide
  exact this s (mem_allSt s)

theorem send_count_le_one (tr : List Input) : sends (run tr) ≤ 1 :=
  sends_le_one (run tr)

-- After the first send, no input can add another one.
theorem no_second_send : ∀ s ∈ allSt, ∀ i ∈ allInput, s ≠ .idle → sends (step s i) = sends s := by decide

-- A turn that never admitted cannot have sent, whatever else happens.
theorem denied_never_sends : ∀ i ∈ allInput, i ≠ .admit → sends (step .idle i) = 0 := by decide

/- Success needs every prerequisite -/

-- Only a clean end of response after exactly one terminal, following an accepted
-- head, can reach success.
theorem success_prerequisites : ∀ s ∈ allSt, ∀ i ∈ allInput, step s i = .success → s ≠ .success →
    s = .body true ∧ i = .eof := by
  decide

theorem success_reached_from_evidence (tr : List Input) (i : Input) (h : run (i :: tr) = .success)
    (hn : run tr ≠ .success) : run tr = .body true ∧ i = .eof := by
  have key := success_prerequisites (run tr) (run_mem tr) i (mem_allInput i)
  exact key h hn

theorem body_needs_head : ∀ s ∈ allSt, ∀ i ∈ allInput, step s i = .body false → s = .sent ∨ s = .body false := by decide

theorem success_sent_once (tr : List Input) (h : run tr = .success) : sends (run tr) = 1 := by
  simp [h, sends]

theorem publication_at_most_one (tr : List Input) : published (run tr) ≤ 1 := by
  have : ∀ s ∈ allSt, published s ≤ 1 := by decide
  exact this _ (run_mem tr)

theorem published_only_on_success (tr : List Input) (h : published (run tr) = 1) : run tr = .success := by
  have : ∀ s ∈ allSt, published s = 1 → s = .success := by decide
  exact this _ (run_mem tr) h

/- Failure and uncertainty persist -/

theorem final_absorbs : ∀ s ∈ allSt, ∀ i ∈ allInput, isFinal s = true → step s i = s := by decide

theorem failure_persists (u d : Bool) (tr : List Input) (i : Input) :
    run tr = .failed u d → run (i :: tr) = .failed u d := by
  intro h
  simp [run, h, step]

theorem unknown_persists : ∀ s ∈ allSt, ∀ i ∈ allInput, unknownOutcome s = true → unknownOutcome (step s i) = true := by
  decide

-- Once the head was accepted, every way out except a clean success is uncertain.
theorem body_failure_is_unknown : ∀ b ∈ [false, true], ∀ i ∈ allInput, isFinal (step (.body b) i) = true →
    step (.body b) i = .success ∨ unknownOutcome (step (.body b) i) = true := by
  decide

-- A refusal the provider answered is known, never uncertain, and the send count stays one.
theorem bad_status_is_known (tr : List Input) (h : run tr = .sent) :
    unknownOutcome (step (run tr) .badStatus) = false := by
  simp [h, step, unknownOutcome]

/- Reachable witnesses -/

theorem witness_success : run [.eof, .terminal, .delta, .head, .admit] = .success := by decide
theorem witness_denied : run [.stop false, .head] = .failed false false := by decide
theorem witness_post_write_failure : run [.fail true, .admit] = .failed true true := by decide
theorem witness_known_refusal : run [.badStatus, .admit] = .failed false true := by decide
theorem witness_partial_stream : run [.eof, .delta, .head, .admit] = .failed true true := by decide
theorem witness_duplicate_terminal : run [.eof, .terminal, .terminal, .head, .admit] = .failed true true := by decide
theorem witness_late_content : run [.delta, .terminal, .head, .admit] = .failed true true := by decide
theorem witness_second_admit : run [.admit, .admit] = .failed true true := by decide

/- Clock: expiry includes equality, and the checked widths fit -/

def expired (now deadline : Nat) : Bool := decide (deadline ≤ now)

theorem expired_at_equality (d : Nat) : expired d d = true := by
  unfold expired
  exact decide_eq_true (Nat.le_refl d)

theorem live_before_deadline (now d : Nat) (h : now < d) : expired now d = false := by
  unfold expired
  exact decide_eq_false (by omega)

theorem expired_is_monotone (a b d : Nat) (hab : a ≤ b) (h : expired a d = true) : expired b d = true := by
  unfold expired at *
  have h1 : d ≤ a := of_decide_eq_true h
  exact decide_eq_true (by omega)

-- The longest budget in milliseconds fits a signed 64 bit nanosecond count.
theorem max_budget_fits_i64 : 86399000 * 1000000 < 2 ^ 63 := by decide

-- A response cap of 64 MiB and the 16 MiB line cap fit every counter the host uses.
theorem caps_fit_u32 : 64 * 1024 * 1024 < 2 ^ 32 := by decide

/- Settlement rewrite of the adapter reason -/

inductive Reason where
  | none | transport | internal | driverCancelled | protocol
  | timedOut | permissionDenied | cancelled | toolStop | outputExceeded | sinkClosed | refused
  deriving DecidableEq, Repr

inductive Latch where
  | none | status | receiver | cancel | expired | connect | head | idle | revoked | other
  deriving DecidableEq, Repr

def teardown : Reason → Bool
  | .transport => true
  | .internal => true
  | .driverCancelled => true
  | .protocol => true
  | _ => false

def phaseTimeout : Latch → Bool
  | .connect => true
  | .head => true
  | .idle => true
  | _ => false

def settleReason (r : Reason) (l : Latch) : Reason :=
  if teardown r then
    (if phaseTimeout l then .timedOut else if l = .revoked then .permissionDenied else r)
  else r

def allReasons : List Reason :=
  [.none, .transport, .internal, .driverCancelled, .protocol, .timedOut, .permissionDenied, .cancelled, .toolStop,
   .outputExceeded, .sinkClosed, .refused]

def allLatches : List Latch :=
  [.none, .status, .receiver, .cancel, .expired, .connect, .head, .idle, .revoked, .other]

-- Only a phase or idle timeout, or a revocation, that came first can rewrite a teardown reason.
theorem settle_rewrites_only_teardown_causes : ∀ r ∈ allReasons, ∀ l ∈ allLatches,
    settleReason r l ≠ r → teardown r = true ∧ (phaseTimeout l = true ∨ l = .revoked) := by decide

-- A phase timeout is reported as a timeout, a revocation as a policy refusal.
theorem settle_targets : ∀ r ∈ allReasons, ∀ l ∈ allLatches, settleReason r l ≠ r →
    (phaseTimeout l = true → settleReason r l = .timedOut) ∧ (l = .revoked → settleReason r l = .permissionDenied) := by
  decide

-- Reasons with their own meaning are never overridden, whatever came first.
theorem settle_keeps_meaning : ∀ l ∈ allLatches,
    settleReason .none l = .none ∧ settleReason .cancelled l = .cancelled ∧ settleReason .timedOut l = .timedOut ∧
    settleReason .toolStop l = .toolStop ∧ settleReason .outputExceeded l = .outputExceeded ∧
    settleReason .sinkClosed l = .sinkClosed ∧ settleReason .refused l = .refused ∧
    settleReason .permissionDenied l = .permissionDenied := by decide

-- A status, receiver, cancel, expiry or other fault that came first is never replaced.
theorem first_fault_wins : ∀ r ∈ allReasons, ∀ l ∈ [Latch.none, .status, .receiver, .cancel, .expired, .other],
    settleReason r l = r := by decide

end HttpTurnProof

namespace TypedDecisionProof

-- Identities stand for exact bounded values, including all destination bytes.
-- Content commitment equality is an input to this model.
structure Binding where
  engine : Nat
  service : Nat
  revision : Nat
  model : Nat
  family : Nat
  operation : Nat
  mode : Nat
  base : Nat
  target : Nat
  workspace : Nat
  generation : Nat
  owner : Nat
  attempt : Nat
  serial : Nat
  expiry : Nat
  clock : Nat
  control : Nat
  digest : Nat
  size : Nat
  limits : Nat
  deriving DecidableEq

def sameBinding (a b : Binding) : Prop :=
  a.engine = b.engine ∧ a.service = b.service ∧ a.revision = b.revision ∧
  a.model = b.model ∧ a.family = b.family ∧ a.operation = b.operation ∧
  a.mode = b.mode ∧ a.base = b.base ∧ a.target = b.target ∧
  a.workspace = b.workspace ∧ a.generation = b.generation ∧ a.owner = b.owner ∧
  a.attempt = b.attempt ∧ a.serial = b.serial ∧ a.expiry = b.expiry ∧
  a.clock = b.clock ∧ a.control = b.control ∧ a.digest = b.digest ∧
  a.size = b.size ∧ a.limits = b.limits

theorem sameBinding_equal {a b : Binding} (h : sameBinding a b) : a = b := by
  rcases h with ⟨_, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _⟩
  cases a
  cases b
  simp_all

inductive Phase where
  | fresh | held | running | stopping | done
  deriving DecidableEq

structure Facts where
  matching : Bool
  returned : Bool
  completed : Bool
  clean : Bool
  answer : Bool
  usage : Bool
  live : Bool
  fault : Bool

def accepted (f : Facts) : Prop :=
  f.matching = true ∧ f.returned = true ∧ f.completed = true ∧
  f.clean = true ∧ f.answer = true ∧ f.usage = true ∧ f.live = true ∧ f.fault = false

structure State where
  phase : Phase
  reserved : Nat
  dispatched : Nat
  sent : Nat
  receipts : Nat
  matched : Bool
  evidence : Option Facts

inductive Input where
  | reserve (policy launcher workspace : Binding) (sizeExact otherGuards : Bool)
  | dispatch (matching live : Bool)
  | send (matching live : Bool)
  | stop (matching : Bool)
  | finish (facts : Facts)

def initial : State := ⟨.fresh, 0, 0, 0, 0, false, none⟩

def stop (s : State) (matching : Bool) : State :=
  if matching && (s.phase == .held || s.phase == .running) then
    {s with phase := .stopping}
  else s

def finish (s : State) (f : Facts) : State :=
  let commit := s.phase == .running && s.sent == 1 &&
    f.returned && f.completed && f.clean && f.answer && f.usage && f.live && !f.fault
  let evidence := if commit then some f else none
  if f.matching && (s.phase == .running || s.phase == .stopping) &&
     (s.dispatched == 0 || f.returned) then
    {s with phase := .done, receipts := s.receipts + 1, evidence := evidence}
  else s

def step (binding : Binding) (s : State) (input : Input) : State :=
  match input with
  | .reserve p l w sizeExact guards =>
    if s.phase == .fresh && p == binding && l == binding && w == binding && sizeExact && guards
      then {s with phase := .held, reserved := s.reserved + 1, matched := true}
      else s
  | .dispatch matching live =>
    if matching && live && s.phase == .held
      then {s with phase := .running, dispatched := s.dispatched + 1}
      else if !live then stop s matching else s
  | .send matching live =>
    if matching && live && s.phase == .running && s.sent == 0
      then {s with sent := s.sent + 1}
      else if !live then stop s matching else s
  | .stop matching => stop s matching
  | .finish facts => finish s facts

def Safe (s : State) : Prop :=
  s.sent ≤ s.dispatched ∧ s.dispatched ≤ s.reserved ∧ s.reserved ≤ 1 ∧
  s.receipts ≤ 1 ∧
  (s.phase = .fresh → s.reserved = 0) ∧
  (s.phase = .held → s.reserved = 1 ∧ s.dispatched = 0) ∧
  (s.phase = .running → s.dispatched = 1) ∧
  (s.phase ≠ .done → s.receipts = 0) ∧
  (s.reserved = 1 → s.matched = true) ∧
  ∀ f, s.evidence = some f →
    s.phase = .done ∧ s.reserved = 1 ∧ s.dispatched = 1 ∧ s.sent = 1 ∧
    s.receipts = 1 ∧ s.matched = true ∧ accepted f

theorem terminal_absorbs (b : Binding) (s : State) (i : Input) (h : s.phase = .done) :
    step b s i = s := by
  cases i <;> simp [step, stop, finish, h]

theorem unequal_leaves_fresh (b p l w : Binding) (s : State) (e g : Bool)
    (h : ¬ (sameBinding p b ∧ sameBinding l b ∧ sameBinding w b)) :
    step b s (.reserve p l w e g) = s := by
  simp only [step]
  split
  · rename_i guard
    simp only [Bool.and_eq_true, beq_iff_eq] at guard
    obtain ⟨⟨⟨⟨⟨_, hp⟩, hl⟩, hw⟩, _⟩, _⟩ := guard
    subst p
    subst l
    subst w
    exact False.elim (h (by simp [sameBinding]))
  · rfl

theorem stopped_cannot_publish (s : State) (f : Facts) (h : s.phase = .stopping)
    (noOld : s.evidence = none) : (finish s f).evidence = none := by
  simp only [finish, h]
  split <;> simp_all

theorem safe_initial : Safe initial := by simp [Safe, initial]

theorem safe_step (b : Binding) (s : State) (i : Input) (h : Safe s) :
    Safe (step b s i) := by
  obtain ⟨hSD, hDR, hR, hReceipt, hFresh, hHeld, hRunning, hNotDone, hMatched, hEvidence⟩ := h
  have noEvidence : s.phase ≠ .done → s.evidence = none := by
    intro live
    cases e : s.evidence with
    | none => rfl
    | some f => exact False.elim (live (hEvidence f e).1)
  have hStop (m : Bool) : Safe (stop s m) := by
    unfold stop
    split
    · rename_i guard
      have n : s.phase ≠ .done := by
        intro eq
        simp [eq] at guard
      simpa [Safe, hSD, hDR, hR, hNotDone n, noEvidence n] using hMatched
    · exact ⟨hSD, hDR, hR, hReceipt, hFresh, hHeld, hRunning, hNotDone, hMatched, hEvidence⟩
  have same : Safe s := ⟨hSD, hDR, hR, hReceipt, hFresh, hHeld, hRunning, hNotDone, hMatched, hEvidence⟩
  cases i with
  | reserve p l w sizeExact guards =>
    simp only [step]
    split
    · rename_i guard
      simp only [Bool.and_eq_true, beq_iff_eq] at guard
      have phase := guard.1.1.1.1.1
      have n : s.phase ≠ .done := by simp [phase]
      have rz := hFresh phase
      simp [Safe, hSD, hNotDone n, noEvidence n, rz]
      omega
    · exact same
  | dispatch matching live =>
    simp only [step]
    split
    · rename_i guard
      simp only [Bool.and_eq_true, beq_iff_eq] at guard
      have phase := guard.2
      have n : s.phase ≠ .done := by simp [phase]
      obtain ⟨r, d⟩ := hHeld phase
      simp [Safe, hNotDone n, hMatched, noEvidence n, r, d]
      omega
    · split
      · exact hStop matching
      · exact same
  | send matching live =>
    simp only [step]
    split
    · rename_i guard
      simp only [Bool.and_eq_true, beq_iff_eq] at guard
      have phase := guard.1.2
      have n : s.phase ≠ .done := by simp [phase]
      have d := hRunning phase
      have hr : 1 ≤ s.reserved := by omega
      exact (by simpa [Safe, hR, hNotDone n, noEvidence n, phase, guard.2, d] using And.intro hr hMatched)
    · split
      · exact hStop matching
      · exact same
  | stop matching => exact hStop matching
  | finish f =>
    simp only [step, finish]
    split
    · rename_i guard
      have n : s.phase ≠ .done := by
        intro eq
        simp [eq] at guard
      have m : f.matching = true := by simp_all only [Bool.and_eq_true]
      simp [Safe, hSD, hDR, hR, hNotDone n]
      refine ⟨hMatched, ?_⟩
      intro facts phase sent ret complete clean answer usage live fault equal
      subst facts
      have hd := hRunning phase
      have hr : s.reserved = 1 := by omega
      exact ⟨hr, hd, sent, hMatched hr, m, ret, complete, clean, answer, usage, live, fault⟩
    · exact same

def run (b : Binding) : List Input → State
  | [] => initial
  | i :: rest => step b (run b rest) i

theorem trace_safe (b : Binding) (inputs : List Input) : Safe (run b inputs) := by
  induction inputs with
  | nil => exact safe_initial
  | cons i rest ih => exact safe_step b (run b rest) i ih

theorem safe_remaining (start now expiry : Nat)
    (hstart : start ≤ now) (hlive : now < expiry) :
    0 < expiry - now ∧ expiry - now ≤ expiry - start := by omega

theorem scalar_interval (count first last : Nat)
    (hfirst : first ≤ last) (hlast : last ≤ count) :
    first ≤ count ∧ last - first ≤ count ∧ first + (last - first) = last := by omega

end TypedDecisionProof
