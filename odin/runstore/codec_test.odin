#+test
package runstore

import "core:testing"
import rs "../runstate"

@(test)
format_bounds_and_damage :: proc(t: ^testing.T) {
	h := rs.Header{identity = {run_id = 7}, limit = 1, deadline_ms = 10}
	h.identity.definition[0] = 1
	h.identity.policy[0] = 2
	encoded, ok := encode_header(h)
	testing.expect(t, ok)
	decoded, valid := decode_header(encoded[:])
	testing.expect(t, valid && decoded == h)
	for i in 0..<HEADER_BYTES {
		bad := encoded
		bad[i] ~= 1
		_, accepted := decode_header(bad[:])
		testing.expect(t, !accepted)
	}
	for i in 0..<HEADER_BYTES {
		_, accepted := decode_header(encoded[:i])
		testing.expect(t, !accepted)
	}
	_, zero := image_size(0)
	max, bounded := image_size(4096)
	_, over := image_size(4097)
	testing.expect(t, !zero && bounded && max == MAX_IMAGE_BYTES && !over)
	seal, made := encode_seal(1, {})
	revision, _, read := decode_seal(seal[:], 224)
	testing.expect(t, made && read && revision == 1)
	_, _, extra := decode_seal(seal[:], 225)
	testing.expect(t, !extra)
}

@(test)
seal_and_frame_independent_vectors :: proc(t: ^testing.T) {
	seal_hash := [32]u8{0x9a,0xc5,0xfe,0xea,0xc1,0x1b,0xc0,0xe0,0xfb,0xed,0x99,0xb7,0x3c,0x06,0x07,0x62,0x1c,0xdc,0x45,0xe0,0xe9,0x3d,0x80,0xc2,0x91,0x0f,0x51,0x1e,0x6e,0x75,0xdb,0x81}
	seal, ok := encode_seal(1, {})
	testing.expect(t, ok)
	for b, i in seal_hash {testing.expect(t, seal[48+i] == b)}
	for i in 0..<SEAL_BYTES {
		bad := seal
		bad[i] ~= 1
		_, _, accepted := decode_seal(bad[:], 224)
		testing.expect(t, !accepted)
	}
	frame_hash := [32]u8{0x62,0x16,0x37,0x8e,0x64,0xa2,0x94,0x25,0x36,0xcd,0x8a,0xb7,0xb1,0x7d,0xe5,0x74,0x5f,0xb1,0x79,0x69,0x11,0x05,0xaf,0xb7,0x00,0xba,0xba,0xf7,0x3d,0x1a,0xfd,0xb3}
	frame: [FRAME_BYTES]u8
	copy(frame[:8], transmute([]u8)string("NOKOREC1"))
	frame[8], frame[10], frame[11] = 1, 0x12, 0x04
	copy(frame[1056:], frame_hash[:])
	digest, valid := verify_frame_envelope(frame[:], {})
	testing.expect(t, valid && digest == frame_hash)
	for i in 0..<FRAME_BYTES {
		bad := frame
		bad[i] ~= 1
		_, accepted := verify_frame_envelope(bad[:], {})
		testing.expect(t, !accepted)
	}
	_, truncated := verify_frame_envelope(frame[:FRAME_BYTES-1], {})
	other: Digest
	other[0] = 1
	_, wrong_prior := verify_frame_envelope(frame[:], other)
	testing.expect(t, !truncated && !wrong_prior)
}

@(test)
head_comparison_precedence :: proc(t: ^testing.T) {
	stamp := Stamp{identity = {run_id = 7}, revision = 2}
	head := Summary{identity = stamp.identity, revision = 2}
	testing.expect(t, compare_head(stamp, head) == .None)
	head.revision = 3
	testing.expect(t, compare_head(stamp, head) == .Stale)
	head.identity.run_id = 8
	testing.expect(t, compare_head(stamp, head) == .Identity_Mismatch)
	head.identity = stamp.identity
	head.revision = stamp.revision
	head.digest[0] = 1
	testing.expect(t, compare_head(stamp, head) == .Stale)
}

@(test)
frame_construction_is_bounded_and_chained :: proc(t: ^testing.T) {
	body: [1042]u8
	body[0], body[1041] = 17, 42
	previous: Digest
	previous[0] = 9
	frame, digest, ok := encode_frame_envelope(body[:], previous)
	want := Digest{0xae,0x7d,0x31,0xf3,0x46,0x96,0xad,0xc8,0xfe,0x48,0x0d,0x88,0x9f,0xeb,0x5d,0xd5,0x3b,0xcf,0xfc,0x7d,0x6e,0xde,0xe7,0xbf,0xc0,0x78,0x55,0x26,0x17,0xb4,0x93,0x3b}
	verified, valid := verify_frame_envelope(frame[:], previous)
	testing.expect(t, ok && valid && digest == verified && digest == want)
	// The same vector from one span: the predecessor, then the digested bytes.
	chained: [CHAINED_BYTES]u8
	prior := previous
	copy(chained[:32], prior[:])
	copy(chained[32:], frame[:1056])
	joined, one := verify_frame_wire(frame[:], previous, "NOKOREC1", 1, chained[:])
	testing.expect(t, one && joined == want)
	for at in ([?]int{0, 31, 32, CHAINED_BYTES-1}) {
		bad := chained
		bad[at] ~= 1
		_, accepted := verify_frame_wire(frame[:], previous, "NOKOREC1", 1, bad[:])
		testing.expectf(t, !accepted, "byte %d", at)
	}
	_, cut := verify_frame_wire(frame[:], previous, "NOKOREC1", 1, chained[:CHAINED_BYTES-1])
	testing.expect(t, !cut)
	testing.expect(t, frame[14] == 17 && frame[1055] == 42)
	_, _, short := encode_frame_envelope(body[:1041], previous)
	oversized: [1043]u8
	_, _, long := encode_frame_envelope(oversized[:], previous)
	testing.expect(t, !short && !long)
	previous[0] = 10
	_, wrong := verify_frame_envelope(frame[:], previous)
	testing.expect(t, !wrong)
}

@(test)
record_component_wire_layout :: proc(t: ^testing.T) {
	key := rs.Key{identity = {run_id = 0x0102030405060708},
		ticket = {run_id = 9, serial = 10, step = 11, wave = 12, item = 13}, attempt = 14}
	key.identity.definition[0] = 0xaa
	key.identity.policy[31] = 0xbb
	bytes: [104]u8
	write_key(bytes[:], key)
	testing.expect(t, bytes[0] == 8 && bytes[7] == 1 && bytes[8] == 0xaa && bytes[71] == 0xbb)
	testing.expect(t, bytes[72] == 9 && bytes[80] == 10 && bytes[84] == 11 && bytes[88] == 12 && bytes[92] == 13 && bytes[96] == 14)
	testing.expect(t, read_key(bytes[:]) == key)
	ref := rs.Ref{size = 0x01020304}
	ref.hash[31] = 0xcc
	ref_bytes: [36]u8
	write_ref(ref_bytes[:], ref)
	testing.expect(t, ref_bytes[0] == 4 && ref_bytes[3] == 1 && ref_bytes[35] == 0xcc)
	testing.expect(t, read_ref(ref_bytes[:]) == ref)
}

// Recompute the checksum after changing fields: checksum verification alone
// must not admit structurally invalid metadata.
@(test)
valid_checksum_does_not_authorize_invalid_metadata :: proc(t: ^testing.T) {
	h := rs.Header{identity = {run_id = 7}, limit = 1, deadline_ms = 10}
	h.identity.definition[0], h.identity.policy[0] = 1, 2
	header, ok := encode_header(h)
	testing.expect(t, ok)
	bad_header := header
	for i in 12..<20 {bad_header[i] = 0}
	digest := hash_bytes(bad_header[:112])
	copy(bad_header[112:], digest[:])
	_, accepted := decode_header(bad_header[:])
	testing.expect(t, !accepted)

	seal, made := encode_seal(1, {})
	testing.expect(t, made)
	revisions := [3]u64{0, 4097, ~u64(0)}
	for revision in revisions {
		bad := seal
		put_le(bad[8:16], revision)
		hash := hash_bytes(bad[:48])
		copy(bad[48:], hash[:])
		_, _, valid := decode_seal(bad[:], 224)
		testing.expect(t, !valid)
	}
	_, too_large := image_size(~u64(0))
	testing.expect(t, !too_large)
}

@(test)
receipt_terminal_components :: proc(t: ^testing.T) {
	receipt := rs.Receipt{ticket = {run_id = 9, serial = 3}, attempt = 7, revision = 12, disposition = .Failure, failure = .Stalled}
	receipt.output.size = 42
	receipt.output.hash[31] = 0xab
	bytes: [78]u8
	write_receipt(bytes[:], receipt)
	got, ok := read_receipt(bytes[:])
	testing.expect(t, ok && got == receipt && bytes[40] == 2 && bytes[77] == 6)
	bytes[40] = 255
	_, ok = read_receipt(bytes[:])
	testing.expect(t, !ok)
	terminal := rs.Terminal{identity = {run_id = 9}, revision = 12, cause = .Stalled, used = 5, highest_attempt = 7, uncertain_count = 1}
	terminal.uncertain[0].attempt = 7
	terminal.sink.hash[31] = 0xcd
	encoded: [445]u8
	write_terminal(encoded[:], terminal)
	decoded, valid := read_terminal(encoded[:])
	testing.expect(t, valid && decoded == terminal && encoded[80] == 6 && encoded[441] == 1)
	encoded[441] = 3
	_, valid = read_terminal(encoded[:])
	testing.expect(t, !valid)
	_, valid = read_terminal(encoded[:444])
	testing.expect(t, !valid)
}

@(test)
record_body_components :: proc(t: ^testing.T) {
	r := rs.Record{identity = {run_id = 9}, expected = 1, revision = 2, now_ms = 17, event = {op = .Complete, outcome = .Success}, issued_count = 1, closed_count = 1, has_route = true, route = {kind = .Fanout, next = 3, worker = 4, join = 5, n = 6, c = 2}}
	r.issued[0].attempt = 8
	r.closed[0].revision = 2
	r.terminal.revision = 2
	body := write_record_body(r)
	got, ok := read_record_body(body[:])
	testing.expect(t, ok && got == r && body[96] == 3 && body[576] == 2 && body[597+72] == 2)
	offsets := [8]int{96, 201, 202, 411, 571, 575, 576, 597+80}
	for offset in offsets {
		bad := body
		bad[offset] = 255
		_, valid := read_record_body(bad[:])
		testing.expect(t, !valid)
	}
}

// Wire tags are fixed by the reviewed v1 format, independent of round trips.
@(test)
record_body_rejects_all_unknown_tags_and_lengths :: proc(t: ^testing.T) {
 body: [1042]u8
 offsets := [12]int{96, 201, 202, 455, 492, 533, 570, 575, 576, 677, 0, 0}
 // Operation tags 0..6 are the original v1 set. Park 7, AnswerTrue 8 and
 // AnswerFalse 9 extend it (R2-F2). Replace_Reserve is 12. The gap 10, 11 and
 // everything above 12 stay corrupt.
 maxima := [12]u8{9, 7, 5, 4, 10, 4, 10, 1, 2, 10, 0, 0}
 for j in 0..<10 {
  for value in 0..<256 {
   candidate := body
   candidate[offsets[j]] = u8(value)
   _, ok := read_record_body(candidate[:])
   want := value <= int(maxima[j]) || (j == 0 && value == 12)
   testing.expect(t, ok == want)
  }
 }
 for n in 0..<1042 {
  _, ok := read_record_body(body[:n])
  testing.expect(t, !ok)
 }
 long: [1043]u8
 _, ok := read_record_body(long[:])
 testing.expect(t, !ok)
}

@(test)
record_body_count_fields_are_full_width :: proc(t: ^testing.T) {
 body: [1042]u8
 offsets := [3]int{411, 571, 1038}
 values := [6]u64{0, 1, 2, 3, 256, 0xffffffff}
 for offset in offsets {
  for value in values {
   candidate := body
   put_le(candidate[offset:offset+4], value)
   _, ok := read_record_body(candidate[:])
   testing.expect(t, ok == (value <= 2))
  }
 }
}

@(test)
image_envelope_rejects_truncation_splice_and_stale_checkpoint :: proc(t: ^testing.T) {
 h := rs.Header{identity = {run_id = 7}, limit = 1, deadline_ms = 10}
 h.identity.definition[0], h.identity.policy[0] = 1, 2
 header, _ := encode_header(h)
 first: Digest
 copy(first[:], header[112:])
 record := rs.Record{identity = h.identity, expected = 1, revision = 2}
 body := write_record_body(record)
 frame, last, _ := encode_frame_envelope(body[:], first)
 seal, _ := encode_seal(2, last)
 image: [HEADER_BYTES+FRAME_BYTES+SEAL_BYTES]u8
 copy(image[:HEADER_BYTES], header[:])
 copy(image[HEADER_BYTES:HEADER_BYTES+FRAME_BYTES], frame[:])
 copy(image[HEADER_BYTES+FRAME_BYTES:], seal[:])
 _, summary, ok := validate_image_envelope(image[:], 1, first)
 testing.expect(t, ok && summary.revision == 2 && summary.digest == last)
 for i in 0..<len(image) {
  _, _, valid := validate_image_envelope(image[:i], 0, {})
  testing.expect(t, !valid)
 }
 bad := image
 bad[HEADER_BYTES+20] ~= 1
 _, _, ok = validate_image_envelope(bad[:], 0, {})
 testing.expect(t, !ok)
 first[0] ~= 1
 _, _, ok = validate_image_envelope(image[:], 1, first)
 testing.expect(t, !ok)
 _, _, ok = validate_image_envelope(image[:], 3, {})
 testing.expect(t, !ok)
}

@(test)
image_envelope_rejects_rehashed_terminal_bounds :: proc(t: ^testing.T) {
 h := rs.Header{identity = {run_id = 7}, limit = 1, deadline_ms = 10}
 h.identity.definition[0], h.identity.policy[0] = 1, 2
 header, _ := encode_header(h)
 prior: Digest
 copy(prior[:], header[112:])
 for variant in 0..<8 {
  record := rs.Record{identity = h.identity, expected = 1, revision = 2,
   terminal = {identity = h.identity, revision = 2, cause = .Failed}}
  switch variant {
  case 0: record.terminal.used = 2
  case 1: record.terminal.highest_attempt = 3
  case 2: record.terminal.sink.size = 196634
  case 3: record.terminal.sink.hash[0] = 1
  case 4: record.terminal.sink.size = 1
  case 5: record.terminal.cause = .Succeeded
  case 6: record.terminal.decisive.attempt = 1
  case 7: record.terminal.uncertain_count = 1
  }
  body := write_record_body(record)
  frame, digest, _ := encode_frame_envelope(body[:], prior)
  seal, _ := encode_seal(2, digest)
  image: [HEADER_BYTES+FRAME_BYTES+SEAL_BYTES]u8
  copy(image[:HEADER_BYTES], header[:])
  copy(image[HEADER_BYTES:HEADER_BYTES+FRAME_BYTES], frame[:])
  copy(image[HEADER_BYTES+FRAME_BYTES:], seal[:])
  _, _, ok := validate_image_envelope(image[:], 0, {})
  testing.expect(t, !ok)
 }
}

@(test)
image_envelope_rejects_inconsistent_terminal_keys :: proc(t: ^testing.T) {
 h := rs.Header{identity = {run_id = 7}, limit = 2, deadline_ms = 10}
 h.identity.definition[0], h.identity.policy[0] = 1, 2
 header, _ := encode_header(h)
 prior: Digest
 copy(prior[:], header[112:])
 key := rs.Key{identity = h.identity, ticket = {run_id = 7, serial = 1}, attempt = 1}
 for variant in 0..<7 {
  record := rs.Record{identity = h.identity, expected = 1, revision = 2,
   terminal = {identity = h.identity, revision = 2, cause = .Succeeded,
               used = 1, highest_attempt = 1, decisive = key, sink = {size = 1}}}
  record.terminal.sink.hash[0] = 1
  switch variant {
  case 0: // Valid control.
  case 1: record.terminal.decisive = {}
  case 2: record.terminal.highest_attempt = 0
  case 3: record.terminal.used = 0
  case 4: record.terminal.uncertain_count = 1; record.terminal.uncertain[0] = key
  case 5:
   record.terminal.cause = .Ambiguous; record.terminal.sink = {}; record.terminal.decisive = {}
   record.terminal.uncertain_count = 1; record.terminal.uncertain[0] = key; record.terminal.highest_attempt = 0
  case 6:
   record.terminal.cause = .Ambiguous; record.terminal.sink = {}; record.terminal.decisive = {}
   record.terminal.uncertain_count = 1; record.terminal.uncertain[0] = key; record.terminal.used = 0
  }
  body := write_record_body(record)
  frame, digest, _ := encode_frame_envelope(body[:], prior)
  seal, _ := encode_seal(2, digest)
  image: [HEADER_BYTES+FRAME_BYTES+SEAL_BYTES]u8
  copy(image[:HEADER_BYTES], header[:])
  copy(image[HEADER_BYTES:HEADER_BYTES+FRAME_BYTES], frame[:])
  copy(image[HEADER_BYTES+FRAME_BYTES:], seal[:])
  _, _, ok := validate_image_envelope(image[:], 0, {})
  testing.expect_value(t, ok, variant == 0)
 }
}

@(test)
image_envelope_rejects_rehashed_revision_and_identity :: proc(t: ^testing.T) {
 h := rs.Header{identity = {run_id = 7}, limit = 1, deadline_ms = 10}
 h.identity.definition[0], h.identity.policy[0] = 1, 2
 header, _ := encode_header(h)
 prior: Digest
 copy(prior[:], header[112:])
 for variant in 0..<3 {
  record := rs.Record{identity = h.identity, expected = 1, revision = 2}
  switch variant {
  case 0: record.identity.run_id = 8
  case 1: record.expected = 0
  case 2: record.revision = 3
  }
  body := write_record_body(record)
  frame, digest, _ := encode_frame_envelope(body[:], prior)
  seal, _ := encode_seal(2, digest)
  image: [HEADER_BYTES+FRAME_BYTES+SEAL_BYTES]u8
  copy(image[:HEADER_BYTES], header[:])
  copy(image[HEADER_BYTES:HEADER_BYTES+FRAME_BYTES], frame[:])
  copy(image[HEADER_BYTES+FRAME_BYTES:], seal[:])
  _, _, ok := validate_image_envelope(image[:], 0, {})
  testing.expect(t, !ok)
 }
}

@(test)
image_envelope_rejects_rehashed_noncanonical_slots :: proc(t: ^testing.T) {
 h := rs.Header{identity = {run_id = 7}, limit = 1, deadline_ms = 10}
 h.identity.definition[0], h.identity.policy[0] = 1, 2
 header, _ := encode_header(h)
 prior: Digest
 copy(prior[:], header[112:])
 for variant in 0..<7 {
  record := rs.Record{identity = h.identity, expected = 1, revision = 2}
  switch variant {
  case 0: record.issued[0].attempt = 1
  case 1: record.closed[1].attempt = 1
  case 2: record.route.next = 1
  case 3: record.terminal.revision = 2
  case 4:
   record.terminal = {identity = h.identity, revision = 2, cause = .Failed}
   record.terminal.uncertain[0].attempt = 1
  case 5: record.terminal = {identity = {run_id = 8}, revision = 2, cause = .Failed}
  case 6: record.terminal = {identity = h.identity, revision = 3, cause = .Failed}
  }
  body := write_record_body(record)
  frame, digest, _ := encode_frame_envelope(body[:], prior)
  seal, _ := encode_seal(2, digest)
  image: [HEADER_BYTES+FRAME_BYTES+SEAL_BYTES]u8
  copy(image[:HEADER_BYTES], header[:])
  copy(image[HEADER_BYTES:HEADER_BYTES+FRAME_BYTES], frame[:])
  copy(image[HEADER_BYTES+FRAME_BYTES:], seal[:])
  _, _, ok := validate_image_envelope(image[:], 0, {})
  testing.expectf(t, !ok, "variant %d", variant)
 }
}

// A retained checkpoint is checked at its own revision, even when a
// rewritten successor chain and seal have valid checksums.
@(test)
image_envelope_checks_intermediate_checkpoint :: proc(t: ^testing.T) {
 h := rs.Header{identity = {run_id = 7}, limit = 1, deadline_ms = 10}
 h.identity.definition[0], h.identity.policy[0] = 1, 2
 header, made := encode_header(h)
 testing.expect(t, made)
 first: Digest
 copy(first[:], header[112:])
 r2 := rs.Record{identity = h.identity, expected = 1, revision = 2}
 body2 := write_record_body(r2)
 frame2, second, made2 := encode_frame_envelope(body2[:], first)
 r3 := rs.Record{identity = h.identity, expected = 2, revision = 3}
 body3 := write_record_body(r3)
 frame3, third, made3 := encode_frame_envelope(body3[:], second)
 seal, sealed := encode_seal(3, third)
 testing.expect(t, made2 && made3 && sealed)
 image: [HEADER_BYTES+2*FRAME_BYTES+SEAL_BYTES]u8
 copy(image[:HEADER_BYTES], header[:])
 copy(image[HEADER_BYTES:HEADER_BYTES+FRAME_BYTES], frame2[:])
 copy(image[HEADER_BYTES+FRAME_BYTES:HEADER_BYTES+2*FRAME_BYTES], frame3[:])
 copy(image[HEADER_BYTES+2*FRAME_BYTES:], seal[:])
 for revision in u64(1)..=3 {
  checkpoint := first
  if revision == 2 {checkpoint = second}
  if revision == 3 {checkpoint = third}
  _, summary, ok := validate_image_envelope(image[:], revision, checkpoint)
  testing.expect(t, ok && summary.revision == 3 && summary.digest == third)
  checkpoint[31] ~= 1
  _, _, ok = validate_image_envelope(image[:], revision, checkpoint)
  testing.expect(t, !ok)
 }
 r2.now_ms = 1
 changed := write_record_body(r2)
 replacement, replacement_digest, _ := encode_frame_envelope(changed[:], first)
 successor, new_digest, _ := encode_frame_envelope(body3[:], replacement_digest)
 new_seal, _ := encode_seal(3, new_digest)
 copy(image[HEADER_BYTES:HEADER_BYTES+FRAME_BYTES], replacement[:])
 copy(image[HEADER_BYTES+FRAME_BYTES:HEADER_BYTES+2*FRAME_BYTES], successor[:])
 copy(image[HEADER_BYTES+2*FRAME_BYTES:], new_seal[:])
 _, _, valid := validate_image_envelope(image[:], 0, {})
 testing.expect(t, valid)
 _, _, valid = validate_image_envelope(image[:], 2, second)
 testing.expect(t, !valid)
}
