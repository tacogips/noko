import Oracle.Groups.Common.Fuel
import Oracle.Groups.Foundation.Codecs.Retry
import NokoSpec

namespace Oracle

theorem satMulPow2_large (a b : Nat) (ha : a ≠ 0) (hb : b ≥ 62) :
    NokoSpec.Foundation.Retry.satMulPow2 a b = NokoSpec.Foundation.Retry.maxDurationMs := by
  unfold NokoSpec.Foundation.Retry.satMulPow2 NokoSpec.Foundation.Retry.maxDurationMs
  apply Nat.min_eq_left
  have hp : 2^62 ≤ 2^b := Nat.pow_le_pow_right (by omega) hb
  have ha' : 1 ≤ a := by omega
  calc
    2^62 ≤ 2^b := hp
    _ ≤ a * 2^b := by simpa using Nat.mul_le_mul_right (2^b) ha'

def evalSatMulPow2 (a b : Nat) : Nat :=
  if a == 0 then 0
  else if b ≥ 62 then NokoSpec.Foundation.Retry.maxDurationMs
  else NokoSpec.Foundation.Retry.satMulPow2 a b

theorem evalSatMulPow2_eq (a b : Nat) :
    evalSatMulPow2 a b = NokoSpec.Foundation.Retry.satMulPow2 a b := by
  unfold evalSatMulPow2
  split
  · rename_i h
    simp only [beq_iff_eq] at h
    subst a
    simp [NokoSpec.Foundation.Retry.satMulPow2]
  · rename_i h
    simp only [beq_iff_eq] at h
    split
    · exact (satMulPow2_large a b h ‹_›).symm
    · rfl

def evalBackoff (j : NokoSpec.Foundation.Retry.Jitter)
    (p : NokoSpec.Foundation.Retry.Policy) (attempt : Nat) : Nat :=
  let exponent := if p.maxExponent == 0 then attempt else min attempt p.maxExponent
  let d := NokoSpec.Foundation.Retry.capDelay p.maxDelayMs (evalSatMulPow2 p.baseMs exponent)
  let adjusted := match j with
    | .none => d
    | .deterministic fraction => d + d * fraction * ((attempt + 1) % 3) / 20000
    | .uniform factor => d * factor / 10000
  NokoSpec.Foundation.Retry.capDelay p.maxDelayMs adjusted

theorem evalBackoff_eq (j : NokoSpec.Foundation.Retry.Jitter)
    (p : NokoSpec.Foundation.Retry.Policy) (attempt : Nat) :
    evalBackoff j p attempt = NokoSpec.Foundation.Retry.backoff j p attempt := by
  cases j <;> simp [evalBackoff, NokoSpec.Foundation.Retry.backoff, evalSatMulPow2_eq]

def evalNext (j : NokoSpec.Foundation.Retry.Jitter)
    (p : NokoSpec.Foundation.Retry.Policy) (attempt : Nat) (idempotent : Bool)
    (v : NokoSpec.Foundation.Retry.Verdict) (elapsedMs : Nat) :=
  if !v.retryable then (0, NokoSpec.Foundation.Retry.StopReason.nonRetryable)
  else if !idempotent then (0, .methodNotRetryable)
  else if NokoSpec.Foundation.Retry.attempts p == 1 then (0, .retryDisabled)
  else if attempt + 1 >= NokoSpec.Foundation.Retry.attempts p then (0, .retryExhausted)
  else if (p.maxElapsedMs.any fun e => e > 0 && elapsedMs >= e) then (0, .retryExhausted)
  else match v.retryAfterMs with
    | some ra =>
      let d := NokoSpec.Foundation.Retry.retryAfterDelay p ra
      if (p.maxElapsedMs.any fun e => e > 0 && elapsedMs + d > e) then
        (0, .retryExhausted)
      else (d, .succeeded)
    | none => (evalBackoff j p attempt, .succeeded)

theorem evalNext_eq (j : NokoSpec.Foundation.Retry.Jitter)
    (p : NokoSpec.Foundation.Retry.Policy) (attempt : Nat) (idempotent : Bool)
    (v : NokoSpec.Foundation.Retry.Verdict) (elapsedMs : Nat) :
    evalNext j p attempt idempotent v elapsedMs =
      NokoSpec.Foundation.Retry.next j p attempt idempotent v elapsedMs := by
  cases h : v.retryAfterMs <;> simp [evalNext, NokoSpec.Foundation.Retry.next, h, evalBackoff_eq]

def evalMinCandidateSec (c : NokoSpec.Foundation.Cron.Cutoff) : Int :=
  if c.subsecNanos == 0 then c.epochSec else c.epochSec + 1

theorem evalMinCandidateSec_eq (c : NokoSpec.Foundation.Cron.Cutoff) :
    evalMinCandidateSec c = NokoSpec.Foundation.Cron.minCandidateSec c := rfl

def evalMaxCandidateSec (c : NokoSpec.Foundation.Cron.Cutoff) : Int :=
  if c.subsecNanos > 0 then c.epochSec else c.epochSec - 1

theorem evalMaxCandidateSec_eq (c : NokoSpec.Foundation.Cron.Cutoff) :
    evalMaxCandidateSec c = NokoSpec.Foundation.Cron.maxCandidateSec c := rfl

-- Each recursive call consumes one unit of fuel. The decision evaluator avoids
-- constructing 2^attempt, but the loop itself still has linear recursion depth.
def evalRunLoop (j : NokoSpec.Foundation.Retry.Jitter)
    (p : NokoSpec.Foundation.Retry.Policy) (idempotent : Bool)
    (script : Nat → NokoSpec.Foundation.Retry.Step) : Nat → Nat → NokoSpec.Foundation.Retry.Stats
  | 0, _ => ⟨0, 0, .retryExhausted, 0, []⟩
  | fuel + 1, attempt =>
    let step := script attempt
    if step.succeeded then ⟨1, 0, .succeeded, 0, []⟩
    else
      let decision := evalNext j p attempt idempotent step.verdict step.elapsedAfterMs
      if decision.2 != .succeeded then ⟨1, 0, decision.2, 0, []⟩
      else if step.canceledBeforeSleep then ⟨1, 0, .canceled, 0, [decision.1]⟩
      else
        let rest := evalRunLoop j p idempotent script fuel (attempt + 1)
        if rest.requestAttempts == 0 then ⟨1, 0, rest.stop, 0, []⟩
        else ⟨rest.requestAttempts + 1, rest.requestAttempts, rest.stop,
          NokoSpec.Foundation.Retry.satAdd decision.1 rest.backoffTotalMs, decision.1 :: rest.sleeps⟩

theorem evalRunLoop_eq (j p i script fuel attempt) :
    evalRunLoop j p i script fuel attempt =
      NokoSpec.Foundation.Retry.runLoop j p i script fuel attempt := by
  induction fuel generalizing attempt with
  | zero => rfl
  | succ fuel ih => simp only [evalRunLoop, NokoSpec.Foundation.Retry.runLoop, evalNext_eq, ih]

def evalRun (j : NokoSpec.Foundation.Retry.Jitter) (p : NokoSpec.Foundation.Retry.Policy)
    (i canceled : Bool) (script : Nat → NokoSpec.Foundation.Retry.Step) : NokoSpec.Foundation.Retry.Stats :=
  if canceled then ⟨0, 0, .notStarted, 0, []⟩
  else evalRunLoop j p i script (NokoSpec.Foundation.Retry.attempts p) 0

theorem evalRun_eq (j p i canceled script) :
    evalRun j p i canceled script = NokoSpec.Foundation.Retry.run j p i canceled script := by
  simp [evalRun, NokoSpec.Foundation.Retry.run, evalRunLoop_eq]

open NokoSpec.Foundation.Retry Oracle.Groups.Foundation.Retry

theorem scriptOf_terminal (steps : List Step) (d : Step) (i : Nat)
    (hi : steps.length ≤ i) : scriptOf steps d i = d := by
  simp [scriptOf, List.getElem?_eq_none hi]

theorem runLoop_succ (j : Jitter) (p : Policy) (idem : Bool) (steps : List Step)
    (d : Step) (hd : terminalStep d = true) : ∀ n attempt,
    (steps.length - attempt) + 1 ≤ n →
    runLoop j p idem (scriptOf steps d) (n+1) attempt =
    runLoop j p idem (scriptOf steps d) n attempt := by
  intro n
  induction n with
  | zero => intro attempt h; omega
  | succ n ih =>
    intro attempt h
    by_cases ha : steps.length ≤ attempt
    · have hs := scriptOf_terminal steps d attempt ha
      conv => lhs; rw [runLoop]
      conv => rhs; rw [runLoop]
      rw [hs]
      cases hsucc : d.succeeded <;> cases hr : d.verdict.retryable <;>
        cases hc : d.canceledBeforeSleep <;>
        simp_all [terminalStep, NokoSpec.Foundation.Retry.next]
    · have hb : (steps.length - (attempt + 1)) + 1 ≤ n := by omega
      conv => lhs; rw [runLoop]
      conv => rhs; rw [runLoop]
      rw [ih (attempt + 1) hb]

theorem runLoop_saturates (j : Jitter) (p : Policy) (idem : Bool) (steps : List Step)
    (d : Step) (hd : terminalStep d = true) :
    Oracle.Fuel.Saturates (fun n a => runLoop j p idem (scriptOf steps d) n a)
      (fun a => (steps.length - a) + 1) :=
  Oracle.Fuel.saturates_of_succ (fun a n h => runLoop_succ j p idem steps d hd n a h)

def evalRunLoopFinite (j : Jitter) (p : Policy) (idem : Bool) (steps : List Step)
    (d : Step) (fuel attempt : Nat) : Stats :=
  evalRunLoop j p idem (scriptOf steps d) (min fuel ((steps.length - attempt) + 1)) attempt

theorem evalRunLoopFinite_eq (j : Jitter) (p : Policy) (idem : Bool) (steps : List Step)
    (d : Step) (hd : terminalStep d = true) (fuel attempt : Nat) :
    evalRunLoopFinite j p idem steps d fuel attempt = runLoop j p idem (scriptOf steps d) fuel attempt := by
  unfold evalRunLoopFinite
  rw [evalRunLoop_eq]
  exact Oracle.Fuel.clamp_eq (runLoop_saturates j p idem steps d hd) fuel attempt

def evalRunFinite (j : Jitter) (p : Policy) (idem canceled : Bool) (steps : List Step) (d : Step) : Stats :=
  if canceled then ⟨0, 0, .notStarted, 0, []⟩ else evalRunLoopFinite j p idem steps d (attempts p) 0

theorem evalRunFinite_eq (j : Jitter) (p : Policy) (idem canceled : Bool) (steps : List Step)
    (d : Step) (hd : terminalStep d = true) :
    evalRunFinite j p idem canceled steps d = run j p idem canceled (scriptOf steps d) := by
  simp [evalRunFinite, run, evalRunLoopFinite_eq j p idem steps d hd]

def evalSearchDown (pred : Int → Bool) (cur : Int) : Nat → Option Int
  | 0 => none
  | n + 1 => if pred cur then some cur else evalSearchDown pred (cur - 1) n

theorem evalSearchDown_eq (pred cur fuel) :
    evalSearchDown pred cur fuel = NokoSpec.Foundation.Cron.searchDown pred cur fuel := by
  induction fuel generalizing cur with
  | zero => rfl
  | succ fuel ih => simp only [evalSearchDown, NokoSpec.Foundation.Cron.searchDown, ih]

def evalPreviousOccurrence (sched : NokoSpec.Foundation.Cron.Schedule)
    (proj : NokoSpec.Foundation.Cron.ZoneProjection)
    (before lower : NokoSpec.Foundation.Cron.Cutoff) : Option Int :=
  let hi := NokoSpec.Foundation.Cron.maxCandidateSec before
  let lo := NokoSpec.Foundation.Cron.minCandidateSec lower
  evalSearchDown (fun t => NokoSpec.Foundation.Cron.«matches» sched (proj t)) hi (hi - lo + 1).toNat

theorem evalPreviousOccurrence_eq (sched proj before lower) :
    evalPreviousOccurrence sched proj before lower =
      NokoSpec.Foundation.Cron.previousOccurrence sched proj before lower := by
  simp [evalPreviousOccurrence, NokoSpec.Foundation.Cron.previousOccurrence, evalSearchDown_eq]

end Oracle
