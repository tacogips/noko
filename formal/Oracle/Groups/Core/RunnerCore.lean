import Oracle.Entry
import Oracle.Groups.Core.Eval
import Oracle.Groups.Core.Codecs.RunnerCore

namespace Oracle.Groups.Core.RunnerCore
open Lean Oracle NokoSpec.Core.RunnerCore

private def preferCandidateHandler (j : Json) : Except String Json := do
  Codec.object ["excess", "current", "candidate"] j
  let excess ← Codec.u64 (← j.getObjVal? "excess")
  let current ← Codec.optional Codec.u64 (← j.getObjVal? "current")
  let candidate ← Codec.u64 (← j.getObjVal? "candidate")
  return Codec.encodeOptional Codec.encodeU64 (preferCandidate excess current candidate)

private def raceHandler (j : Json) : Except String Json := do
  Codec.object ["parentCancelled", "supervisorExpired", "normalCompleted", "watchdogClaimed"] j
  let pc ← j.getObjValAs? Bool "parentCancelled"
  let se ← j.getObjValAs? Bool "supervisorExpired"
  let nc ← j.getObjValAs? Bool "normalCompleted"
  let wc ← j.getObjValAs? Bool "watchdogClaimed"
  return Codecs.raceOutcome (resolveOutcomeRace pc se nc wc)

private def raceArgs (pc se nc wc : Bool) : Json := Json.mkObj
  [("parentCancelled", toJson pc), ("supervisorExpired", toJson se),
   ("normalCompleted", toJson nc), ("watchdogClaimed", toJson wc)]

private def obj := Json.mkObj
private def s := Json.str
private def state (pending accepted : Bool) (count : String) : Json :=
  obj [("hasPendingRoute", toJson pending), ("hasAcceptedOutput", toJson accepted), ("adapterDispatches", s count)]

private def recursiveHandler (kind : Nat) (j : Json) : Except String Json := do
  if kind == 0 then Codec.object ["candidates"] j
  else if kind == 1 || kind == 2 then Codec.object ["budget", "totalBytes", "candidates"] j
  else if kind == 3 then Codec.object ["budget", "fuel", "totalBytes", "candidates"] j
  else Codec.object ["budget", "n", "e"] j
  if kind == 4 then
    let b ← Codec.u64 (← j.getObjVal? "budget")
    let n ← Codec.u64 (← j.getObjVal? "n")
    let e ← Codec.u64 (← j.getObjVal? "e")
    return Codec.encodeU64 (Oracle.Groups.Core.evalRunSteps b n e)
  let cs ← Codecs.candidates (← j.getObjVal? "candidates")
  if kind == 0 then return Codec.encodeU64 (totalReducibleBytes cs)
  let b ← Codec.u64 (← j.getObjVal? "budget")
  let t ← Codec.u64 (← j.getObjVal? "totalBytes")
  if kind == 1 then return Codecs.optionalNat (spillStep b t cs)
  if kind == 2 then return Codecs.natPair (compactPrompt b t cs)
  let fuel ← Codec.u64 (← j.getObjVal? "fuel")
  return Codecs.natPair (Oracle.Groups.Core.evalCompactFuel b fuel t cs)
private def nums (xs : List String) : Json := toJson xs
private def compArgs (fuel : Option String) (cs : List String) : Json :=
  obj ([("budget", s "10000"), ("totalBytes", s "20000"), ("candidates", nums cs)] ++
    match fuel with | none => [] | some f => [("fuel", s f)])
private def runArgs (b n e : String) : Json := obj [("budget", s b), ("n", s n), ("e", s e)]

def entries : List OracleEntry := [
  -- 8192 contributes 7936 bytes; 100 contributes zero, and an empty list totals zero.
  -- oracle-recursion: STRUCT; bound: candidates.length; proof: structural
  ⟨"Core.RunnerCore", "totalReducibleBytes", ``NokoSpec.Core.RunnerCore.totalReducibleBytes, recursiveHandler 0,
    [(obj [("candidates", nums ["8192", "100"])], s "7936"), (obj [("candidates", nums [])], s "0")]⟩,
  -- 8192 is eligible and 100 is not; a lone 100 yields none.
  -- oracle-recursion: STRUCT; bound: candidates.length; proof: structural
  ⟨"Core.RunnerCore", "spillStep", ``NokoSpec.Core.RunnerCore.spillStep, recursiveHandler 1,
    [(compArgs none ["8192", "100"], s "8192"), (compArgs none ["100"], .null)]⟩,
  -- One eligible candidate reduces 20000 by 7936; 100 alone cannot spill.
  -- oracle-recursion: STRUCT; bound: candidates.length; proof: structural
  ⟨"Core.RunnerCore", "compactPrompt", ``NokoSpec.Core.RunnerCore.compactPrompt, recursiveHandler 2,
    [(compArgs none ["8192", "100"], .arr #[s "12064", s "1"]),
     (compArgs none ["100"], .arr #[s "20000", s "0"])]⟩,
  -- Excess 10000 selects 8192 (reduction 7936); 100 is ineligible. Zero fuel stops immediately.
  -- oracle-recursion: CLAMP; bound: candidates.length; proof: evalCompactFuel_eq
  ⟨"Core.RunnerCore", "compactFuel", ``NokoSpec.Core.RunnerCore.compactFuel, recursiveHandler 3,
    [(compArgs (some "18446744073709551615") ["8192", "100"], .arr #[s "12064", s "1"]),
     (compArgs (some "0") ["8192", "100"], .arr #[s "20000", s "0"])]⟩,
  -- Steps saturate at budget 5; two increments from 1 yield 3; an already exceeded budget stays 7.
  -- oracle-recursion: CLOSED; bound: constant; proof: evalRunSteps_eq
  ⟨"Core.RunnerCore", "runSteps", ``NokoSpec.Core.RunnerCore.runSteps, recursiveHandler 4,
    [(runArgs "5" "18446744073709551615" "0", s "5"), (runArgs "5" "2" "1", s "3"),
     (runArgs "3" "4" "7", s "7")]⟩,
  -- RunnerCore.lean:35: cancellation has priority; all false yields pending.
  ⟨"Core.RunnerCore", "resolveOutcomeRace", ``NokoSpec.Core.RunnerCore.resolveOutcomeRace, raceHandler,
    [(raceArgs true true true true, toJson "parentCancel"),
     (raceArgs false false false false, toJson "pending")]⟩,
  -- RunnerCore.lean:57: a staged accepted output preserves state; otherwise increment dispatches.
  ⟨"Core.RunnerCore", "replayOrDispatch", ``NokoSpec.Core.RunnerCore.replayOrDispatch, Oracle.Groups.Core.replayOrDispatch,
    [(obj [("st", state true true "0")], state true true "0"),
     (obj [("st", state false true "0")], state false true "1")]⟩,
  -- RunnerCore.lean:5: absent override gives max 1 (0+0); present override returns 5.
  ⟨"Core.RunnerCore", "effectiveBudget", ``NokoSpec.Core.RunnerCore.effectiveBudget, Oracle.Groups.Core.runnerBudget,
    [(obj [("cliMaxSteps", .null), ("stepCount", s "0"), ("maxLoop", s "0")], s "1"),
     (obj [("cliMaxSteps", s "5"), ("stepCount", s "7"), ("maxLoop", s "2")], s "5")]⟩,
  -- RunnerCore.lean:8: 1 < 3 increments to 2, while 1 < 1 is false.
  ⟨"Core.RunnerCore", "stepRun", ``NokoSpec.Core.RunnerCore.stepRun, Oracle.Groups.Core.stepRun,
    [(obj [("budget", s "3"), ("executed", s "1")], s "2"),
     (obj [("budget", s "1"), ("executed", s "1")], s "1")]⟩,
  -- RunnerCore.lean:70: subtract 256, saturating at zero; 4096 - 256 = 3840.
  ⟨"Core.RunnerCore", "spillReduction", ``NokoSpec.Core.RunnerCore.spillReduction, Oracle.Groups.Core.spillReduction,
    [(obj [("candidate", s "100")], s "0"), (obj [("candidate", s "4096")], s "3840")]⟩,
  -- RunnerCore.lean:145: 300 is below 4096; 4096 reduces by 256.
  ⟨"Core.RunnerCore", "reducibleBytes", ``NokoSpec.Core.RunnerCore.reducibleBytes, Oracle.Groups.Core.reducibleBytes,
    [(obj [("candidate", s "300")], s "0"), (obj [("candidate", s "4096")], s "3840")]⟩,
  -- RunnerCore.lean:74: 4096 meets the eligibility threshold, so it replaces none;
  -- 4095 is below the threshold and leaves none unchanged, regardless of excess 100.
  ⟨"Core.RunnerCore", "preferCandidate", ``NokoSpec.Core.RunnerCore.preferCandidate, preferCandidateHandler,
    [(Json.mkObj [("excess", toJson "100"), ("current", .null), ("candidate", toJson "4096")], toJson "4096"),
     (Json.mkObj [("excess", toJson "100"), ("current", .null), ("candidate", toJson "4095")], .null)]⟩
]
end Oracle.Groups.Core.RunnerCore
