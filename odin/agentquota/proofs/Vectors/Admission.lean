import Agentquota
open Agentquota

def label : BeginCode → String
  | .ok => "Ok"
  | .invalid => "Invalid"
  | .denied => "Denied"
  | .unsupported => "Unsupported"
  | .clockError => "Clock_Error"
  | .expiredGrant => "Expired_Grant"
  | .exhausted => "Exhausted"

def main : IO Unit := do
  for r in allRoutes do
    for src in allSources do
      for transport in [Transport.response, .process] do
        for i in List.range 14 do
          let key := Key.mk r (if i == 0 then 0 else 1) (if i == 1 then 0 else 1) src transport
          let budget := if i == 2 then 0 else if i == 3 then 30001 else if i == 4 then 1 else 30000
          let req := Request.mk key (if i == 5 then 0 else 7) budget (if i == 6 then 86400001 else 86400000)
          let granted := if i == 7 then {key with account := 2} else key
          let grant := Grant.mk granted (if i == 8 then 6 else 7) 10 (i != 9)
          let verdict := admitBegin req grant (i != 10) (if i == 11 then 10 else 9)
            (if i == 11 || i == 12 then U64_MAX else U64_MAX - 1)
          IO.println (label verdict)
