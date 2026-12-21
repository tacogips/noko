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
