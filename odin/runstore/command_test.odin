#+test
package runstore

import "core:testing"
import rs "../runstate"

@(private = "file")
rehash :: proc(bytes: []u8) {
	digest := hash_bytes(bytes[:112])
	copy(bytes[112:], digest[:])
}

@(test)
command_header_is_version_four_and_only_the_journal_readers_take_it :: proc(t: ^testing.T) {
	h := win_header()
	h.commands = true
	enc, ok := encode_header(h)
	testing.expect(t, ok && enc[8] == 4 && enc[9] == 0)
	testing.expect_value(t, string(enc[:8]), "NOKORUN1")
	back, contract, good := decode_header_any(enc[:])
	testing.expect(t, good && contract == .V1 && back == h)
	// The strict readers and the window reader refuse it.
	_, strict := decode_header(enc[:])
	testing.expect(t, !strict)
	_, _, image := decode_image_header(enc[:])
	testing.expect(t, !image)
	// One flipped byte fails the digest.
	flipped := enc
	flipped[20] ~= 1
	_, _, good = decode_header_any(flipped[:])
	testing.expect(t, !good)
	// A rehashed version one header of the same run is the passing control.
	plain := enc
	plain[8] = 1
	rehash(plain[:])
	back, strict = decode_header(plain[:])
	testing.expect(t, strict && !back.commands)
}

@(test)
versions_are_never_mixed_with_the_command_flag :: proc(t: ^testing.T) {
	h := win_header()
	h.commands = true
	_, ok := encode_header(h, .V2)
	testing.expect(t, !ok)
	_, ok = encode_window_header(h)
	testing.expect(t, !ok)
	watched := h
	watched.monitored, watched.stall_ms = true, 5
	_, ok = encode_header(watched)
	testing.expect(t, !ok)
	// Version four under the version two magic is nothing.
	enc, _ := encode_header(h)
	copy(enc[:8], "NOKORUN2")
	rehash(enc[:])
	_, _, good := decode_header_any(enc[:])
	testing.expect(t, !good)
}

@(test)
failure_evidence_needs_the_command_flag_and_one_closure :: proc(t: ^testing.T) {
	key := rs.Key{ticket = {serial = 1}, attempt = 1}
	record := rs.Record{event = {op = .Complete, key = key, outcome = .Failed}, closed_count = 1}
	record.closed[0] = {ticket = key.ticket, attempt = 1, disposition = .Failure, output = {size = 2, hash = {0 = 1}}}
	h := rs.Header{commands = true}
	testing.expect(t, command_evidence(record, h, 0))
	testing.expect(t, !command_evidence(record, {}, 0))
	record.event.outcome = .Lost
	testing.expect(t, !command_evidence(record, h, 0))
	record.event.outcome = .Failed
	record.closed[0].attempt = 2
	testing.expect(t, !command_evidence(record, h, 0))
	record.closed[0].attempt = 1
	record.closed[1] = record.closed[0]
	record.closed_count = 2
	testing.expect(t, !command_evidence(record, h, 0))
}
