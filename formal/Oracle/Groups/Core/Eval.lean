import Oracle.Groups.Core.Codecs
import Oracle.Groups.Common.Fuel

namespace Oracle.Groups.Core
open Lean Oracle

def replayOrDispatch (args : Json) : Except String Json := do
  Codec.object ["st"] args
  let st : NokoSpec.Core.RunnerCore.StepExecState ← OracleDecode.decode (← args.getObjVal? "st")
  return OracleEncode.encode (NokoSpec.Core.RunnerCore.replayOrDispatch st)

def waveEligible (args : Json) : Except String Json := do
  Codec.object ["ws"] args
  let ws : List NokoSpec.Core.NestedFanout.WavePin ← OracleDecode.decode (← args.getObjVal? "ws")
  return toJson (NokoSpec.Core.NestedFanout.waveEligible ws)
def clampBackoff (args : Json) : Except String Json := do
  Codec.object ["secs"] args
  let n ← decodeNat64 (← args.getObjVal? "secs")
  return toJson (toString (NokoSpec.Core.SpecialistStore.clampBackoff n))
def terminalReserve (args : Json) : Except String Json := do
  Codec.object ["corridorLen"] args
  let n ← decodeNat64 (← args.getObjVal? "corridorLen")
  return toJson (toString (NokoSpec.Core.LoopConvergence.terminalReserve n))
def canClaim (args : Json) : Except String Json := do
  Codec.object ["activeCount", "capacity"] args
  let a ← decodeNat64 (← args.getObjVal? "activeCount")
  let b ← decodeNat64 (← args.getObjVal? "capacity")
  return toJson (NokoSpec.Core.DistributedLeaseFence.canClaim a b)

def currentGeneration (args : Json) : Except String Json := do
  Codec.object [] args
  return Codec.encodeU64 NokoSpec.Core.SessionStore.currentGeneration
def registeredSources (args : Json) : Except String Json := do
  Codec.object [] args
  return toJson (NokoSpec.Core.SessionStore.registeredSources.map toString)
def stepRun (args : Json) : Except String Json := do
  Codec.object ["budget", "executed"] args
  let budget ← decodeNat64 (← args.getObjVal? "budget")
  let executed ← decodeNat64 (← args.getObjVal? "executed")
  return Codec.encodeU64 (NokoSpec.Core.RunnerCore.stepRun budget executed)
def spillReduction (args : Json) : Except String Json := do
  Codec.object ["candidate"] args
  let candidate ← decodeNat64 (← args.getObjVal? "candidate")
  return Codec.encodeU64 (NokoSpec.Core.RunnerCore.spillReduction candidate)
def reducibleBytes (args : Json) : Except String Json := do
  Codec.object ["candidate"] args
  let candidate ← decodeNat64 (← args.getObjVal? "candidate")
  return Codec.encodeU64 (NokoSpec.Core.RunnerCore.reducibleBytes candidate)
def shouldRedirect (args : Json) : Except String Json := do
  Codec.object ["remainingBudget", "corridorLen"] args
  let remaining ← decodeNat64 (← args.getObjVal? "remainingBudget")
  let corridor ← decodeNat64 (← args.getObjVal? "corridorLen")
  return toJson (NokoSpec.Core.LoopConvergence.shouldRedirectToReserve remaining corridor)

def effectiveBudget (args : Json) : Except String Json := do
  Codec.object ["max", "epoch"] args
  let max ← decodeNat64 (← args.getObjVal? "max")
  let epoch ← decodeNat64 (← args.getObjVal? "epoch")
  return Codec.encodeU64 (NokoSpec.Core.NestedFanout.effectiveBudget max epoch)

def runnerBudget (args : Json) : Except String Json := do
  Codec.object ["cliMaxSteps", "stepCount", "maxLoop"] args
  let cli ← Codec.optional decodeNat64 (← args.getObjVal? "cliMaxSteps")
  let steps ← decodeNat64 (← args.getObjVal? "stepCount")
  let loops ← decodeNat64 (← args.getObjVal? "maxLoop")
  return Codec.encodeU64 (NokoSpec.Core.RunnerCore.effectiveBudget cli steps loops)

def sameSet (args : Json) : Except String Json := do
  Codec.object ["a", "b"] args
  let a : List String ← fromJson? (← args.getObjVal? "a")
  let b : List String ← fromJson? (← args.getObjVal? "b")
  return toJson (NokoSpec.Core.LoopConvergence.sameSet a b)

def canSettleLocalBoundary (args : Json) : Except String Json := do
  Codec.object ["atJoinStep", "innerHandoffsDelivered"] args
  let atJoinStep : Bool ← fromJson? (← args.getObjVal? "atJoinStep")
  let delivered : List Bool ← fromJson? (← args.getObjVal? "innerHandoffsDelivered")
  return toJson (NokoSpec.Core.NestedFanout.canSettleLocalBoundary atJoinStep delivered)

def validExports (args : Json) : Except String Json := do
  Codec.object ["success", "typed", "artifacts", "requested"] args
  let success : Bool ← fromJson? (← args.getObjVal? "success")
  let typed : Bool ← fromJson? (← args.getObjVal? "typed")
  let artifacts : List Nat ← OracleDecode.decode (← args.getObjVal? "artifacts")
  let requested : List Nat ← OracleDecode.decode (← args.getObjVal? "requested")
  return toJson (NokoSpec.Core.DistributedLeaseFence.validExports success typed artifacts requested)
open NokoSpec.Core.SessionStore

def releaseFuelSafe (refs : List Nat) : Nat → List Nat → List (Nat × Nat) → List Nat
  | 0, ps, _ => ps
  | n + 1, ps, es =>
    let next := sweepStep refs ps es
    if next.1 == ps && next.2 == es then ps
    else releaseFuelSafe refs n next.1 next.2

theorem releaseFuel_fixed (refs : List Nat) (n : Nat) (ps : List Nat) (es : List (Nat × Nat))
    (h : sweepStep refs ps es = (ps, es)) : releaseFuel refs n ps es = ps := by
  induction n with
  | zero => rfl
  | succ n ih => simp [releaseFuel, h, ih]

theorem releaseFuelSafe_eq (refs : List Nat) (n : Nat) (ps : List Nat) (es : List (Nat × Nat)) :
    releaseFuelSafe refs n ps es = releaseFuel refs n ps es := by
  induction n generalizing ps es with
  | zero => rfl
  | succ n ih =>
    simp only [releaseFuelSafe, releaseFuel]
    split
    next h =>
      simp only [Bool.and_eq_true, beq_iff_eq] at h
      have hp : (sweepStep refs ps es).1 = ps := h.1
      have he : (sweepStep refs ps es).2 = es := h.2
      have hf : sweepStep refs ps es = (ps, es) := Prod.ext hp he
      simp [hf, releaseFuel_fixed refs n ps es hf]
    next _ => exact ih _ _

def hasCompletePathSafe (stamped target : Nat) (sources : List Nat) : Bool :=
  stamped == target || (stamped < target && target - stamped ≤ sources.length &&
    (List.range (target - stamped)).all (fun n => sources.contains (stamped + n)))

theorem path_length_bound (s n : Nat) (src : List Nat)
    (h : (List.range n).all (fun k => src.contains (s + k)) = true) : n ≤ src.length := by
  have hs : List.range' s n ⊆ src := by
    intro x hx
    rw [List.range'_eq_map_range] at hx
    obtain ⟨k, hk, rfl⟩ := List.mem_map.mp hx
    simpa using (List.all_eq_true.mp h k hk)
  have hn := (List.nodup_range' (s := s) (n := n)).length_le_of_subset hs
  simpa using hn

theorem hasCompletePathSafe_eq (s t : Nat) (src : List Nat) :
    hasCompletePathSafe s t src = hasCompletePath s t src := by
  unfold hasCompletePathSafe hasCompletePath
  by_cases h : t - s ≤ src.length
  · simp [h]
  · have hf : (List.range (t - s)).all (fun n => src.contains (s + n)) = false := by
      cases he : (List.range (t - s)).all (fun n => src.contains (s + n)) with
      | false => rfl
      | true => exact False.elim (h (path_length_bound s (t - s) src he))
    simp only [decide_eq_false h, Bool.and_false, hf]

open NokoSpec.Core.NodeStallWatchdog

def traceSafe (cfg : StallConfig) : Nat → StallState → StallState
  | 0, st => st
  | n + 1, st =>
    match decideStallAction cfg st with
    | .none | .failStalled => st
    | act => traceSafe cfg n (applyAction act st)

theorem trace_fixed (cfg : StallConfig) (n : Nat) (st : StallState)
    (h : applyAction (decideStallAction cfg st) st = st) : NokoSpec.Core.NodeStallWatchdog.trace cfg n st = st := by
  induction n with
  | zero => rfl
  | succ n ih => simp [NokoSpec.Core.NodeStallWatchdog.trace, h, ih]

theorem traceSafe_eq (cfg : StallConfig) (n : Nat) (st : StallState) :
    traceSafe cfg n st = NokoSpec.Core.NodeStallWatchdog.trace cfg n st := by
  induction n generalizing st with
  | zero => rfl
  | succ n ih =>
    simp only [traceSafe, NokoSpec.Core.NodeStallWatchdog.trace]
    generalize h : decideStallAction cfg st = act
    cases act with
    | none => simpa [applyAction] using (trace_fixed cfg n st (by simp [h, applyAction])).symm
    | failStalled => simpa [applyAction] using (trace_fixed cfg n st (by simp [h, applyAction])).symm
    | resetNudges => simpa using ih _
    | nudge => simpa using ih _
    | rerun => simpa using ih _
    | handoverRestart => simpa using ih _

open NokoSpec.Core.RunnerCore

def evalRunSteps (budget n e : Nat) : Nat := if budget ≤ e then e else min budget (e + n)
theorem evalRunSteps_eq (b n e : Nat) : evalRunSteps b n e = runSteps b n e := by
  induction n generalizing e with
  | zero => simp [evalRunSteps, runSteps]; omega
  | succ n ih =>
    simp only [runSteps]
    rw [← ih]
    unfold evalRunSteps NokoSpec.Core.RunnerCore.stepRun
    simp only [Nat.min_def]
    by_cases h : e < b <;> simp only [h, ite_true, ite_false]
    all_goals repeat' first | split | omega

theorem compactFuel_succ (b : Nat) : ∀ n t cs, cs.length ≤ n →
    compactFuel b (n+1) t cs = compactFuel b n t cs := by
  intro n
  induction n with
  | zero =>
    intro t cs h
    have he : cs = [] := by simpa using h
    subst cs
    simp [compactFuel, spillStep]
  | succ n ih =>
    intro t cs h
    change (if t ≤ b then (t, 0) else match spillStep b t cs with
      | none => (t, 0)
      | some c => let r := compactFuel b (n+1) (t - NokoSpec.Core.RunnerCore.spillReduction c) (cs.erase c); (r.1, r.2+1)) =
      (if t ≤ b then (t, 0) else match spillStep b t cs with
      | none => (t, 0)
      | some c => let r := compactFuel b n (t - NokoSpec.Core.RunnerCore.spillReduction c) (cs.erase c); (r.1, r.2+1))
    split
    · rfl
    · cases hs : spillStep b t cs with
      | none => rfl
      | some c =>
        have hm := (spillStep_origin b t cs c hs).1
        have hl : (cs.erase c).length ≤ n := by
          rw [List.length_erase_of_mem hm]
          omega
        simp only
        rw [ih _ _ hl]

theorem compactFuel_saturates (b : Nat) : Oracle.Fuel.Saturates
    (fun n (x : Nat × List Nat) => compactFuel b n x.1 x.2) (fun x => x.2.length) :=
  Oracle.Fuel.saturates_of_succ (fun x n h => compactFuel_succ b n x.1 x.2 h)

def evalCompactFuel (b fuel t : Nat) (cs : List Nat) : Nat × Nat :=
  compactFuel b (min fuel cs.length) t cs

theorem evalCompactFuel_eq (b fuel t : Nat) (cs : List Nat) :
    evalCompactFuel b fuel t cs = compactFuel b fuel t cs := by
  exact Oracle.Fuel.clamp_eq (compactFuel_saturates b) fuel (t, cs)

end Oracle.Groups.Core
