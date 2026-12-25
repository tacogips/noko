-- The redirect and retry decisions of odin/connectors/transport/policy.odin
-- (docs/migration/noko-connector-base.md, section 8).
--
-- Scope: `hop_next` and `retry_next` only. The theorems say that a kept
-- credential has only ever seen its stated authority, that a dropped one does
-- not come back, that an approved wait is within both limits, and that the
-- number of requests is at most attempts * (max_hops + 1). `main` prints the
-- decision table that tests/connector_base/vectors prints from the Odin code;
-- the gate compares the two byte for byte. Nothing here speaks for sockets,
-- TLS, parsing or memory safety. No `sorry`, no admits, no added axioms.

namespace ConnectorHop

inductive Refuse where
  | none | host | redirect | limit
  deriving DecidableEq

structure HopFacts where
  status : Nat
  hasBody : Bool
  targetHttps : Bool
  targetAllowed : Bool
  sameAuthority : Bool
  live : Bool
  hop : Nat
  maxHops : Nat

structure Hop where
  refuse : Refuse := .none
  toGet : Bool := false
  keep : Bool := false

def hopNext (f : HopFacts) : Hop :=
  if f.targetHttps = false then { refuse := .redirect }
  else if f.targetAllowed = false then { refuse := .host }
  else if f.maxHops ≤ f.hop then { refuse := .limit }
  else if (f.status == 307 || f.status == 308) && f.hasBody then { refuse := .redirect }
  else
    { toGet := f.status == 301 || f.status == 302 || f.status == 303
      keep := f.live && f.sameAuthority }

/-- Transport codes that `retry_next` distinguishes; `none` is an HTTP response. -/
inductive Code where
  | none | resolution | connect | io | timeout | other
  deriving DecidableEq

structure RetryFacts where
  repeatable : Bool
  delivered : Bool
  code : Code
  status : Nat
  attempt : Nat
  attempts : Nat
  /-- seconds; `Option.none` when absent -/
  retryAfter : Option Nat
  maxWaitMs : Nat
  remainingMs : Nat

structure Retry where
  again : Bool := false
  waitMs : Nat := 0
  limited : Bool := false

def maxI64 : Nat := 9223372036854775807

def backoff (attempt : Nat) : Nat := min (500 * 2 ^ (min (attempt - 1) 10)) 10000

def retried (f : RetryFacts) : Bool :=
  match f.code with
  | .none => f.status == 429 || f.status == 502 || f.status == 503 || f.status == 504
  | .resolution => true
  | .connect => true
  | .io => true
  | .timeout => decide (0 < f.remainingMs)
  | .other => false

def waitOf (f : RetryFacts) : Nat :=
  match f.retryAfter with
  | some s => if maxI64 / 1000 < s then maxI64 else s * 1000
  | Option.none => backoff f.attempt

def retryNext (f : RetryFacts) : Retry :=
  if f.repeatable = false ∨ f.delivered = true ∨ f.attempts ≤ f.attempt then {}
  else if retried f = false then {}
  else if f.maxWaitMs < waitOf f ∨ f.remainingMs < waitOf f then
    { limited := decide (f.code = .none) && (f.status == 429 || f.status == 503) && f.retryAfter.isSome }
  else { again := true, waitMs := waitOf f }

/-! ## Credential -/

/-- The credential after following redirects to each authority in turn. -/
def follow {α : Type} [DecidableEq α] (home : α) : Bool → List α → Bool
  | live, [] => live
  | live, a :: rest =>
    follow home
      (hopNext { status := 302, hasBody := false, targetHttps := true, targetAllowed := true,
                 sameAuthority := decide (a = home), live := live, hop := 0, maxHops := 1 }).keep
      rest

theorem step_keep (same live : Bool) :
    (hopNext { status := 302, hasBody := false, targetHttps := true, targetAllowed := true,
               sameAuthority := same, live := live, hop := 0, maxHops := 1 }).keep = (live && same) := by
  simp [hopNext]

theorem credential_never_returns {α : Type} [DecidableEq α] (home : α) (l : List α) :
    follow home false l = false := by
  induction l with
  | nil => rfl
  | cons a rest ih => simp only [follow, step_keep, Bool.false_and]; exact ih

theorem credential_only_home {α : Type} [DecidableEq α] (home : α) (l : List α) (live : Bool) :
    follow home live l = true → ∀ a ∈ l, a = home := by
  induction l generalizing live with
  | nil => intro _ a ha; cases ha
  | cons b rest ih =>
    intro h a ha
    simp only [follow, step_keep] at h
    by_cases hb : b = home
    · cases List.mem_cons.mp ha with
      | inl hab => rw [hab]; exact hb
      | inr hmem => exact ih _ h a hmem
    · rw [decide_eq_false hb, Bool.and_false, credential_never_returns] at h
      cases h

/-- A refused hop never keeps the credential. -/
theorem refused_keeps_nothing (f : HopFacts) (h : (hopNext f).refuse ≠ .none) :
    (hopNext f).keep = false := by
  unfold hopNext at h ⊢
  repeat' split
  all_goals simp_all

/-! ## Retry -/

theorem wait_bounded (f : RetryFacts) (h : (retryNext f).again = true) :
    (retryNext f).waitMs ≤ f.maxWaitMs ∧ (retryNext f).waitMs ≤ f.remainingMs := by
  unfold retryNext at h ⊢
  by_cases h1 : f.repeatable = false ∨ f.delivered = true ∨ f.attempts ≤ f.attempt
  · rw [ite_eq_left h1] at h; cases h
  · rw [ite_eq_right h1] at h ⊢
    by_cases h2 : retried f = false
    · rw [ite_eq_left h2] at h; cases h
    · rw [ite_eq_right h2] at h ⊢
      by_cases h3 : f.maxWaitMs < waitOf f ∨ f.remainingMs < waitOf f
      · rw [ite_eq_left h3] at h; cases h
      · rw [ite_eq_right h3]
        refine ⟨?_, ?_⟩ <;> simp <;> omega

theorem again_below_attempts (f : RetryFacts) (h : (retryNext f).again = true) :
    f.attempt < f.attempts := by
  unfold retryNext at h
  by_cases h1 : f.repeatable = false ∨ f.delivered = true ∨ f.attempts ≤ f.attempt
  · rw [ite_eq_left h1] at h; cases h
  · omega

/-! ## Request count -/

/-- Requests of one attempt: the first, then one per redirect that `hop_next`
    allows. `answers` says for each response whether it redirects again. -/
def attemptRequests (maxHops : Nat) : Nat → List Bool → Nat
  | _, [] => 1
  | _, false :: _ => 1
  | hop, true :: rest =>
    if (hopNext { status := 302, hasBody := false, targetHttps := true, targetAllowed := true,
                  sameAuthority := true, live := true, hop := hop, maxHops := maxHops }).refuse = .none
    then 1 + attemptRequests maxHops (hop + 1) rest
    else 1

theorem attempt_bounded (maxHops : Nat) (answers : List Bool) (hop : Nat) (h : hop ≤ maxHops) :
    attemptRequests maxHops hop answers ≤ maxHops - hop + 1 := by
  induction answers generalizing hop with
  | nil => simp [attemptRequests]
  | cons a rest ih =>
    cases a
    · simp [attemptRequests]
    · unfold attemptRequests
      by_cases hl : maxHops ≤ hop
      · simp [hopNext, hl]
      · simp [hopNext, hl]
        have := ih (hop + 1) (by omega)
        omega

/-- All requests of one call: at most `attempts` attempts happen, because a
    further one needs `again`, which needs `attempt < attempts`. -/
def totalRequests (maxHops : Nat) : List (List Bool) → Nat
  | [] => 0
  | a :: rest => attemptRequests maxHops 0 a + totalRequests maxHops rest

theorem requests_bounded (maxHops attempts : Nat) (runs : List (List Bool))
    (h : runs.length ≤ attempts) :
    totalRequests maxHops runs ≤ attempts * (maxHops + 1) := by
  have key : totalRequests maxHops runs ≤ runs.length * (maxHops + 1) := by
    clear h
    induction runs with
    | nil => simp [totalRequests]
    | cons a rest ih =>
      have ha := attempt_bounded maxHops a 0 (Nat.zero_le _)
      simp only [totalRequests, List.length_cons, Nat.succ_mul]
      omega
  exact Nat.le_trans key (Nat.mul_le_mul_right _ h)

/-! ## Decision table -/

def refuseName : Refuse → String
  | .none => "none"
  | .host => "host"
  | .redirect => "redirect"
  | .limit => "limit"

def bit (b : Bool) : String := if b then "1" else "0"

def hopRows : List String :=
  [301, 302, 303, 307, 308].flatMap fun status =>
    (List.range 32).flatMap fun m =>
      [(0, 0), (0, 1), (1, 1), (1, 2)].map fun (hop, maxHops) =>
        let at' (i : Nat) : Bool := (m / 2 ^ i) % 2 == 1
        let r := hopNext { status := status, hasBody := at' 0, targetHttps := at' 1,
                           targetAllowed := at' 2, sameAuthority := at' 3, live := at' 4,
                           hop := hop, maxHops := maxHops }
        s!"hop {status} {m} {hop} {maxHops} {refuseName r.refuse} {bit r.toGet} {bit r.keep}"

/-- The retry calls of table B: name, repeatable, delivered, code, status,
    attempt, attempts, retry-after. -/
def retryCases : List (String × RetryFacts) :=
  let base : RetryFacts :=
    { repeatable := true, delivered := false, code := .none, status := 503, attempt := 1, attempts := 3,
      retryAfter := Option.none, maxWaitMs := 30000, remainingMs := 120000 }
  [ ("b1a", base), ("b1b", { base with attempt := 2 }),
    ("b2c", { base with attempt := 3 }),
    ("b3", { base with status := 429, retryAfter := some 2 }),
    ("b4", { base with retryAfter := some 3 }),
    ("b5", { base with status := 429, retryAfter := some 120 }),
    ("b6", { base with repeatable := false }),
    ("b7", { base with repeatable := false, code := .io, status := 0 }),
    ("b8", base),
    ("b9a", { base with status := 500 }), ("b9b", { base with status := 404 }),
    ("b10", { base with delivered := true, code := .io, status := 200 }) ]

def retryRows : List String :=
  retryCases.map fun (name, f) =>
    let r := retryNext f
    s!"retry {name} {bit r.again} {r.waitMs} {bit r.limited}"

end ConnectorHop

def main : IO Unit := do
  for line in ConnectorHop.hopRows ++ ConnectorHop.retryRows do
    IO.println line
