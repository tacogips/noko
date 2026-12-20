package pdfcli

import scalar "../../vendor/odin-pdf/scalar"

// Commit whole scalars within both room and destination capacity. Invalid
// surrogate halves are replaced; the returned counts describe only committed data.
take_utf8 :: proc "contextless" (units: []u16, room: u64, dst: []u8) -> (n: int, used: int, cut: bool) {
 state, status := scalar.take_utf8(units, .Replace, room, dst)
 return state.bytes, state.units, status == .Cut
}
