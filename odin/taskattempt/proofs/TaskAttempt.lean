/-
Guard order of odin/taskattempt/decide.odin over unbounded naturals. Identity,
trusted evidence and atomic publication are premises carried by Boolean facts.
-/
namespace TaskAttempt

def maxU : Nat := 18446744073709551615
def ttl : Nat := 300000

inductive Reason where
  | ok | staleVersion | staleRevision | notWaiting | badSource | consumed
  | foreignBinding | notLive | badCredential | notRunning | expired
  | badEvidence | badReceipt | overflow
  deriving DecidableEq

structure ClaimFacts where
  version : Nat
  expected : Nat
  revision : Nat
  expectedRevision : Nat
  waiting : Bool
  sourceOk : Bool
  used : Bool
  generation : Nat
  fence : Nat
  now : Nat

def claimReason (f : ClaimFacts) : Reason :=
  if f.version = f.expected then
    if f.revision = f.expectedRevision then
      if f.waiting = true then
        if f.sourceOk = true then
          if f.used = false then
            if f.version < maxU ∧ f.revision < maxU ∧ f.generation < maxU ∧ f.fence < maxU ∧ f.now + ttl ≤ maxU then
              .ok
            else .overflow
          else .consumed
        else .badSource
      else .notWaiting
    else .staleRevision
  else .staleVersion

structure LiveFacts where
  version : Nat
  expected : Nat
  revision : Nat
  expectedRevision : Nat
  bound : Bool
  leased : Bool
  credential : Bool
  running : Bool
  now : Nat
  expiry : Nat

def liveReason (f : LiveFacts) : Reason :=
  if f.version = f.expected then
    if f.revision = f.expectedRevision then
      if f.bound = true then
        if f.leased = true then
          if f.credential = true then
            if f.running = true then
              if f.now < f.expiry then .ok else .expired
            else .notRunning
          else .badCredential
        else .notLive
      else .foreignBinding
    else .staleRevision
  else .staleVersion

def renew (expiry now : Nat) : Nat := max expiry (now + ttl)

def settleReason (f : LiveFacts) (evidence : Bool) (fence : Nat) : Reason :=
  if liveReason f = .ok then
    if evidence = true then
      if f.version < maxU ∧ f.revision < maxU ∧ fence < maxU then .ok else .overflow
    else .badEvidence
  else liveReason f

structure RetryFacts where
  version : Nat
  expected : Nat
  revision : Nat
  expectedRevision : Nat
  complete : Bool
  bound : Bool
  credential : Bool
  payload : Bool
  now : Nat
  expiry : Nat

def retryReason (f : RetryFacts) : Reason :=
  if f.version = f.expected then
    if f.revision = f.expectedRevision then
      if f.complete = true then
        if f.bound = true then
          if f.credential = true then
            if f.payload = true then
              if f.now < f.expiry then .ok else .expired
            else .badReceipt
          else .badCredential
        else .foreignBinding
      else .badReceipt
    else .staleRevision
  else .staleVersion

theorem claim_sound (f : ClaimFacts) (h : claimReason f = .ok) :
    f.version = f.expected ∧ f.revision = f.expectedRevision ∧ f.waiting = true ∧
    f.sourceOk = true ∧ f.used = false ∧
    (f.version < maxU ∧ f.revision < maxU ∧ f.generation < maxU ∧ f.fence < maxU ∧ f.now + ttl ≤ maxU) := by
  unfold claimReason at h
  repeat' split at h
  all_goals first
    | contradiction
    | exact ⟨by assumption, by assumption, by assumption, by assumption, by assumption, by assumption⟩

/-- A consumed source can never be claimed again. -/
theorem claim_unique (f : ClaimFacts) (used : f.used = true) : claimReason f ≠ .ok := by
  intro h
  have s := (claim_sound f h).2.2.2.2.1
  rw [used] at s
  contradiction

theorem live_sound (f : LiveFacts) (h : liveReason f = .ok) :
    f.version = f.expected ∧ f.revision = f.expectedRevision ∧ f.bound = true ∧
    f.leased = true ∧ f.credential = true ∧ f.running = true ∧ f.now < f.expiry := by
  unfold liveReason at h
  repeat' split at h
  all_goals first
    | contradiction
    | exact ⟨by assumption, by assumption, by assumption, by assumption, by assumption, by assumption, by assumption⟩

theorem expiry_strict (f : LiveFacts) (due : f.now = f.expiry) : liveReason f ≠ .ok := by
  intro h
  have s := (live_sound f h).2.2.2.2.2.2
  omega

theorem renewal_monotone (expiry now : Nat) : expiry ≤ renew expiry now := by
  unfold renew
  exact Nat.le_max_left _ _

theorem renewal_covers_ttl (expiry now : Nat) : now + ttl ≤ renew expiry now := by
  unfold renew
  exact Nat.le_max_right _ _

theorem settle_sound (f : LiveFacts) (evidence : Bool) (fence : Nat)
    (h : settleReason f evidence fence = .ok) :
    liveReason f = .ok ∧ evidence = true ∧ (f.version < maxU ∧ f.revision < maxU ∧ fence < maxU) := by
  unfold settleReason at h
  repeat' split at h
  all_goals first
    | exact ⟨by assumption, by assumption, by assumption⟩
    | contradiction

/-- Settlement releases the lease, so no later settlement is accepted. -/
theorem single_settlement (f : LiveFacts) (evidence : Bool) (fence : Nat)
    (released : f.leased = false) : settleReason f evidence fence ≠ .ok := by
  intro h
  have s := (live_sound f (settle_sound f evidence fence h).1).2.2.2.1
  rw [released] at s
  contradiction

theorem retry_sound (f : RetryFacts) (h : retryReason f = .ok) :
    f.complete = true ∧ f.bound = true ∧ f.credential = true ∧ f.payload = true ∧ f.now < f.expiry := by
  unfold retryReason at h
  repeat' split at h
  all_goals first
    | contradiction
    | exact ⟨by assumption, by assumption, by assumption, by assumption, by assumption⟩

-- Boundary vectors shared with taskattempt_test.odin.
example : liveReason ⟨4, 4, 2, 2, true, true, true, true, 999, 1000⟩ = .ok := by decide
example : liveReason ⟨4, 4, 2, 2, true, true, true, true, 1000, 1000⟩ = .expired := by decide
example : renew 1000 10 = 300010 := by decide
example : renew 900000 10 = 900000 := by decide
example : claimReason ⟨4, 4, 2, 2, true, true, false, 1, 7, 100⟩ = .ok := by decide
example : claimReason ⟨4, 3, 2, 1, true, true, false, 1, 7, 100⟩ = .staleVersion := by decide

end TaskAttempt
