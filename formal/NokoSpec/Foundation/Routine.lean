import Std

namespace NokoSpec.Foundation.Routine

inductive OverlapPolicy where
  | skip | cancelRunning | queue | concurrent
  deriving DecidableEq, Repr
inductive OverlapSource where
  | binding | workflow | default
  deriving DecidableEq, Repr
structure OverlapSettings where
  policy : Option OverlapPolicy := none
  maxQueuedRuns : Option Int := none
  maxConcurrentRuns : Option Int := none
  deriving DecidableEq, Repr
inductive OverlapError where
  | invalidMaxQueued | invalidMaxConcurrent
  deriving DecidableEq, Repr
structure ResolvedOverlap where
  policy : OverlapPolicy
  source : OverlapSource
  maxQueuedRuns : Option Nat
  maxConcurrentRuns : Option Nat
  deriving DecidableEq, Repr

def selectSettings (binding workflow : Option OverlapSettings) : OverlapSettings × OverlapSource :=
  match binding with
  | some b => if b.policy.isSome then (b, .binding) else
      match workflow with
      | some w => if w.policy.isSome then (w, .workflow) else ({}, .default)
      | none => ({}, .default)
  | none => match workflow with
      | some w => if w.policy.isSome then (w, .workflow) else ({}, .default)
      | none => ({}, .default)

def resolveOverlap (binding workflow : Option OverlapSettings) : Except OverlapError ResolvedOverlap := Id.run do
  let (s, source) := selectSettings binding workflow
  if s.maxQueuedRuns.any (· ≤ 0) then return .error .invalidMaxQueued
  if s.maxConcurrentRuns.any (· ≤ 0) then return .error .invalidMaxConcurrent
  let policy := s.policy.getD .skip
  return .ok ⟨policy, source,
    if policy = .queue then some ((s.maxQueuedRuns.map Int.toNat).getD 1) else none,
    if policy = .concurrent then s.maxConcurrentRuns.map Int.toNat else none⟩

structure OverlapState where
  active : Nat
  queued : Nat
  deriving DecidableEq, Repr
inductive OverlapDecision where
  | startNow | skipRun | cancelAndStart | enqueue | rejectQueueFull
  deriving DecidableEq, Repr

def maxActiveOf (r : ResolvedOverlap) : Option Nat :=
  if r.policy = .concurrent then r.maxConcurrentRuns else some 1

def maxQueuedOf (r : ResolvedOverlap) : Nat :=
  if r.policy = .queue then r.maxQueuedRuns.getD 1 else 0

def ValidResolved (r : ResolvedOverlap) : Prop :=
  ∀ cap, maxActiveOf r = some cap → cap > 0

def ValidOverlapState (r : ResolvedOverlap) (s : OverlapState) : Prop :=
  (match maxActiveOf r with | some cap => s.active ≤ cap | none => True) ∧ s.queued ≤ maxQueuedOf r

def admit (r : ResolvedOverlap) (s : OverlapState) : OverlapState × OverlapDecision :=
  match r.policy with
  | .concurrent => match r.maxConcurrentRuns with
      | none => ({ s with active := s.active + 1 }, .startNow)
      | some cap => if s.active < cap then ({ s with active := s.active + 1 }, .startNow) else (s, .skipRun)
  | .cancelRunning => if s.active = 0 then ({ s with active := 1 }, .startNow) else ({ s with active := 1 }, .cancelAndStart)
  | .skip => if s.active = 0 then ({ s with active := 1 }, .startNow) else (s, .skipRun)
  | .queue => if s.active = 0 then ({ s with active := 1 }, .startNow)
      else if s.queued < maxQueuedOf r then ({ s with queued := s.queued + 1 }, .enqueue)
      else (s, .rejectQueueFull)

def completeOne (_r : ResolvedOverlap) (s : OverlapState) : OverlapState :=
  if s.active > 0 then
    if s.queued > 0 then { s with queued := s.queued - 1 }
    else { s with active := s.active - 1 }
  else s

structure RoutineCompletion where
  lastRunAt : Option Int
  runCount : Nat
  deriving DecidableEq, Repr

def recordRunCompletion (c : RoutineCompletion) (atSec : Int) : RoutineCompletion :=
  { lastRunAt := some (match c.lastRunAt with | none => atSec | some old => max atSec old), runCount := c.runCount + 1 }

theorem admit_concurrent_uncapped_starts (r : ResolvedOverlap) (s : OverlapState)
    (hp : r.policy = .concurrent) (hc : r.maxConcurrentRuns = none) :
    admit r s = ({ s with active := s.active + 1 }, .startNow) := by simp [admit, hp, hc]

theorem admit_concurrent_capped_skips_at_cap (r : ResolvedOverlap) (s : OverlapState) (cap : Nat)
    (hp : r.policy = .concurrent) (hc : r.maxConcurrentRuns = some cap) (h : s.active ≥ cap) :
    admit r s = (s, .skipRun) := by simp [admit, hp, hc, Nat.not_lt.mpr h]

theorem completeOne_drains_queue (r : ResolvedOverlap) (s : OverlapState)
    (ha : s.active > 0) (hq : s.queued > 0) :
    completeOne r s = { s with queued := s.queued - 1 } := by simp [completeOne, ha, hq]

theorem recordRunCompletion_monotone (c : RoutineCompletion) (t oldLast : Int)
    (h : c.lastRunAt = some oldLast) : ∃ newLast, (recordRunCompletion c t).lastRunAt = some newLast ∧ oldLast ≤ newLast := by
  exact ⟨max t oldLast, by simp [recordRunCompletion, h], Int.le_max_right _ _⟩

theorem recordRunCompletion_increments_count (c : RoutineCompletion) (t : Int) :
    (recordRunCompletion c t).runCount = c.runCount + 1 := rfl

theorem resolveOverlap_default_skip :
    resolveOverlap none none = .ok ⟨.skip, .default, none, none⟩ := by rfl

theorem resolveOverlap_binding_wins (b : OverlapSettings) (w : Option OverlapSettings)
    (p : OverlapPolicy) (h : b.policy = some p) (r : ResolvedOverlap)
    (hr : resolveOverlap (some b) w = .ok r) : r.source = .binding := by
  simp [resolveOverlap, selectSettings, h] at hr
  split at hr <;> simp_all
  split at hr <;> simp_all
  subst r; rfl

theorem completeOne_preserves_valid (r : ResolvedOverlap) (s : OverlapState)
    (h : ValidOverlapState r s) : ValidOverlapState r (completeOne r s) := by
  unfold ValidOverlapState at *
  cases hc : maxActiveOf r <;> simp [hc] at h ⊢ <;>
    simp only [completeOne] <;> split <;> simp_all <;> split <;> simp_all <;> omega

theorem admit_preserves_valid (r : ResolvedOverlap) (s : OverlapState)
    (_hr : ValidResolved r) (h : ValidOverlapState r s) : ValidOverlapState r (admit r s).1 := by
  cases hp : r.policy <;>
    simp [admit, ValidOverlapState, maxActiveOf, maxQueuedOf, hp] at h ⊢ <;>
    simp [ValidResolved, maxActiveOf, hp] at _hr
  · split <;> simp_all <;> omega
  · split <;> simp_all <;> omega
  · split <;> simp_all
    split <;> simp_all <;> omega
  · cases hc : r.maxConcurrentRuns <;> simp [hc] at h ⊢
    all_goals (try split) <;> simp_all <;> omega

theorem resolveOverlap_rejects_nonpositive_queue_cap (b : OverlapSettings) (w : Option OverlapSettings)
    (p : OverlapPolicy) (n : Int) (hp : b.policy = some p) (hn : b.maxQueuedRuns = some n) (h : n ≤ 0) :
    resolveOverlap (some b) w = .error .invalidMaxQueued := by
  simp [resolveOverlap, selectSettings, hp, hn, h]

theorem resolveOverlap_rejects_nonpositive_concurrent_cap (b : OverlapSettings) (w : Option OverlapSettings)
    (p : OverlapPolicy) (n : Int) (hp : b.policy = some p) (hn : b.maxConcurrentRuns = some n)
    (hq : b.maxQueuedRuns.any (· ≤ 0) = false) (h : n ≤ 0) :
    resolveOverlap (some b) w = .error .invalidMaxConcurrent := by
  simp [resolveOverlap, selectSettings, hp, hn, hq, h]

theorem resolveOverlap_ignores_mismatched_cap (b : OverlapSettings) (w : Option OverlapSettings)
    (n : Int) (hp : b.policy = some .skip) (hn : b.maxQueuedRuns = some n) (h : n > 0)
    (hq : b.maxConcurrentRuns.any (· ≤ 0) = false) :
    ∃ r, resolveOverlap (some b) w = .ok r ∧ r.maxQueuedRuns = none := by
  simp [resolveOverlap, selectSettings, hp, hn, hq, Int.not_le.mpr h]

theorem resolveOverlap_valid (b w : Option OverlapSettings) (r : ResolvedOverlap)
    (h : resolveOverlap b w = .ok r) : ValidResolved r := by
  cases hs : selectSettings b w with
  | mk s source =>
    simp [resolveOverlap, hs] at h
    split at h <;> simp_all
    split at h <;> simp_all
    subst r
    unfold ValidResolved maxActiveOf
    split <;> simp_all
    cases hc : s.maxConcurrentRuns <;> simp_all
    split <;> simp_all <;> omega

#guard (admit ⟨.concurrent, .binding, none, none⟩ ⟨2, 0⟩).1.active == 3
#guard (admit ⟨.concurrent, .binding, none, some 2⟩ ⟨2, 0⟩).2 == .skipRun

#guard (match resolveOverlap (some ⟨some .skip, some 3, none⟩) (some ⟨some .queue, none, none⟩) with
  | .ok r => r.source == .binding && r.maxQueuedRuns == none
  | .error _ => false)
#guard (match resolveOverlap (some ⟨some .queue, some 0, none⟩) none with
  | .error .invalidMaxQueued => true | _ => false)
#guard (match resolveOverlap (some ⟨some .concurrent, none, some (-1)⟩) none with
  | .error .invalidMaxConcurrent => true | _ => false)
#guard completeOne ⟨.queue, .binding, some 2, none⟩ ⟨1, 2⟩ == ⟨1, 1⟩
#guard recordRunCompletion ⟨some 10, 2⟩ 5 == ⟨some 10, 3⟩

end NokoSpec.Foundation.Routine
