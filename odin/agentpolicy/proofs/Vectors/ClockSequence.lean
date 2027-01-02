import Agentpolicy
open Agentpolicy

def main : IO Unit := do
  let values : List UInt64 := [0, 1, 2, 299999, 300000, 18446744073709551614, 18446744073709551615]
  for start in values do
    for budget in values do
      for first in values do
        for second in values do
         for third in values do
          let one := sampleClockU64 start start first budget
          let two := match one with
            | none => none
            | some (last, _) => sampleClockU64 start last second budget
          let three := match two with
            | none => none
            | some (last, _) => sampleClockU64 start last third budget
          let (valid1, rem1) := match one with
            | none => (false, 0)
            | some (_, rem) => (true, rem.toNat)
          let (valid2, rem2) := match two with
            | none => (false, 0)
            | some (_, rem) => (true, rem.toNat)
          let (valid3, rem3) := match three with
            | none => (false, 0)
            | some (_, rem) => (true, rem.toNat)
          IO.println s!"{start.toNat} {budget.toNat} {first.toNat} {second.toNat} {third.toNat} {valid1} {rem1} {valid2} {rem2} {valid3} {rem3}"
