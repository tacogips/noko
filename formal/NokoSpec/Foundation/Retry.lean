/-! Exact integer retry delays and stop-reason precedence. -/
namespace NokoSpec.Foundation.Retry

def maxDurationMs : Nat := 2^62

def satAdd (a b : Nat) : Nat := min maxDurationMs (a + b)
def satMulPow2 (base exp : Nat) : Nat := min maxDurationMs (base * 2^exp)
def capDelay (maxDelay : Option Nat) (d : Nat) : Nat :=
  min maxDurationMs (match maxDelay with | none => d | some cap => min cap d)

inductive Jitter where
  | none | deterministic (fractionBps : Nat) | uniform (factorBps : Nat)
  deriving Repr, DecidableEq

structure Policy where
  maxAttempts : Nat
  baseMs : Nat
  maxDelayMs : Option Nat
  maxElapsedMs : Option Nat
  maxExponent : Nat
  deriving Repr, DecidableEq

def attempts (p : Policy) : Nat := max 1 p.maxAttempts

def backoff (j : Jitter) (p : Policy) (attempt : Nat) : Nat :=
  let exponent := if p.maxExponent == 0 then attempt else min attempt p.maxExponent
  let d := capDelay p.maxDelayMs (satMulPow2 p.baseMs exponent)
  let adjusted := match j with
    | .none => d
    | .deterministic fraction => d + d * fraction * ((attempt + 1) % 3) / 20000
    | .uniform factor => d * factor / 10000
  capDelay p.maxDelayMs adjusted

def retryAfterDelay (p : Policy) (ra : Nat) : Nat := capDelay p.maxDelayMs ra

inductive StopReason where
  | notStarted | nonRetryable | retryDisabled | retryExhausted
  | methodNotRetryable | canceled | succeeded
  deriving Repr, DecidableEq

structure Verdict where
  retryable : Bool
  retryAfterMs : Option Nat
  deriving Repr, DecidableEq

def next (j : Jitter) (p : Policy) (attempt : Nat) (idempotent : Bool)
    (v : Verdict) (elapsedMs : Nat) : Nat × StopReason :=
  if !v.retryable then (0, .nonRetryable)
  else if !idempotent then (0, .methodNotRetryable)
  else if attempts p == 1 then (0, .retryDisabled)
  else if attempt + 1 >= attempts p then (0, .retryExhausted)
  else if (p.maxElapsedMs.any fun e => e > 0 && elapsedMs >= e) then (0, .retryExhausted)
  else match v.retryAfterMs with
    | some ra =>
      let d := retryAfterDelay p ra
      if (p.maxElapsedMs.any fun e => e > 0 && elapsedMs + d > e) then
        (0, .retryExhausted)
      else (d, .succeeded)
    | none => (backoff j p attempt, .succeeded)

structure Step where
  succeeded : Bool
  verdict : Verdict
  elapsedAfterMs : Nat
  canceledBeforeSleep : Bool
  deriving Repr, DecidableEq

structure Stats where
  requestAttempts : Nat
  retryAttempts : Nat
  stop : StopReason
  backoffTotalMs : Nat
  sleeps : List Nat
  deriving Repr, DecidableEq

/-- Fuel counts remaining requests; the script is total at every index. -/
def runLoop (j : Jitter) (p : Policy) (idempotent : Bool) (script : Nat → Step) : Nat → Nat → Stats
  | 0, _ => ⟨0, 0, .retryExhausted, 0, []⟩
  | fuel + 1, attempt =>
    let step := script attempt
    if step.succeeded then ⟨1, 0, .succeeded, 0, []⟩
    else
      let decision := next j p attempt idempotent step.verdict step.elapsedAfterMs
      if decision.2 != .succeeded then ⟨1, 0, decision.2, 0, []⟩
      else if step.canceledBeforeSleep then ⟨1, 0, .canceled, 0, [decision.1]⟩
      else
        let rest := runLoop j p idempotent script fuel (attempt + 1)
        if rest.requestAttempts == 0 then ⟨1, 0, rest.stop, 0, []⟩
        else ⟨rest.requestAttempts + 1, rest.requestAttempts, rest.stop,
          satAdd decision.1 rest.backoffTotalMs, decision.1 :: rest.sleeps⟩

def run (j : Jitter) (p : Policy) (idempotent preCanceled : Bool) (script : Nat → Step) : Stats :=
  if preCanceled then ⟨0, 0, .notStarted, 0, []⟩
  else runLoop j p idempotent script (attempts p) 0

theorem runLoop_bounds (j : Jitter) (p : Policy) (idempotent : Bool)
    (script : Nat → Step) (fuel attempt : Nat) :
    (runLoop j p idempotent script fuel attempt).requestAttempts ≤ fuel ∧
    ((runLoop j p idempotent script fuel attempt).requestAttempts > 0 →
      (runLoop j p idempotent script fuel attempt).retryAttempts <
        (runLoop j p idempotent script fuel attempt).requestAttempts) := by
  induction fuel generalizing attempt with
  | zero => simp [runLoop]
  | succ fuel ih =>
    simp only [runLoop]
    split <;> try simp_all <;> try omega
    split <;> try simp_all <;> try omega
    split <;> try simp_all <;> try omega
    split <;> try simp_all <;> omega

theorem run_attempts_le_max (j : Jitter) (p : Policy) (idempotent preCanceled : Bool)
    (script : Nat → Step) : (run j p idempotent preCanceled script).requestAttempts ≤ attempts p := by
  cases preCanceled <;> simp [run, (runLoop_bounds j p idempotent script (attempts p) 0).1]

theorem run_retries_lt_attempts (j : Jitter) (p : Policy) (idempotent preCanceled : Bool)
    (script : Nat → Step) (h : (run j p idempotent preCanceled script).requestAttempts > 0) :
    (run j p idempotent preCanceled script).retryAttempts < (run j p idempotent preCanceled script).requestAttempts := by
  cases preCanceled <;> simp_all [run, (runLoop_bounds j p idempotent script (attempts p) 0).2]

theorem run_preCanceled_zero (j : Jitter) (p : Policy) (idempotent : Bool) (script : Nat → Step) :
    (run j p idempotent true script).requestAttempts = 0 ∧ (run j p idempotent true script).stop = .notStarted := by
  simp [run]

theorem backoff_le_maxDurationMs (j : Jitter) (p : Policy) (attempt : Nat) :
    backoff j p attempt ≤ maxDurationMs := by
  simp only [backoff, capDelay]
  exact Nat.min_le_left _ _

theorem backoff_le_maxDelay (j : Jitter) (p : Policy) (attempt cap ra : Nat)
    (h : p.maxDelayMs = some cap) :
    backoff j p attempt ≤ cap ∧ retryAfterDelay p ra ≤ cap := by
  constructor
  · simp only [backoff, capDelay, h]
    exact Nat.le_trans (Nat.min_le_right _ _) (Nat.min_le_left _ _)
  · simp only [retryAfterDelay, capDelay, h]
    exact Nat.le_trans (Nat.min_le_right _ _) (Nat.min_le_left _ _)

theorem next_nonRetryable (j : Jitter) (p : Policy) (attempt : Nat)
    (idempotent : Bool) (v : Verdict) (elapsedMs : Nat) (h : v.retryable = false) :
    (next j p attempt idempotent v elapsedMs).2 = .nonRetryable := by
  simp [next, h]

theorem run_non_idempotent_at_most_one (j : Jitter) (p : Policy) (script : Nat → Step) :
    (run j p false false script).requestAttempts = 1 ∧
    (run j p false false script).retryAttempts = 0 ∧
    ((script 0).succeeded = false → (script 0).verdict.retryable = true →
      (run j p false false script).stop = .methodNotRetryable) := by
  have hp : attempts p > 0 := by
    have := Nat.le_max_left 1 p.maxAttempts
    simp only [attempts]; omega
  cases h : attempts p with
  | zero => simp [h] at hp
  | succ n =>
    simp only [run, Bool.false_eq_true, ↓reduceIte, h, runLoop]
    cases hs : (script 0).succeeded <;> cases hv : (script 0).verdict.retryable <;>
      simp [next, hv]

theorem next_retryAfter_exceeds_elapsed (j : Jitter) (p : Policy) (attempt elapsedMs maxE ra : Nat)
    (v : Verdict) (hr : v.retryable = true) (ha : attempts p > 1)
    (he : p.maxElapsedMs = some maxE) (hp : maxE > 0)
    (hv : v.retryAfterMs = some ra) (hx : elapsedMs + retryAfterDelay p ra > maxE) :
    (next j p attempt true v elapsedMs).2 = .retryExhausted := by
  simp only [next, hr, Bool.not_true, Bool.false_eq_true, ↓reduceIte]
  have hn : (attempts p == 1) = false := by simp; omega
  simp only [hn, Bool.false_eq_true, ↓reduceIte]
  split <;> simp_all

#guard (run .none ⟨3, 100, none, none, 0⟩ false false (fun _ => ⟨false, ⟨true, none⟩, 0, false⟩)).requestAttempts == 1
#guard (run .none ⟨3, 100, none, none, 0⟩ true true (fun _ => ⟨false, ⟨true, none⟩, 0, false⟩)).stop == .notStarted

#guard (next .none ⟨3, 100, none, some 10, 0⟩ 0 true ⟨false, some 20⟩ 0).2 == .nonRetryable
#guard (next .none ⟨3, 100, none, some 10, 0⟩ 0 true ⟨true, some 20⟩ 0).2 == .retryExhausted
#guard backoff .none ⟨3, 100, some 0, none, 0⟩ 0 == 0

#guard (run .none ⟨3, 100, none, none, 0⟩ true false
  (fun n => ⟨n > 0, ⟨true, none⟩, 0, false⟩)).sleeps == [100]
#guard (run .none ⟨3, 100, none, none, 0⟩ true false
  (fun _ => ⟨false, ⟨true, none⟩, 0, true⟩)).stop == .canceled
#guard (run .none ⟨3, 100, none, none, 0⟩ true false
  (fun _ => ⟨false, ⟨true, none⟩, 0, true⟩)).backoffTotalMs == 0

end NokoSpec.Foundation.Retry
