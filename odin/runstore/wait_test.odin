#+test
package runstore

// Wire tags and canonical slots of the durable question records. Semantic
// replay of impossible histories is covered by runstate and the host suite.

import "core:testing"
import rs "../runstate"

@(test)
wait_tags_round_trip_and_stay_canonical :: proc(t: ^testing.T) {
	h := rs.Header{identity = {run_id = 9}, limit = 4, deadline_ms = 10}
	h.identity.definition[0], h.identity.policy[0] = 1, 2
	key := rs.Key{identity = h.identity, ticket = {run_id = 9, serial = 3, step = 1, wave = 1, item = 1}, attempt = 3}
	ops := [3]rs.Operation{.Park, .Answer_True, .Answer_False}
	for op, i in ops {
		r := rs.Record{identity = h.identity, expected = 4, revision = 5, now_ms = 1, event = {op = op, key = key}}
		body := write_record_body(r)
		testing.expect_value(t, body[96], u8(7 + i))
		got, ok := read_record_body(body[:])
		testing.expect(t, ok && got == r)
		testing.expect(t, canonical_record_slots(r, h, 5))
		bad := r
		bad.event.key = {}
		testing.expect(t, !canonical_record_slots(bad, h, 5))
		bad = r
		bad.event.outcome = .Success
		testing.expect(t, !canonical_record_slots(bad, h, 5))
		bad = r
		bad.event.reason = .Cancel
		testing.expect(t, !canonical_record_slots(bad, h, 5))
		bad = r
		bad.event.key.attempt = 9 // beyond 2*(revision-1)
		testing.expect(t, !canonical_record_slots(bad, h, 5))
	}
	// The original tags keep their bytes.
	old := rs.Record{identity = h.identity, expected = 4, revision = 5, event = {op = .Recover}}
	body := write_record_body(old)
	testing.expect_value(t, body[96], u8(6))
	// Tag 10 is corrupt even with every other field valid.
	body[96] = 10
	_, ok := read_record_body(body[:])
	testing.expect(t, !ok)
}

@(test)
wait_key_bytes_match_the_record_layout :: proc(t: ^testing.T) {
	key := rs.Key{identity = {run_id = 9}, ticket = {run_id = 9, serial = 3, step = 1, wave = 1, item = 1}, attempt = 3}
	key.identity.definition[0], key.identity.policy[0] = 1, 2
	bytes := key_bytes(key)
	r := rs.Record{event = {op = .Park, key = key}}
	body := write_record_body(r)
	for i in 0 ..< KEY_BYTES {
		testing.expect_value(t, bytes[i], body[97 + i])
	}
}
