import Agentpolicy
open Agentpolicy

def main : IO Unit := do
  let values : List UInt32 := [0, 1, 2, 4095, 4096, 4294967294, 4294967295]
  for used in values do
    for cap in values do
      let (result, ok) := checkedAddU32 used 1 cap
      IO.println s!"{used.toNat} {cap.toNat} {ok} {result.toNat}"
