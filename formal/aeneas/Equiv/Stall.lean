import NokoRunner
import NokoSpec.Core.NodeStallWatchdog

/-! The checks below cover the axiom-free early exits and delivery decisions.
The remaining stall paths depend on an opaque external strategy equality;
workflow resolution depends on opaque iterator/string operations. -/
open Aeneas Aeneas.Std

private def actionCode (a : noko_runner.stall.decision.StallAction) : Nat :=
  match a with
  | .None => 0 | .ResetNudges => 1 | .Nudge => 2 | .Rerun => 3
  | .HandoverRestart => 4 | .FailStalled => 5
private def modelActionCode (a : NokoSpec.Core.NodeStallWatchdog.StallAction) : Nat :=
  match a with
  | .none => 0 | .resetNudges => 1 | .nudge => 2 | .rerun => 3
  | .handoverRestart => 4 | .failStalled => 5
private def actionResult (r : Result noko_runner.stall.decision.StallAction) : Option Nat :=
  match r.match with | .ok a => some (actionCode a) | _ => none
private def cfg (enabled : Bool) : noko_runner.noko_workflow.model.policy.ResolvedStallPolicy :=
  ⟨enabled, 30#u64, 180#u64, 90#u64, .Nudge, "", 2#u32, 2#u32, ""⟩
private def state (nudges restarts : U32) (progress : Bool) : noko_runner.stall.decision.StallState :=
  ⟨0#u64, 0#u64, nudges, restarts, true, progress⟩
private def mc (enabled : Bool) : NokoSpec.Core.NodeStallWatchdog.StallConfig :=
  ⟨enabled, 30, 180, 90, .nudge, 2, 2⟩
private def ms (nudges restarts : Nat) (progress : Bool) : NokoSpec.Core.NodeStallWatchdog.StallState :=
  ⟨0, 0, nudges, restarts, true, progress, .reuse, .original⟩
example : actionResult (noko_runner.stall.decision.decide_stall_action (cfg false) (state 0#u32 0#u32 false)) =
  some (modelActionCode (NokoSpec.Core.NodeStallWatchdog.decideStallAction (mc false) (ms 0 0 false))) := by rfl
example : actionResult (noko_runner.stall.decision.decide_stall_action (cfg true) (state 1#u32 0#u32 true)) =
  some (modelActionCode (NokoSpec.Core.NodeStallWatchdog.decideStallAction (mc true) (ms 1 0 true))) := by rfl
example : actionResult (noko_runner.stall.decision.decide_stall_action (cfg true) (state 0#u32 0#u32 false)) =
  some (modelActionCode (NokoSpec.Core.NodeStallWatchdog.decideStallAction (mc true) (ms 0 0 false))) := by rfl
#guard actionResult (noko_runner.stall.decision.decide_delivery_failure_action (cfg true) (state 0#u32 0#u32 false) true) ==
  some (modelActionCode (NokoSpec.Core.NodeStallWatchdog.decideDeliveryFailureAction (mc true) (ms 0 0 false) true))
#guard actionResult (noko_runner.stall.decision.decide_delivery_failure_action (cfg true) (state 0#u32 2#u32 false) false) ==
  some (modelActionCode (NokoSpec.Core.NodeStallWatchdog.decideDeliveryFailureAction (mc true) (ms 0 2 false) false))
#guard actionResult (noko_runner.stall.decision.decide_delivery_failure_action (cfg true) (state 1#u32 0#u32 false) false) ==
  some (modelActionCode (NokoSpec.Core.NodeStallWatchdog.decideDeliveryFailureAction (mc true) (ms 1 0 false) false))
#guard actionResult (noko_runner.stall.decision.decide_delivery_failure_action (cfg true) (state 0#u32 0#u32 false) false) ==
  some (modelActionCode (NokoSpec.Core.NodeStallWatchdog.decideDeliveryFailureAction (mc true) (ms 0 0 false) false))
