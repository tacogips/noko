#+test
package runstore

import "core:crypto/sha2"
import "core:testing"
import rs "../runstate"

@(private = "file")
header_of :: proc(monitored := false, commands := false, dynamic_items := false) -> rs.Header {
	h := rs.Header{identity = {run_id = 0x0102}, limit = 5, start_ms = 7, deadline_ms = 9, monitored = monitored,
		commands = commands, dynamic_items = dynamic_items}
	h.identity.definition[0], h.identity.policy[31] = 0xaa, 0xbb
	if monitored {h.stall_ms = 3}
	return h
}

// The 144 header bytes, laid out by hand.
@(private = "file")
vector :: proc(version, stall: u8) -> (out: [144]u8) {
	magic := "NOKORUN1"
	copy(out[:8], magic)
	out[8] = version
	out[10], out[11] = 0x40, 0x04 // 1088 bytes a frame
	out[12], out[13] = 0x02, 0x01
	out[20], out[83] = 0xaa, 0xbb
	out[84], out[88], out[96], out[104] = 5, 7, 9, stall
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, out[:112])
	sha2.final(&ctx, out[112:])
	return
}

@(test)
header_five_round_trips_and_old_headers_do_not_move :: proc(t: ^testing.T) {
	Row :: struct {header: rs.Header, version, stall: u8}
	rows := [?]Row{
		{header_of(), 1, 0},
		{header_of(monitored = true), 2, 3},
		{header_of(commands = true), 4, 0},
		{header_of(commands = true, dynamic_items = true), 5, 0},
	}
	for row in rows {
		encoded, ok := encode_header(row.header)
		testing.expectf(t, ok && encoded == vector(row.version, row.stall), "version %d bytes moved", row.version)
		decoded, contract, valid := decode_header_any(encoded[:])
		testing.expect(t, valid && contract == .V1 && decoded == row.header)
	}
	// Version five is a command header: no binding and no older reader takes it.
	five, ok := encode_header(rows[3].header)
	testing.expect(t, ok && five[8] == 5 && five[9] == 0)
	_, plain := decode_header(five[:])
	testing.expect(t, !plain)
	_, made := encode_header(header_of(dynamic_items = true))
	testing.expect(t, !made)
	_, second := encode_header(rows[3].header, .V2)
	testing.expect(t, !second)
}

@(private = "file")
key_of :: proc(h: rs.Header, item: u32) -> rs.Key {
	return {identity = h.identity, ticket = {run_id = h.identity.run_id, serial = 3, step = 1, wave = 1, item = item}, attempt = 1}
}

@(test)
wide_items_need_header_five :: proc(t: ^testing.T) {
	fixed := header_of(commands = true)
	wide := header_of(commands = true, dynamic_items = true)
	Item :: struct {item: u32, fixed, wide: bool}
	for row in ([?]Item{{7, true, true}, {8, false, true}, {253, false, true}, {254, false, false}}) {
		testing.expectf(t, canonical_key(key_of(fixed, row.item), fixed, 4) == row.fixed, "item %d under version 4", row.item)
		testing.expectf(t, canonical_key(key_of(wide, row.item), wide, 4) == row.wide, "item %d under version 5", row.item)
	}
	routed :: proc(h: rs.Header, n, c: u32) -> bool {
		key := rs.Key{identity = h.identity, ticket = {run_id = h.identity.run_id, serial = 1}, attempt = 1}
		record := rs.Record{identity = h.identity, expected = 3, revision = 4, event = {op = .Complete, key = key, outcome = .Success},
			has_route = true, route = {kind = .Fanout, worker = 1, join = 2, n = n, c = c}}
		return canonical_record_slots(record, h, 4)
	}
	Count :: struct {n, c: u32, fixed, wide: bool}
	for row in ([?]Count{{0, 1, false, true}, {1, 1, true, true}, {1, 2, false, true}, {8, 2, true, true},
		{9, 2, false, true}, {254, 2, false, true}, {255, 1, false, false}, {1, 0, false, false}, {4, 3, false, false}}) {
		testing.expectf(t, routed(fixed, row.n, row.c) == row.fixed, "n=%d c=%d under version 4", row.n, row.c)
		testing.expectf(t, routed(wide, row.n, row.c) == row.wide, "n=%d c=%d under version 5", row.n, row.c)
	}
}
