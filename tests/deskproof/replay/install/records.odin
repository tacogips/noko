package install

import "core:mem"
import dd "../../../../odin/desktopdelivery"

@(private)
round_trip :: proc(site: Site, label: string, value: $T, allocator: mem.Allocator,
                   encode: proc(T, mem.Allocator) -> ([]u8, dd.Error),
                   decode: proc([]u8) -> (T, dd.Error)) -> bool {
	bytes, encoded := encode(value, allocator)
	if !same(site, label, dd.Error.None, encoded) do return false
	defer delete(bytes, allocator)
	decoded, error := decode(bytes)
	if !same(site, label, dd.Error.None, error) ||
	   !same(site, label, value, decoded) { return false }
	canonical, reencoded := encode(decoded, allocator)
	if !same(site, label, dd.Error.None, reencoded) do return false
	defer delete(canonical, allocator)
	if !same(site, label, string(bytes), string(canonical)) do return false
	_, truncated := decode(bytes[:len(bytes)-1])
	if !same(site, label, dd.Error.Record, truncated) do return false
	extra, allocated := make([]u8, len(bytes) + 1, allocator)
	if allocated != nil do return fail(site, label, "trailing-byte fixture allocation", allocated)
	defer delete(extra, allocator)
	copy(extra, bytes)
	extra[len(bytes)] = 0
	_, trailing := decode(extra)
	return same(site, label, dd.Error.Record, trailing)
}

@(private)
check_records :: proc(site: Site, s: ^dd.Snapshot, allocator: mem.Allocator) -> bool {
	receipt := dd.Receipt{s.state, s.receipt_current, s.receipt_previous,
	                      s.receipt_transaction, s.receipt_review, s.resolution}
	if !round_trip(site, "codec.state", s.state, allocator, dd.encode_state, dd.decode_state) ||
	   !round_trip(site, "codec.receipt", receipt, allocator, dd.encode_receipt, dd.decode_receipt) { return false }
	return s.journal == {} ||
	       round_trip(site, "codec.journal", s.journal, allocator, dd.encode_journal, dd.decode_journal)
}

@(private)
check_record_bounds :: proc(site: Site, allocator: mem.Allocator) -> bool {
	too_long, allocated := make([]u8, dd.MAX_RECORD_BYTES + 1, allocator)
	if allocated != nil do return fail(site, "codec.oversize", "oversize fixture allocation", allocated)
	defer delete(too_long, allocator)
	_, state := dd.decode_state(too_long[:])
	_, receipt := dd.decode_receipt(too_long[:])
	_, journal := dd.decode_journal(too_long[:])
	return same(site, "schedule.max_changes", 12, dd.MAX_CHANGES) &&
	       same(site, "codec.state.oversize", dd.Error.Bounds, state) &&
	       same(site, "codec.receipt.oversize", dd.Error.Bounds, receipt) &&
	       same(site, "codec.journal.oversize", dd.Error.Bounds, journal)
}
