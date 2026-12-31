import Agentpolicy
open Agentpolicy

def main : IO Unit := do
  let values : List UInt64 := [0, 1, 2, 1048575, 1048576, 18446744073709551614, 18446744073709551615]
  for used in values do
    for n in values do
      for cap in values do
        let (result, ok) := checkedAddU64 used n cap
        IO.println s!"{used.toNat} {n.toNat} {cap.toNat} {ok} {result.toNat}"
