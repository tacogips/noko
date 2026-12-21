-- Proofs for the decision kernel of `odin/recovery` (RC3/R3,
-- impl-plans/noko-recovery/design.md). Each definition mirrors one production
-- procedure; the mapping is recorded next to it.
--
-- Proved here:
--   1. Stop precedence of `prepare`'s arbitration: cancellation, then clock
--      failure or deadline, then unresolved effects; the open case implies all
--      guards hold (fail closed).
--   2. `fr.remaining_ms` closure at deadline equality and the clock acceptance
--      rule of `prepare`: equality accepted, regression refused, accepted time
--      never decreases over arbitrary samples, checked u64 addition cannot wrap.
--   3. Single consumption of the shared allowance: charge is bounded by the cap
--      over arbitrary request sequences, and a request id charges at most once.
--   4. Attempt bound: rows never exceed MAX_ATTEMPTS = 33 and
--      1 + cap <= 33 for cap <= 32.
--   5. Heartbeat does not progress or replenish; progress never refunds.
--   6. Unverified teardown, uncertainty and a committed fence block replacement
--      and late results.
--   7. Final-limit accounting: local overflow adds zero launches, equality
--      fits, retries must be strictly smaller, local-then-smaller totals one
--      launch and provider-then-smaller totals two.
--   8. Usage presence: pending, unreported and reported zero are distinct and
--      duplicates are idempotent while conflicts are refused.
--
-- Out of scope: Odin compilation, allocator behavior, disk durability of the
-- projection (a model is not a storage claim), host integration. Those remain
-- obligations of the native tests, Quint replay and the host.

namespace Recovery

/-! ## Stop precedence (engine.odin `prepare`, arbitration block) -/

inductive Cause where
  | none | cancelled | timeout | uncertain | stalled | succeeded
  deriving DecidableEq, Repr

def arbitrate (cancel clockOk inTime uncertain : Bool) : Cause :=
  if cancel then Cause.cancelled
  else if !clockOk || !inTime then Cause.timeout
  else if uncertain then Cause.uncertain
  else Cause.none

theorem arbitrate_cancel : ∀ k t u : Bool, arbitrate true k t u = Cause.cancelled := by
  decide

theorem arbitrate_timeout : ∀ k t u : Bool, ((!k || !t) = true) →
    arbitrate false k t u = Cause.timeout := by
  decide

theorem arbitrate_uncertain : ∀ u : Bool, u = true →
    arbitrate false true true u = Cause.uncertain := by
  decide

theorem arbitrate_fail_closed : ∀ c k t u : Bool, arbitrate c k t u = Cause.none →
    c = false ∧ k = true ∧ t = true ∧ u = false := by
  decide

/-! ## Time (flowrun `remaining_ms`, engine `prepare` clock rule) -/

def remaining (start now budget : Nat) : Option Nat :=
  if budget < 1 ∨ now < start then none
  else if budget ≤ now - start then none
  else some (budget - (now - start))

theorem remaining_equality (start budget : Nat) (_h : 1 ≤ budget) :
    remaining start (start + budget) budget = none := by
  unfold remaining
  split
  · rfl
  · split
    · rfl
    · exfalso
      omega

theorem remaining_some (start now budget r : Nat) (h : remaining start now budget = some r) :
    start ≤ now ∧ now < start + budget := by
  unfold remaining at h
  split at h
  · contradiction
  · split at h
    · contradiction
    · rename_i h1 h2
      constructor <;> omega

def accept (last now : Nat) : Option Nat :=
  if now < last then none else some (max last now)

theorem accept_regression (last now : Nat) (h : now < last) : accept last now = none := by
  simp [accept, h]

theorem accept_equal (t : Nat) : accept t t = some t := by
  simp [accept]

theorem accept_mono (last now n : Nat) (h : accept last now = some n) :
    last ≤ n ∧ now ≤ n := by
  unfold accept at h
  split at h
  · contradiction
  · injection h with h'
    subst h'
    omega

-- A regression closes execution: the clock keeps its old value.
def runClock : Nat → List Nat → Nat
  | last, [] => last
  | last, now :: rest => if now < last then last else runClock now rest

theorem runClock_ge : ∀ (xs : List Nat) (last : Nat), last ≤ runClock last xs
  | [], last => Nat.le_refl last
  | now :: rest, last => by
    have ih := runClock_ge rest now
    show last ≤ (if now < last then last else runClock now rest)
    split
    · exact Nat.le_refl last
    · rename_i h
      omega

def addChecked (a b : Nat) : Option Nat :=
  if a + b < 2 ^ 64 then some (a + b) else none

theorem addChecked_no_wrap (a b r : Nat) (h : addChecked a b = some r) :
    r = a + b ∧ r < 2 ^ 64 := by
  unfold addChecked at h
  split at h
  · rename_i hlt
    injection h with h'
    subst h'
    exact ⟨rfl, hlt⟩
  · contradiction

/-! ## Single consumption of the shared allowance (engine.odin `launch`) -/

structure Allow where
  used : Nat
  cap : Nat

def Allow.tryCharge (a : Allow) : Allow :=
  if a.used < a.cap then ⟨a.used + 1, a.cap⟩ else a

def Allow.charge (a : Allow) : Option Allow :=
  if a.used < a.cap then some ⟨a.used + 1, a.cap⟩ else none

theorem charge_some (a b : Allow) (h : a.charge = some b) :
    b.used = a.used + 1 ∧ b.cap = a.cap ∧ a.used < a.cap := by
  unfold Allow.charge at h
  split at h
  · rename_i hlt
    injection h with h'
    subst h'
    exact ⟨rfl, rfl, hlt⟩
  · contradiction

theorem charge_exhausted (a : Allow) (h : a.cap ≤ a.used) : a.charge = none := by
  unfold Allow.charge
  split
  · exfalso
    omega
  · rfl

theorem tryCharge_bound (a : Allow) (h : a.used ≤ a.cap) :
    a.tryCharge.used ≤ a.cap ∧ a.tryCharge.cap = a.cap := by
  by_cases hc : a.used < a.cap
  · simp [Allow.tryCharge, hc] <;> omega
  · simp [Allow.tryCharge, hc] <;> omega

theorem tryCharge_ge (a : Allow) : a.used ≤ a.tryCharge.used := by
  by_cases hc : a.used < a.cap
  · simp [Allow.tryCharge, hc] <;> omega
  · simp [Allow.tryCharge, hc]

def spend : Allow → List Bool → Allow
  | a, [] => a
  | a, true :: rest => spend a.tryCharge rest
  | a, false :: rest => spend a rest

theorem spend_bound : ∀ (xs : List Bool) (a : Allow), a.used ≤ a.cap →
    (spend a xs).used ≤ a.cap ∧ (spend a xs).cap = a.cap
  | [], a, h => ⟨h, rfl⟩
  | true :: rest, a, h => by
    have h1 := tryCharge_bound a h
    have ih := spend_bound rest a.tryCharge (by omega)
    show (spend a.tryCharge rest).used ≤ a.cap ∧ (spend a.tryCharge rest).cap = a.cap
    omega
  | false :: rest, a, h => spend_bound rest a h

structure Led where
  log : List Nat
  allow : Allow

def Led.process (l : Led) (id : Nat) (w : Bool) : Led :=
  if id ∈ l.log then l else ⟨id :: l.log, if w then l.allow.tryCharge else l.allow⟩

theorem process_duplicate (l : Led) (id : Nat) (w : Bool) (h : id ∈ l.log) :
    l.process id w = l := by
  simp [Led.process, h]

theorem process_idempotent (l : Led) (id : Nat) (w : Bool) :
    (l.process id w).process id w = l.process id w := by
  by_cases h : id ∈ l.log <;> simp [Led.process, h]

theorem process_charge_once (l : Led) (id : Nat) (w : Bool) (h : id ∈ l.log) :
    (l.process id w).allow = l.allow := by
  rw [process_duplicate l id w h]

/-! ## Attempt bound (MAX_ATTEMPTS = 33, caps at most 32) -/

def addRow (n : Nat) : Nat := if n < 33 then n + 1 else n

theorem addRow_le (n : Nat) (h : n ≤ 33) : addRow n ≤ 33 := by
  unfold addRow
  split <;> omega

def rows : Nat → Nat → Nat
  | 0, n => n
  | k + 1, n => rows k (addRow n)

theorem rows_le : ∀ (k n : Nat), n ≤ 33 → rows k n ≤ 33
  | 0, _, h => h
  | k + 1, n, h => rows_le k (addRow n) (addRow_le n h)

theorem charged_rows_fit (cap : Nat) (h : cap ≤ 32) : 1 + cap ≤ 33 := by
  omega

/-! ## Heartbeat and progress -/

structure Work where
  used : Nat
  progress : Nat
  beats : Nat

def Work.beat (w : Work) : Work := { w with beats := w.beats + 1 }
def Work.work (w : Work) : Work := { w with progress := w.progress + 1 }

theorem beat_no_replenish (w : Work) :
    w.beat.used = w.used ∧ w.beat.progress = w.progress := ⟨rfl, rfl⟩

theorem work_no_refund (w : Work) : w.work.used = w.used := rfl

/-! ## Fence, teardown and uncertainty -/

inductive Eff where
  | unknown | clear | reconciled
  deriving DecidableEq, Repr

def effSafe : Eff → Bool
  | Eff.unknown => false
  | _ => true

def teardownOk (exited joined retired : Bool) (e : Eff) : Bool :=
  exited && joined && retired && effSafe e

def mayReplace (cause : Cause) (td : Bool) (left : Nat) : Bool :=
  decide (cause = Cause.none) && td && decide (0 < left)

theorem unverified_blocks (x j r : Bool) (e : Eff) (c : Cause) (l : Nat)
    (h : x = false ∨ j = false ∨ r = false ∨ e = Eff.unknown) :
    mayReplace c (teardownOk x j r e) l = false := by
  have h1 : teardownOk x j r e = false := by
    cases x <;> cases j <;> cases r <;> cases e <;> simp_all [teardownOk, effSafe]
  simp [mayReplace, h1]

theorem uncertain_blocks (td : Bool) (l : Nat) :
    mayReplace Cause.uncertain td l = false := by
  simp [mayReplace]

theorem cancelled_blocks (td : Bool) (l : Nat) :
    mayReplace Cause.cancelled td l = false := by
  simp [mayReplace]

theorem exhausted_blocks (td : Bool) (c : Cause) :
    mayReplace c td 0 = false := by
  simp [mayReplace]

def acceptResult (fenced ok : Bool) : Bool := !fenced && ok

theorem fenced_rejects : ∀ ok : Bool, acceptResult true ok = false := by
  decide

/-! ## Final-limit accounting (preflight vs provider refusal) -/

def fits (b limit : Nat) : Bool := decide (0 < b ∧ b ≤ limit)

def launches (b limit : Nat) : Nat := if fits b limit then 1 else 0

theorem local_overflow_zero (b limit : Nat) (h : limit < b) : launches b limit = 0 := by
  unfold launches fits
  have h1 : ¬ (0 < b ∧ b ≤ limit) := by omega
  simp [h1]

theorem equality_fits (b : Nat) (h : 0 < b) : launches b b = 1 := by
  simp [launches, fits, h]

def retryOk (old new limit : Nat) : Bool := decide (new < old ∧ 0 < new ∧ new ≤ limit)

theorem retry_not_unchanged (n limit : Nat) : retryOk n n limit = false := by
  simp [retryOk]

theorem retry_smaller (old new limit : Nat) (h : retryOk old new limit = true) : new < old := by
  simp [retryOk] at h
  omega

theorem provider_then_smaller (b1 b2 limit : Nat) (h1 : 0 < b1 ∧ b1 ≤ limit)
    (h : retryOk b1 b2 limit = true) :
    launches b1 limit + launches b2 limit = 2 := by
  have h2 : 0 < b2 ∧ b2 ≤ limit := by
    simp [retryOk] at h
    omega
  simp [launches, fits, h1, h2]

theorem local_then_smaller (b1 b2 limit : Nat) (h1 : limit < b1)
    (h : retryOk b1 b2 limit = true) :
    launches b1 limit + launches b2 limit = 1 := by
  have h2 : 0 < b2 ∧ b2 ≤ limit := by
    simp [retryOk] at h
    omega
  rw [local_overflow_zero b1 limit h1]
  simp [launches, fits, h2]

/-! ## Usage presence -/

def record (st : Option (Option Nat)) (c : Option Nat) : Option (Option Nat) × Bool :=
  match st with
  | none => (some c, true)
  | some old => (some old, decide (old = c))

theorem record_first (c : Option Nat) : record none c = (some c, true) := rfl

theorem record_keeps (old c : Option Nat) : (record (some old) c).1 = some old := rfl

theorem record_duplicate (c : Option Nat) : record (some c) c = (some c, true) := by
  simp [record]

theorem record_conflict (old c : Option Nat) (h : old ≠ c) :
    (record (some old) c).2 = false := by
  simp [record, h]

theorem pending_vs_zero :
    (none : Option (Option Nat)) ≠ some (some 0) ∧
    (some none : Option (Option Nat)) ≠ some (some 0) := by
  simp

end Recovery
