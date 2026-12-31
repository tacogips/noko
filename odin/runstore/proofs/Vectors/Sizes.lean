import Runstore

open Runstore

private def emit (r : UInt64) : IO Unit := do
  let size := checkedImageBytesU64 r
  IO.println s!"{r} {size.isSome} {size.getD 0}"

def main : IO Unit := do
  for n in [:4099] do
    emit n.toUInt64
  for n in [9223372036854775808, 18446744073709551614, 18446744073709551615] do
    emit n
