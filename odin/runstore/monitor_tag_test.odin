#+test
package runstore

import "core:testing"
import rs "../runstate"

// Legacy tags 0..9 keep their meaning, Replace_Reserve is 12 and the reserved
// gap 10, 11 never decodes. Every other byte stays corrupt.
@(test)
operation_wire_tags_are_strict :: proc(t: ^testing.T) {
	testing.expect(t, u8(rs.Operation.Park) == 7 && u8(rs.Operation.Answer_True) == 8 && u8(rs.Operation.Answer_False) == 9)
	testing.expect(t, u8(rs.Operation.Replace_Reserve) == 12)
	body: [1042]u8
	for value in 0 ..< 256 {
		candidate := body
		candidate[96] = u8(value)
		got, ok := read_record_body(candidate[:])
		want := value <= 9 || value == 12
		testing.expect(t, ok == want)
		if ok {testing.expect(t, u8(got.event.op) == u8(value))}
	}
}

// Every one of the 256 tag bytes decodes under both contracts exactly as the
// approved models say. V1 keeps tags 0..9 and 12. V2 keeps 0..9, 10 and 11.
@(test)
operation_wire_tags_are_exact_per_contract :: proc(t: ^testing.T) {
	body: [1042]u8
	for contract in ([2]Contract{.V1, .V2}) {
		for value in 0 ..< 256 {
			candidate := body
			candidate[96] = u8(value)
			got, ok := read_record_body(candidate[:], contract)
			want: bool
			switch contract {
			case .V1: want = value <= 9 || value == 12
			case .V2: want = value <= 11
			}
			testing.expect(t, ok == want)
			if ok {testing.expect(t, u8(got.event.op) == u8(value))}
		}
	}
	short: [1041]u8
	for contract in ([2]Contract{.V1, .V2}) {
		_, ok := read_record_body(short[:], contract)
		testing.expect(t, !ok)
	}
}
