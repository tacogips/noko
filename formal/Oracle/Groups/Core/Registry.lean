import Oracle.Groups.Core.LoopConvergence
import Oracle.Groups.Core.CacheBoundIO
import Oracle.Groups.Core.MemorySearch
import Oracle.Groups.Core.DistributedLeaseFence
import Oracle.Groups.Core.SpecialistStore
import Oracle.Groups.Core.SessionStore
import Oracle.Groups.Core.NestedFanout
import Oracle.Groups.Core.RunnerCore
import Oracle.Groups.Core.LoopPolicy
import Oracle.Groups.Core.NodeStallWatchdog
import Oracle.Groups.Core.WorkflowGraph
import Oracle.Groups.Core.WorkflowValidate
import Oracle.Groups.Core.Eval

namespace Oracle.Groups.Core
open Lean Oracle
private def obj := Json.mkObj
private def s := Json.str
private def state (pending accepted : Bool) (count : String) : Json :=
  obj [("hasPendingRoute", toJson pending), ("hasAcceptedOutput", toJson accepted), ("adapterDispatches", s count)]

def entries : List OracleEntry := LoopConvergence.entries ++ CacheBoundIO.entries ++ MemorySearch.entries ++ NodeStallWatchdog.entries ++ WorkflowGraph.entries ++ WorkflowValidate.entries ++ RunnerCore.entries ++ LoopPolicy.entries ++ DistributedLeaseFence.entries ++ SessionStore.entries ++ NestedFanout.entries ++ SpecialistStore.entries ++ [
  ⟨"Core.NestedFanout", "canSettleLocalBoundary", ``NokoSpec.Core.NestedFanout.canSettleLocalBoundary, canSettleLocalBoundary,
    [(obj [("atJoinStep", toJson true), ("innerHandoffsDelivered", toJson ([true] : List Bool))], toJson true),
     (obj [("atJoinStep", toJson false), ("innerHandoffsDelivered", toJson ([] : List Bool))], toJson false),
     (obj [("atJoinStep", toJson true), ("innerHandoffsDelivered", toJson ([false] : List Bool))], toJson false)]⟩,
  ⟨"Core.DistributedLeaseFence", "validExports", ``NokoSpec.Core.DistributedLeaseFence.validExports, validExports,
    [(obj [("success", toJson true), ("typed", toJson true), ("artifacts", toJson (["1"] : List String)), ("requested", toJson (["1"] : List String))], toJson true),
     (obj [("success", toJson false), ("typed", toJson true), ("artifacts", toJson (["1"] : List String)), ("requested", toJson ([] : List String))], toJson false),
     (obj [("success", toJson true), ("typed", toJson true), ("artifacts", toJson ([] : List String)), ("requested", toJson (["1"] : List String))], toJson false)]⟩,
  ⟨"Core.NestedFanout", "waveEligible", ``NokoSpec.Core.NestedFanout.waveEligible, waveEligible,
    [(obj [("ws", .arr #[])], toJson true),
     (obj [("ws", .arr #[obj [("fenced", toJson true), ("pinned", toJson true)]])], toJson false)]⟩,
  ⟨"Core.NestedFanout", "effectiveBudget", ``NokoSpec.Core.NestedFanout.effectiveBudget, effectiveBudget, [(obj [("max", s "3"), ("epoch", s "2")], s "9")]⟩,
  ⟨"Core.LoopConvergence", "sameSet", ``NokoSpec.Core.LoopConvergence.sameSet, sameSet, [(obj [("a", toJson (["x", "y"] : List String)), ("b", toJson (["y", "x"] : List String))], toJson true), (obj [("a", toJson (["x"] : List String)), ("b", toJson ([] : List String))], toJson false)]⟩,
  ⟨"Core.SessionStore", "currentGeneration", ``NokoSpec.Core.SessionStore.currentGeneration, currentGeneration, [(obj [], s "14")]⟩,
  ⟨"Core.SessionStore", "registeredSources", ``NokoSpec.Core.SessionStore.registeredSources, registeredSources, [(obj [], toJson (["2", "3", "9", "10", "11", "12", "13"] : List String))]⟩,
  ⟨"Core.LoopConvergence", "shouldRedirectToReserve", ``NokoSpec.Core.LoopConvergence.shouldRedirectToReserve, shouldRedirect, [(obj [("remainingBudget", s "1"), ("corridorLen", s "3")], toJson true), (obj [("remainingBudget", s "5"), ("corridorLen", s "3")], toJson false)]⟩,
  ⟨"Core.SpecialistStore", "clampBackoff", ``NokoSpec.Core.SpecialistStore.clampBackoff, clampBackoff, [(obj [("secs", s "5")], s "5"), (obj [("secs", s "100")], s "60"), (obj [("secs", s "0")], s "1")]⟩,
  ⟨"Core.LoopConvergence", "terminalReserve", ``NokoSpec.Core.LoopConvergence.terminalReserve, terminalReserve, [(obj [("corridorLen", s "0")], s "3"), (obj [("corridorLen", s "5")], s "5")]⟩,
  ⟨"Core.DistributedLeaseFence", "canClaim", ``NokoSpec.Core.DistributedLeaseFence.canClaim, canClaim, [(obj [("activeCount", s "1"), ("capacity", s "2")], toJson true), (obj [("activeCount", s "2"), ("capacity", s "2")], toJson false)]⟩]
end Oracle.Groups.Core
