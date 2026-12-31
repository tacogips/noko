#+build darwin
package approval

import "core:bytes"
import "core:fmt"
import "core:mem"
import dd "../../../../odin/desktopdelivery"

@(private)
check_record :: proc(s: Site, field: string, value: $T,
                     encode: proc(T, mem.Allocator) -> ([]u8, dd.Error),
                     decode: proc([]u8) -> (T, dd.Error)) -> bool {
	allocator := context.allocator
	raw, err := encode(value, allocator)
	if !same(s, field, dd.Error.None, err) {return false}
	defer delete(raw, allocator)
	if len(raw) == 0 || len(raw) > dd.MAX_RECORD_BYTES {
		return fail(s, field, "nonempty bounded record", len(raw))
	}
	decoded, decoded_err := decode(raw)
	if !same(s, fmt.tprintf("%s.decode", field), dd.Error.None, decoded_err) ||
	   !same(s, fmt.tprintf("%s.roundTrip", field), value, decoded) {return false}
	canonical, canonical_err := encode(decoded, allocator)
	if !same(s, fmt.tprintf("%s.reencode", field), dd.Error.None, canonical_err) {return false}
	defer delete(canonical, allocator)
	if !bytes.equal(raw, canonical) {return fail(s, fmt.tprintf("%s.canonical", field), raw, canonical)}
	_, short_err := decode(raw[:len(raw)-1])
	padded, alloc_err := make([]u8, dd.MAX_RECORD_BYTES + 1, allocator)
	if alloc_err != nil {return fail(s, fmt.tprintf("%s.allocate", field), "oversize buffer", alloc_err)}
	defer delete(padded, allocator)
	copy(padded, raw)
	_, trailing_err := decode(padded[:len(raw)+1])
	_, bounds_err := decode(padded)
	return same(s, fmt.tprintf("%s.truncated", field), dd.Error.Record, short_err) &&
		same(s, fmt.tprintf("%s.trailing", field), dd.Error.Record, trailing_err) &&
		same(s, fmt.tprintf("%s.oversize", field), dd.Error.Bounds, bounds_err)
}

@(private)
check_records :: proc(s: Site, snapshot: dd.Snapshot) -> bool {
	receipt := dd.Receipt{
		state = snapshot.state, current = snapshot.receipt_current, previous = snapshot.receipt_previous,
		transaction = snapshot.receipt_transaction, review = snapshot.receipt_review, resolution = snapshot.resolution,
	}
	return check_record(s, "receipt.state", snapshot.state, dd.encode_state, dd.decode_state) &&
		check_record(s, "receipt", receipt, dd.encode_receipt, dd.decode_receipt) &&
		(snapshot.journal == {} || check_record(s, "journal", snapshot.journal, dd.encode_journal, dd.decode_journal))
}
