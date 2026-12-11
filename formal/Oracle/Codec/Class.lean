import Lean
namespace Oracle
open Lean
class OracleEncode (α : Type) where
  encode : α → Json
class OracleDecode (α : Type) where
  decode : Json → Except String α
class OracleCodec (α : Type) extends OracleEncode α, OracleDecode α
class NotOption (α : Type) : Prop where
  witness : True
end Oracle
