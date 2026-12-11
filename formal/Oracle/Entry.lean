import Oracle.Codec.Instances
import NokoSpec

namespace Oracle
open Lean

structure OracleEntry where
  module : String
  fn : String
  constName : Name
  handler : Json → Except String Json
  examples : List (Json × Json)

def decodeNat64 := Codec.u64

end Oracle
