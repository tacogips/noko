import Agentpolicy
open Agentpolicy

def main : IO Unit := do
  let values : List UInt64 := [0, 1, 2, 299999, 300000, 18446744073709551614, 18446744073709551615]
  for start in values do
    for last in values do
      if start ≤ last then
        for now in values do
          for budget in values do
            let result := sampleClockU64 start last now budget
            let (valid, sampled, remaining) := match result with
              | none => (false, 0, 0)
              | some (sampled, rem) => (true, sampled.toNat, rem.toNat)
            IO.println s!"{start.toNat} {last.toNat} {now.toNat} {budget.toNat} {valid} {sampled} {remaining}"
