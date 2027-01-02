/-! Contract of `odin/delegate`: the drone state table, the result of a turn and
the answer cut. Mirrors `delegate.odin`; unit tests tie the two together. -/

namespace Delegate

inductive State where
  | queued | starting | running | completed | truncated | failedError | cancelled | unknown
  deriving DecidableEq, Repr

inductive Event where
  | claim | withdraw | firstEvent | settle | ownerLost
  deriving DecidableEq, Repr

open State Event

def terminal : State → Bool
  | queued | starting | running => false
  | completed | truncated | failedError | cancelled | unknown => true

def settled : State → Bool := terminal

def step (s : State) (e : Event) (result : State) : State × Bool :=
  match e with
  | claim => if s = queued then (starting, true) else (s, false)
  | withdraw => if s = queued then (cancelled, true) else (s, false)
  | firstEvent => if s = starting then (running, true) else (s, false)
  | settle =>
    if (s = starting ∨ s = running) ∧ terminal result = true then (result, true) else (s, false)
  | ownerLost => if s = starting ∨ s = running then (unknown, true) else (s, false)

theorem terminal_absorbs (s : State) (e : Event) (r : State) (h : terminal s = true) :
    step s e r = (s, false) := by
  cases s <;> cases e <;> cases r <;> simp_all [terminal, step]

theorem claim_only_from_queued (s : State) (r : State) (h : (step s claim r).2 = true) : s = queued := by
  cases s <;> simp_all [step]

theorem never_requeued (s : State) (e : Event) (r : State) (h : (step s e r).2 = true) :
    (step s e r).1 ≠ queued := by
  cases s <;> cases e <;> cases r <;> simp_all [terminal, step]

theorem starting_only_from_queued (s : State) (e : Event) (r : State)
    (h : (step s e r).2 = true) (hs : (step s e r).1 = starting) : s = queued := by
  cases s <;> cases e <;> cases r <;> simp_all [terminal, step]

structure Facts where
  succeeded : Bool
  fullEvidence : Bool
  cancelled : Bool
  unknownOutcome : Bool
  cleanupFailed : Bool
  answerBytes : Nat

def limit : Nat := 1048576

def resultOf (f : Facts) : State :=
  if f.cleanupFailed then unknown
  else if f.succeeded && f.fullEvidence then
    if f.answerBytes ≤ limit then completed else truncated
  else if f.cancelled then State.cancelled
  else if f.unknownOutcome || f.succeeded then unknown
  else failedError

theorem completed_needs_whole_answer (f : Facts) (h : resultOf f = completed) :
    f.succeeded = true ∧ f.fullEvidence = true ∧ f.cleanupFailed = false ∧ f.answerBytes ≤ limit := by
  obtain ⟨s, e, c, u, k, n⟩ := f
  unfold resultOf at h
  cases k <;> cases s <;> cases e <;> cases c <;> cases u <;> simp_all <;>
    (split at h <;> simp_all)

/-- The cut point: back off over continuation bytes, at most `back` times. -/
def cutFrom (continuation : Nat → Bool) : Nat → Nat → Nat
  | 0, n => n
  | back + 1, n => if 0 < n ∧ continuation n = true then cutFrom continuation back (n - 1) else n

theorem cutFrom_bounds (continuation : Nat → Bool) (back n : Nat) :
    n - back ≤ cutFrom continuation back n ∧ cutFrom continuation back n ≤ n := by
  induction back generalizing n with
  | zero => simp [cutFrom]
  | succ k ih =>
    unfold cutFrom
    split
    · have := ih (n - 1)
      omega
    · omega

theorem cut_bounds (continuation : Nat → Bool) (lim : Nat) (_h : 3 ≤ lim) :
    lim - 3 ≤ cutFrom continuation 3 lim ∧ cutFrom continuation 3 lim ≤ lim :=
  cutFrom_bounds continuation 3 lim

inductive Policy where
  | pristine
  | bound (revision : Nat) (active : Bool)
  deriving DecidableEq

structure Binding where
  instanceId : Nat
  directory : Nat
  bot : Nat
  topic : Nat
  deriving DecidableEq

structure Authority where
  scope : Binding
  policy : Policy

structure Grant where
  scope : Binding
  revision : Option Nat
  request : Nat
  consent : Bool
  revoked : Bool

def authorized (a : Authority) (g : Grant) (request : Nat) : Prop :=
  a.scope = g.scope ∧ g.request = request ∧ g.consent = true ∧ g.revoked = false ∧
    match a.policy with
    | .pristine => g.revision = none
    | .bound n active => active = true ∧ g.revision = some n

def insertAllowed (a : Authority) (g : Grant) (request : Nat) (row : Option State) : Prop :=
  row = none ∧ authorized a g request

def claimAllowed (a : Authority) (g : Grant) (request : Nat) (row : State) : Prop :=
  (step row claim starting).2 = true ∧ authorized a g request

def startAllowed (a : Authority) (g : Grant) (request : Nat) (row : State)
    (locked cancelled : Bool) (count : Nat) : Prop :=
  row = starting ∧ locked = true ∧ cancelled = false ∧ count = 0 ∧ authorized a g request

def edit (a : Authority) (active : Bool) : Authority :=
  match a.policy with
  | .pristine => { a with policy := .bound 1 active }
  | .bound n _ => { a with policy := .bound (n + 1) active }

theorem bound_exact (a : Authority) (g : Grant) (req n : Nat) (active : Bool)
    (bound : a.policy = .bound n active) (ok : authorized a g req) :
    a.scope = g.scope ∧ g.request = req ∧ active = true ∧ g.revision = some n := by
  simp [authorized, bound] at ok
  exact ⟨ok.1, ok.2.1, ok.2.2.2.2.1, ok.2.2.2.2.2⟩

theorem guarded_claim_only_queued (a : Authority) (g : Grant) (req : Nat) (s : State)
    (h : claimAllowed a g req s) : s = queued ∧ (step s claim starting).1 ≠ queued :=
  ⟨claim_only_from_queued s starting h.1, never_requeued s claim starting h.1⟩

theorem terminal_does_not_claim (a : Authority) (g : Grant) (req : Nat) (s : State)
    (h : terminal s = true) : ¬ claimAllowed a g req s := by
  simp [claimAllowed, terminal_absorbs s claim starting h]

theorem revoked_or_mismatched_cannot_start (a : Authority) (g : Grant) (req : Nat)
    (s : State) (lock cancel : Bool) (n : Nat)
    (h : g.revoked = true ∨ a.scope ≠ g.scope ∨ g.request ≠ req) :
    ¬ startAllowed a g req s lock cancel n := by
  intro ok
  have auth := ok.2.2.2.2
  rcases h with revoked | scope | request
  · simp [authorized, revoked] at auth
  · exact scope auth.1
  · exact request auth.2.1

theorem pristine_cannot_rebind (a : Authority) (g : Grant) (req : Nat)
    (h : g.revision = none) (active : Bool) : ¬ authorized (edit a active) g req := by
  cases p : a.policy <;> simp [authorized, edit, p, h]

theorem pause_first (a : Authority) (g : Grant) (req : Nat) (s : State) (n : Nat) :
    ¬ startAllowed (edit a false) g req s true false n := by
  cases p : a.policy <;> simp [startAllowed, authorized, edit, p]

theorem resume_fences_old (a : Authority) (g : Grant) (req n : Nat) (active : Bool)
    (bound : a.policy = .bound n active) (h : g.revision = some n) :
    ¬ authorized (edit (edit a false) true) g req := by
  simp [authorized, edit, bound, h]
  omega

structure Started where
  authority : Authority
  count : Nat

def spawn (a : Authority) (count : Nat) : Started := ⟨a, count + 1⟩
def pauseStarted (s : Started) : Started := { s with authority := edit s.authority false }

theorem start_first_pause_preserves_one (a : Authority) (g : Grant) (req : Nat) (n : Nat)
    (ok : startAllowed a g req starting true false n) :
    (pauseStarted (spawn a n)).count = 1 := by
  simp [pauseStarted, spawn, ok.2.2.2.1]

theorem fresh_direct_progress (a : Authority) (g : Grant) (req : Nat)
    (h : insertAllowed a g req none) :
    startAllowed a g req starting true false 0 ∧ (spawn a 0).count = 1 := by
  simp [startAllowed, spawn, h.2]

theorem fresh_queue_progress (a : Authority) (g : Grant) (req : Nat)
    (h : insertAllowed a g req none) :
    claimAllowed a g req queued ∧
    startAllowed a g req (step queued claim starting).1 true false 0 ∧
    (spawn a 0).count = 1 := by
  simp [claimAllowed, startAllowed, spawn, step, h.2]

theorem consumed_start (a : Authority) (g : Grant) (req : Nat) :
    ¬ startAllowed a g req starting true false (spawn a 0).count := by
  simp [startAllowed, spawn]

end Delegate
