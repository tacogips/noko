import Oracle.Groups.Core.Codecs.MemorySearch

namespace Oracle.Groups.Core.MemorySearch
open Lean Oracle NokoSpec.Core.MemorySearch

private def chargeHandler (j : Json) : Except String Json := do
  Codec.object ["remainingRows", "remainingBytes", "rowCap", "rowBytes"] j
  let rows ← Codec.u64 (← j.getObjVal? "remainingRows")
  let bytes ← Codec.u64 (← j.getObjVal? "remainingBytes")
  let cap ← Codec.u64 (← j.getObjVal? "rowCap")
  let size ← Codec.u64 (← j.getObjVal? "rowBytes")
  return Codecs.optionalPair (charge rows bytes cap size)

private def args (rows bytes cap size : String) : Json := Json.mkObj
  [("remainingRows", toJson rows), ("remainingBytes", toJson bytes),
   ("rowCap", toJson cap), ("rowBytes", toJson size)]

def entries : List OracleEntry := [
  -- One row of four bytes consumes one row and four bytes; no rows rejects even an empty row.
  ⟨"Core.MemorySearch", "charge", ``NokoSpec.Core.MemorySearch.charge, chargeHandler,
    [(args "2" "10" "5" "4", .arr #[toJson "1", toJson "6"]),
     (args "0" "10" "5" "0", .null)]⟩]
end Oracle.Groups.Core.MemorySearch
