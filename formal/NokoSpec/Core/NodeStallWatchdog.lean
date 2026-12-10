import NokoSpec.Common.ListLemmas

namespace NokoSpec.Core.NodeStallWatchdog

inductive StallStrategy where | nudge | rerun deriving DecidableEq, Repr
inductive SessionMode where | reuse | fresh deriving DecidableEq, Repr
inductive RestartPrompt where | original | handoverSynthesized deriving DecidableEq, Repr
inductive StallAction where | none | resetNudges | nudge | rerun | handoverRestart | failStalled
  deriving DecidableEq, Repr

structure StallConfig where
  enabled : Bool
  checkIntervalSeconds : Nat
  stallThresholdSeconds : Nat
  nudgeGraceSeconds : Nat
  strategy : StallStrategy
  maxNudges : Nat
  maxHandoverRestarts : Nat
  deriving Repr

def defaultConfig : StallConfig := ⟨false, 30, 180, 90, .nudge, 2, 2⟩

structure StallState where
  idleSeconds : Nat
  idleSinceLastNudgeSeconds : Nat
  consecutiveNudges : Nat
  handoverRestarts : Nat
  supportsFollowUp : Bool
  progressSinceLastNudge : Bool
  sessionMode : SessionMode
  restartPrompt : RestartPrompt
  deriving Repr

def recoveryReady (cfg : StallConfig) (st : StallState) : Prop :=
  cfg.enabled = true ∧
    ((st.consecutiveNudges > 0 ∧ st.progressSinceLastNudge = false ∧
      st.idleSinceLastNudgeSeconds ≥ cfg.nudgeGraceSeconds) ∨
     (st.consecutiveNudges = 0 ∧ st.idleSeconds ≥ cfg.stallThresholdSeconds))

def nudgeEligible (cfg : StallConfig) (st : StallState) : Prop :=
  cfg.strategy = .nudge ∧ st.supportsFollowUp = true ∧ st.consecutiveNudges < cfg.maxNudges

instance (cfg : StallConfig) (st : StallState) : Decidable (nudgeEligible cfg st) :=
  inferInstanceAs (Decidable (_ ∧ _ ∧ _))

def decideStallAction (cfg : StallConfig) (st : StallState) : StallAction :=
  if cfg.enabled = false then .none
  else if st.consecutiveNudges > 0 then
    if st.progressSinceLastNudge = true then .resetNudges
    else if st.idleSinceLastNudgeSeconds < cfg.nudgeGraceSeconds then .none
    else if nudgeEligible cfg st then .nudge
    else if st.handoverRestarts < cfg.maxHandoverRestarts then .handoverRestart
    else .failStalled
  else if st.idleSeconds < cfg.stallThresholdSeconds then .none
  else if nudgeEligible cfg st then .nudge
  else if st.handoverRestarts < cfg.maxHandoverRestarts then .rerun
  else .failStalled

def decideDeliveryFailureAction (cfg : StallConfig) (st : StallState)
    (progressedDuringSend : Bool) : StallAction :=
  if progressedDuringSend then .resetNudges
  else if st.handoverRestarts ≥ cfg.maxHandoverRestarts then .failStalled
  else if st.consecutiveNudges > 0 then .handoverRestart else .rerun

def applyAction (act : StallAction) (st : StallState) : StallState :=
  match act with
  | .nudge => { st with consecutiveNudges := st.consecutiveNudges + 1 }
  | .resetNudges => { st with consecutiveNudges := 0 }
  | .rerun => { st with consecutiveNudges := 0, handoverRestarts := st.handoverRestarts + 1, restartPrompt := .original }
  | .handoverRestart => { st with consecutiveNudges := 0, handoverRestarts := st.handoverRestarts + 1, sessionMode := .fresh, restartPrompt := .handoverSynthesized }
  | .none | .failStalled => st

inductive ExecutionMarker where
  | settledRerun | settledHandover | unacceptedRunning | completed | otherFailed
  deriving DecidableEq, Repr

def reconstructCharge : List ExecutionMarker → Nat
  | [] => 0
  | .settledRerun :: xs | .settledHandover :: xs => reconstructCharge xs + 1
  | _ :: xs => reconstructCharge xs

theorem disabled_noop (cfg : StallConfig) (st : StallState) (h : cfg.enabled = false) :
    decideStallAction cfg st = .none := by simp [decideStallAction, h]

theorem progress_reset_decides_reset (cfg : StallConfig) (st : StallState)
    (enabled : cfg.enabled = true) (positive : st.consecutiveNudges > 0)
    (progress : st.progressSinceLastNudge = true) :
    decideStallAction cfg st = .resetNudges := by
  simp [decideStallAction, enabled, positive, progress]

theorem delivery_failure_progress_resets_without_charge (cfg : StallConfig) (st : StallState) :
    decideDeliveryFailureAction cfg st true = .resetNudges ∧
    (applyAction (decideDeliveryFailureAction cfg st true) st).consecutiveNudges = 0 ∧
    (applyAction (decideDeliveryFailureAction cfg st true) st).handoverRestarts = st.handoverRestarts := by
  simp [decideDeliveryFailureAction, applyAction]

theorem delivery_failure_no_progress_fallback (cfg : StallConfig) (st : StallState) :
    (st.handoverRestarts ≥ cfg.maxHandoverRestarts →
      decideDeliveryFailureAction cfg st false = .failStalled) ∧
    (st.handoverRestarts < cfg.maxHandoverRestarts → st.consecutiveNudges > 0 →
      decideDeliveryFailureAction cfg st false = .handoverRestart) ∧
    (st.handoverRestarts < cfg.maxHandoverRestarts → st.consecutiveNudges = 0 →
      decideDeliveryFailureAction cfg st false = .rerun) := by
  constructor
  · intro h; simp [decideDeliveryFailureAction, h]
  constructor
  · intro h n; simp [decideDeliveryFailureAction, Nat.not_le_of_gt h, n]
  · intro h n; simp [decideDeliveryFailureAction, Nat.not_le_of_gt h, n]

theorem resume_charge_ignores_unaccepted_running (xs : List ExecutionMarker) :
    reconstructCharge (xs ++ [.unacceptedRunning]) = reconstructCharge xs ∧
    reconstructCharge (xs ++ [.settledRerun]) = reconstructCharge xs + 1 ∧
    reconstructCharge (xs ++ [.settledHandover]) = reconstructCharge xs + 1 := by
  induction xs with
  | nil => simp [reconstructCharge]
  | cons x xs ih => cases x <;> simp_all [reconstructCharge] <;> omega

theorem nudge_guard (cfg : StallConfig) (st : StallState)
    (h : decideStallAction cfg st = .nudge) :
    st.consecutiveNudges < cfg.maxNudges ∧ st.supportsFollowUp = true ∧ cfg.strategy = .nudge := by
  unfold decideStallAction at h
  repeat' split at h
  all_goals simp_all [nudgeEligible]

theorem bounded_nudges_invariant (cfg : StallConfig) (st : StallState)
    (h : st.consecutiveNudges ≤ cfg.maxNudges) :
    (applyAction (decideStallAction cfg st) st).consecutiveNudges ≤ cfg.maxNudges := by
  generalize hd : decideStallAction cfg st = act
  cases act <;> simp_all [applyAction]
  have guard := nudge_guard cfg st hd
  omega

def trace (cfg : StallConfig) : Nat → StallState → StallState
  | 0, st => st
  | n + 1, st => trace cfg n (applyAction (decideStallAction cfg st) st)

theorem bounded_nudges_trace (cfg : StallConfig) (st : StallState) (n : Nat)
    (h : st.consecutiveNudges ≤ cfg.maxNudges) :
    (trace cfg n st).consecutiveNudges ≤ cfg.maxNudges := by
  induction n generalizing st with
  | zero => exact h
  | succ n ih => exact ih _ (bounded_nudges_invariant cfg st h)

theorem bounded_nudges_default (st : StallState) (n : Nat) (h : st.consecutiveNudges = 0) :
    (trace defaultConfig n st).consecutiveNudges ≤ 2 := by
  apply bounded_nudges_trace
  simp [defaultConfig, h]

theorem deterministic_escalation_to_handover_fresh_session (cfg : StallConfig) (st : StallState)
    (enabled : cfg.enabled = true) (positive : st.consecutiveNudges > 0)
    (progress : st.progressSinceLastNudge = false)
    (grace : st.idleSinceLastNudgeSeconds ≥ cfg.nudgeGraceSeconds)
    (exhausted : st.consecutiveNudges ≥ cfg.maxNudges)
    (cap : st.handoverRestarts < cfg.maxHandoverRestarts) :
    decideStallAction cfg st = .handoverRestart ∧
    (applyAction .handoverRestart st).consecutiveNudges = 0 ∧
    (applyAction .handoverRestart st).handoverRestarts = st.handoverRestarts + 1 ∧
    (applyAction .handoverRestart st).sessionMode = .fresh ∧
    (applyAction .handoverRestart st).restartPrompt = .handoverSynthesized ∧
    (applyAction .rerun st).restartPrompt = .original := by
  have ne : ¬ nudgeEligible cfg st := by simp [nudgeEligible]; omega
  simp [decideStallAction, enabled, positive, progress, Nat.not_lt_of_ge grace, ne, cap, applyAction]

theorem pre_threshold_and_pre_grace_preserve_none (cfg : StallConfig) (st : StallState) :
    (st.consecutiveNudges = 0 → st.idleSeconds < cfg.stallThresholdSeconds →
      decideStallAction cfg st = .none) ∧
    (st.consecutiveNudges > 0 → st.progressSinceLastNudge = false →
      st.idleSinceLastNudgeSeconds < cfg.nudgeGraceSeconds → decideStallAction cfg st = .none) := by
  constructor
  · intro h t; simp [decideStallAction, h, t]
  · intro h p g; simp [decideStallAction, h, p, g]

theorem recovery_ready_exhaustion_fails_stalled (cfg : StallConfig) (st : StallState)
    (ready : recoveryReady cfg st) (ne : ¬ nudgeEligible cfg st)
    (cap : st.handoverRestarts ≥ cfg.maxHandoverRestarts) :
    decideStallAction cfg st = .failStalled := by
  rcases ready with ⟨enabled, ⟨positive, progress, grace⟩ | ⟨zero, threshold⟩⟩
  · simp [decideStallAction, enabled, positive, progress, Nat.not_lt_of_ge grace, ne, Nat.not_lt_of_ge cap]
  · simp [decideStallAction, enabled, zero, Nat.not_lt_of_ge threshold, ne, Nat.not_lt_of_ge cap]

theorem restart_cap_step (cfg : StallConfig) (st : StallState)
    (h : st.handoverRestarts ≤ cfg.maxHandoverRestarts) :
    (applyAction (decideStallAction cfg st) st).handoverRestarts ≤ cfg.maxHandoverRestarts := by
  generalize ha : decideStallAction cfg st = act
  cases act <;> simp_all [applyAction]
  all_goals unfold decideStallAction at ha
  all_goals repeat' split at ha
  all_goals simp_all <;> omega

theorem shared_restart_cap_invariant (cfg : StallConfig) (st : StallState) (n : Nat)
    (h : st.handoverRestarts = 0) :
    (trace cfg n st).handoverRestarts ≤ cfg.maxHandoverRestarts := by
  have bound (n : Nat) (s : StallState) (hs : s.handoverRestarts ≤ cfg.maxHandoverRestarts) :
      (trace cfg n s).handoverRestarts ≤ cfg.maxHandoverRestarts := by
    induction n generalizing s with
    | zero => exact hs
    | succ n ih => exact ih _ (restart_cap_step cfg s hs)
  apply bound
  simp [h]

end NokoSpec.Core.NodeStallWatchdog
