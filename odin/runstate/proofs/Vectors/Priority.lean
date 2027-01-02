import Runstate
open Runstate

def identity : Identity := ⟨1,1,2⟩

def entry (serial last : Nat) (launched : Bool) : ActiveEntry :=
  let k : Key := ⟨identity, ⟨1,serial,1,1,serial-2⟩, serial⟩
  if launched then ⟨k, .dispatched, serial+3, some (serial+5), some last⟩
  else ⟨k, .reserved, serial+3, none, none⟩

def main : IO Unit := do
  for start in [0,18446744073709551575] do
    for delay in [0,1,5,10,40] do
      for dt in [0,9,10,11,12,14,15,16,39,40] do
        for flags in [:32] do
          let a := entry 2 (start+8) (flags%2 == 1)
          let b := entry 3 (start+10) (flags/2%2 == 1)
          let s := { kernelInit identity 4 start 40 delay with
                     lastTime := start+10, active := [b,a], rev := 9 }
          let cmd := if flags/8%2 == 1 then Command.stop .clockLost
                     else if flags/16 == 1 then Command.recover else Command.poll
          let action : KernelAction := ⟨identity,9,start+dt,flags/4%2 == 1,cmd⟩
          let (code, serial) := match decidePriority s action with
            | .proceed => (0,0)
            | .cancelled => (1,0)
            | .timeout => (2,0)
            | .stalled e => (3,e.key.ticket.serial)
            | .ambiguous => (4,0)
          IO.println s!"{start} {delay} {dt} {flags} {code} {serial}"
