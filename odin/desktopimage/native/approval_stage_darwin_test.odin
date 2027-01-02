#+test

#+build darwin
package imagenative

import dd "../../desktopdelivery"
import "core:testing"

// Literal vectors assembled from the specified big-endian widths. The three
// tree hashes use independent SHA-256 inputs: the healthy Darwin tree, the
// same rows with a wrong marker, and Darwin rows with another app digest.
@(private = "file")
APPROVAL_STAGE_TEST_BUILD :: "\x80\x81\x82\x83\x84\x85\x86\x87\x88\x89\x8a\x8b\x8c\x8d\x8e\x8f\x90\x91\x92\x93\x94\x95\x96\x97\x98\x99\x9a\x9b\x9c\x9d\x9e\x9f"
@(private = "file")
APPROVAL_STAGE_TEST_TREE :: "\xe7\x0en\x1b\xd2\x97k\xd1\xe7\x8e=\xca\xa1.#\xafkn\xc3\x8b\xd3,\x12}x\xcb\x8aV\xaa\xb2v\xcc"
@(private = "file")
APPROVAL_STAGE_TEST_WRONG_MARKER :: "\x89w*\xfa\x8d\xdd\xe0\xe4t#0BJ\x93\x1a\x1d\xe2ZO\xf4\xde\xa7\x13\x12\x09s\xeb\xff\x04\xe3\xb3 "
@(private = "file")
APPROVAL_STAGE_TEST_OTHER_TREE :: "\xf5A\xd4M\x9aJ\xb6\xca\x98\x87^\x1c\x10\xc4\x9c\x8a\xe7\xd8\xd8\xa6\x81a[\x1agp\xba\x93\xc9<9\xc2"

@(private = "file")
APPROVAL_STAGE_TEST_WIRE ::
	APPROVAL_STAGE_TEST_BUILD + "\x00\x00\x00\x101.2.3-rc.7+stage" +
	"\x01\x02\x03\x04\x05\x06\x07\x08" + APPROVAL_STAGE_TEST_TREE +
	"\x00\x00\x00\x08Contents" +
	"\x01\x00\x01\xed\x00\x00\x00\x00\x00\x00\x00\x00" +
	"\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" +
	"\x00\x00\x00\x13Contents/Info.plist" +
	"\x03\x00\x01\xa4\x00\x00\x00\x00\x00\x00\x01\x01" +
	"\xa1\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01" +
	"\x00\x00\x00\x0eContents/MacOS" +
	"\x01\x00\x01\xed\x00\x00\x00\x00\x00\x00\x00\x00" +
	"\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" +
	"\x00\x00\x00\x13Contents/MacOS/noko" +
	"\x02\x01\x01\xed\x00\x00\x00\x00\x00\x02\x03\x04" +
	"\xa3\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x03" +
	"\x00\x00\x00\x17Contents/MacOS/noko-app" +
	"\x02\x00\x01\xed\x00\x00\x00\x00\x00\x03\x04\x05" +
	"\xa4\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x04" +
	"\x00\x00\x00\x1bContents/MacOS/noko-storage" +
	"\x02\x02\x01\xed\x00\x00\x00\x00\x00\x04\x05\x06" +
	"\xa5\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x05" +
	"\x00\x00\x00\x12Contents/Resources" +
	"\x01\x00\x01\xed\x00\x00\x00\x00\x00\x00\x00\x00" +
	"\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" +
	"\x00\x00\x00#Contents/Resources/NokoAppIcon.icns" +
	"\x04\x00\x01\xa4\x00\x00\x00\x00\x00\x05\x06\x07" +
	"\xa7\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x07"

#assert(len(APPROVAL_STAGE_TEST_WIRE) == 639)

@(private = "file")
approval_stage_test_bundle :: proc() -> dd.Bundle {
	return {
		build_digest = {0x80, 0x81, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8a, 0x8b, 0x8c, 0x8d, 0x8e, 0x8f, 0x90, 0x91, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0x9b, 0x9c, 0x9d, 0x9e, 0x9f},
		version = "1.2.3-rc.7+stage", build_number = 0x0102030405060708,
		tree_digest = {0xe7, 0x0e, 0x6e, 0x1b, 0xd2, 0x97, 0x6b, 0xd1, 0xe7, 0x8e, 0x3d, 0xca, 0xa1, 0x2e, 0x23, 0xaf, 0x6b, 0x6e, 0xc3, 0x8b, 0xd3, 0x2c, 0x12, 0x7d, 0x78, 0xcb, 0x8a, 0x56, 0xaa, 0xb2, 0x76, 0xcc},
		members = {
			{"Contents", .Directory, .App, 0o755, 0, {}},
			{"Contents/Info.plist", .Plist, .App, 0o644, 0x101, {0 = 0xa1, 31 = 1}},
			{"Contents/MacOS", .Directory, .App, 0o755, 0, {}},
			{"Contents/MacOS/noko", .Executable, .CLI, 0o755, 0x20304, {0 = 0xa3, 31 = 3}},
			{"Contents/MacOS/noko-app", .Executable, .App, 0o755, 0x30405, {0 = 0xa4, 31 = 4}},
			{"Contents/MacOS/noko-storage", .Executable, .Storage, 0o755, 0x40506, {0 = 0xa5, 31 = 5}},
			{"Contents/Resources", .Directory, .App, 0o755, 0, {}},
			{"Contents/Resources/NokoAppIcon.icns", .Icon, .App, 0o644, 0x50607, {0 = 0xa7, 31 = 7}},
		},
	}
}

@(private = "file")
APPROVAL_STAGE_TEST_ROWS :: [8]int{92, 148, 215, 277, 344, 415, 490, 556}

@(private = "file")
approval_stage_test_refuse_bytes :: proc(t: ^testing.T, bytes: []u8, want := dd.Error.Record) {
	stage, err := approval_stage_decode(bytes)
	testing.expect_value(t, err, want)
	testing.expect_value(t, stage, dd.Bundle{})
}

@(private = "file")
approval_stage_test_refuse_value :: proc(t: ^testing.T, stage: dd.Bundle, want := dd.Error.Record) {
	buffer: [APPROVAL_STAGE_MAX]u8
	for &byte in buffer do byte = 0xa5
	before := buffer
	size, err := approval_stage_encode(buffer[:], stage)
	testing.expect_value(t, err, want)
	testing.expect_value(t, size, 0)
	testing.expect_value(t, buffer, before)
	size, err = approval_stage_encode(nil, stage)
	testing.expect_value(t, err, want)
	testing.expect_value(t, size, 0)
}

@(test)
approval_stage_literal_roundtrip_and_all_truncations :: proc(t: ^testing.T) {
	wire := transmute([]u8)string(APPROVAL_STAGE_TEST_WIRE)
	frozen := approval_stage_test_bundle()
	stage, err := approval_stage_decode(wire)
	testing.expect_value(t, err, .None)
	testing.expect_value(t, stage, frozen)
	testing.expect(t, approval_stage_matches(&stage, &frozen))
	testing.expect_value(t, raw_data(stage.version), raw_data(wire[36:]))
	for row, i in APPROVAL_STAGE_TEST_ROWS {
		testing.expect_value(t, raw_data(stage.members[i].name), raw_data(wire[row+4:]))
	}

	size, measure_error := approval_stage_encode(nil, frozen)
	testing.expect_value(t, measure_error, .None)
	testing.expect_value(t, size, len(wire))
	buffer: [len(APPROVAL_STAGE_TEST_WIRE)+1]u8
	for &byte in buffer do byte = 0xa5
	before := buffer
	for cut in 0..<len(wire) {
		approval_stage_test_refuse_bytes(t, wire[:cut])
		written, encode_error := approval_stage_encode(buffer[:cut], frozen)
		testing.expect_value(t, written, 0)
		testing.expect_value(t, encode_error, .Bounds)
		testing.expect_value(t, buffer, before)
	}
	written, encode_error := approval_stage_encode(buffer[:], frozen)
	testing.expect_value(t, written, len(wire))
	testing.expect_value(t, encode_error, .None)
	testing.expect_value(t, string(buffer[:len(wire)]), APPROVAL_STAGE_TEST_WIRE)
	testing.expect_value(t, buffer[len(wire)], u8(0xa5))
	approval_stage_test_refuse_bytes(t, buffer[:])
	oversized: [APPROVAL_STAGE_MAX+1]u8
	approval_stage_test_refuse_bytes(t, oversized[:], .Bounds)
}

@(test)
approval_stage_rejects_wire_field_classes :: proc(t: ^testing.T) {
	wire := transmute([]u8)string(APPROVAL_STAGE_TEST_WIRE)
	input: [len(APPROVAL_STAGE_TEST_WIRE)]u8
	// Zero required fields, malformed version length, NUL and invalid UTF-8.
	for span in ([?][2]int{{0, 32}, {32, 36}, {52, 60}, {60, 92}}) {
		copy(input[:], wire)
		for &byte in input[span[0]:span[1]] do byte = 0
		approval_stage_test_refuse_bytes(t, input[:])
	}
	for byte in ([?]u8{0, 0xff, '/'}) {
		copy(input[:], wire)
		input[36] = byte
		approval_stage_test_refuse_bytes(t, input[:])
	}
	copy(input[:], wire)
	input[35] = 129
	approval_stage_test_refuse_bytes(t, input[:])
	copy(input[:], wire)
	copy(input[60:92], APPROVAL_STAGE_TEST_WRONG_MARKER)
	approval_stage_test_refuse_bytes(t, input[:])
	for magic in ([?]string{"NOKOIMR1", "NOKOIMA2", "NOKOIMH2"}) {
		prefixed: [8+len(APPROVAL_STAGE_TEST_WIRE)]u8
		copy(prefixed[:8], magic)
		copy(prefixed[8:], wire)
		approval_stage_test_refuse_bytes(t, prefixed[:])
	}

	frozen := approval_stage_test_bundle()
	for row, i in APPROVAL_STAGE_TEST_ROWS {
		kind_at := row + 4 + len(frozen.members[i].name)
		for at in ([?]int{row, row+4, kind_at, kind_at+1, kind_at+2, kind_at+4, kind_at+12}) {
			copy(input[:], wire)
			input[at] ~= 0x80
			approval_stage_test_refuse_bytes(t, input[:])
		}
	}
	// No portable count is present, and extra rows are never accepted.
	extra: [len(APPROVAL_STAGE_TEST_WIRE)+56]u8
	copy(extra[:], wire)
	copy(extra[len(wire):], wire[92:148])
	approval_stage_test_refuse_bytes(t, extra[:])
}

@(test)
approval_stage_rejects_invalid_typed_rows_and_enforces_bounds :: proc(t: ^testing.T) {
	frozen := approval_stage_test_bundle()
	approval_stage_test_refuse_value(t, {})
	bad := frozen
	bad.build_digest = {}
	approval_stage_test_refuse_value(t, bad)
	bad = frozen
	bad.build_number = 0
	approval_stage_test_refuse_value(t, bad)
	bad = frozen
	copy(bad.tree_digest[:], APPROVAL_STAGE_TEST_WRONG_MARKER)
	approval_stage_test_refuse_value(t, bad)
	for version in ([?]string{"", "1.2", "01.2.3", "1.2.3-01", "1.2.3+", "1.2.3+x\x00", "1.2.3+\xff"}) {
		bad = frozen
		bad.version = version
		approval_stage_test_refuse_value(t, bad)
	}

	version_bytes: [129]u8
	for &byte in version_bytes do byte = 'a'
	copy(version_bytes[:], "1.2.3+")
	limits := [8]u64{0, dd.MAX_RECORD_BYTES, 0, dd.MAX_IMAGE_BYTES,
		dd.MAX_IMAGE_BYTES, dd.MAX_IMAGE_BYTES, 0, dd.MAX_ICON_BYTES}
	edge := frozen
	edge.version = string(version_bytes[:128])
	edge.build_number = max(u64)
	for limit, i in limits do edge.members[i].length = limit
	edge.tree_digest = approval_stage_tree(&edge)
	buffer: [APPROVAL_STAGE_MAX]u8
	size, encode_error := approval_stage_encode(buffer[:], edge)
	testing.expect_value(t, encode_error, .None)
	decoded, err := approval_stage_decode(buffer[:size])
	testing.expect_value(t, err, .None)
	testing.expect_value(t, decoded, edge)
	bad = edge
	bad.version = string(version_bytes[:])
	approval_stage_test_refuse_value(t, bad)

	for member, i in frozen.members {
		changed := [?]dd.Member{member, member, member, member, member, member, member}
		changed[0].name = "Contents/Other"
		changed[1].kind = .Invalid
		changed[2].role = .CLI if member.role == .App else .App
		changed[3].mode ~= 0o100
		changed[4].length = limits[i] + 1
		changed[5].length = 1 if member.kind == .Directory else 0
		changed[6].digest = {0 = 1} if member.kind == .Directory else {}
		for row in changed {
			bad = frozen
			bad.members[i] = row
			// Keep the tree consistent so it cannot mask a missing row guard.
			bad.tree_digest = approval_stage_tree(&bad)
			approval_stage_test_refuse_value(t, bad)
		}
	}
	bad = frozen
	bad.members[0], bad.members[2] = bad.members[2], bad.members[0]
	bad.tree_digest = approval_stage_tree(&bad)
	approval_stage_test_refuse_value(t, bad)
}

@(test)
approval_stage_requires_the_independent_frozen_bundle :: proc(t: ^testing.T) {
	frozen := approval_stage_test_bundle()
	wire := transmute([]u8)string(APPROVAL_STAGE_TEST_WIRE)
	input: [len(APPROVAL_STAGE_TEST_WIRE)]u8
	copy(input[:], wire)
	app_digest_at :: 383
	input[app_digest_at] = 0xb4
	approval_stage_test_refuse_bytes(t, input[:])
	// A different byte class with a valid independent Darwin tree is
	// structurally legal. Only the full comparison binds it to the original.
	copy(input[60:92], APPROVAL_STAGE_TEST_OTHER_TREE)
	changed, err := approval_stage_decode(input[:])
	testing.expect_value(t, err, .None)
	testing.expect_value(t, changed.members[4].digest[0], u8(0xb4))
	testing.expect(t, !approval_stage_matches(&changed, &frozen))
	testing.expect(t, !approval_stage_matches(&frozen, &changed))
	testing.expect(t, !approval_stage_matches(nil, &frozen))
	testing.expect(t, !approval_stage_matches(&frozen, nil))
	encoded: [len(input)]u8
	size, encode_error := approval_stage_encode(encoded[:], changed)
	testing.expect_value(t, encode_error, .None)
	testing.expect_value(t, size, len(input))
	testing.expect_value(t, encoded, input)

	// These fields can change while the Darwin tree stays exactly equal.
	for at in ([?]int{31, 36, 59}) {
		copy(input[:], wire)
		input[at] += 1
		candidate, candidate_error := approval_stage_decode(input[:])
		testing.expect_value(t, candidate_error, .None)
		testing.expect_value(t, candidate.tree_digest, frozen.tree_digest)
		testing.expect(t, !approval_stage_matches(&candidate, &frozen))
	}
}

@(test)
approval_stage_composes_at_nonzero_cursor_offsets :: proc(t: ^testing.T) {
	frozen := approval_stage_test_bundle()
	start :: 32
	stage_end :: start + len(APPROVAL_STAGE_TEST_WIRE)
	end :: stage_end + 33
	buffer: [end+1]u8
	buffer[end] = 0x5a
	stamp := Held_Metadata_Stamp{tag = 2, digest = frozen.build_digest}
	digest := frozen.build_digest

	count := Approval_Cursor{at = start, limit = end}
	testing.expect_value(t, approval_stage_fields(&count, frozen), frozen)
	testing.expect_value(t, count.at, stage_end)
	writer := Approval_Cursor{output = buffer[:], limit = end}
	approval_fixed(&writer, digest)
	testing.expect_value(t, approval_stage_fields(&writer, frozen), frozen)
	testing.expect_value(t, writer.at, stage_end)
	approval_pin_fields(&writer, stamp)
	testing.expect(t, !writer.bad)
	testing.expect_value(t, writer.at, end)
	testing.expect_value(t, string(buffer[:start]), APPROVAL_STAGE_TEST_BUILD)
	testing.expect_value(t, string(buffer[start:stage_end]), APPROVAL_STAGE_TEST_WIRE)
	testing.expect_value(t, buffer[end], u8(0x5a))

	comparer := Approval_Cursor{input = buffer[:], comparing = true, at = start, limit = end}
	testing.expect_value(t, approval_stage_fields(&comparer, frozen), frozen)
	testing.expect(t, !comparer.bad)
	testing.expect_value(t, comparer.at, stage_end)
	reader := Approval_Cursor{input = buffer[:], reading = true, at = start, limit = end}
	testing.expect_value(t, approval_stage_fields(&reader, {}), frozen)
	testing.expect_value(t, reader.at, stage_end)
	testing.expect_value(t, approval_pin_fields(&reader, Held_Metadata_Stamp{}), stamp)
	testing.expect(t, !reader.bad)
	testing.expect_value(t, reader.at, end)

	before := buffer
	for cut in start..<stage_end {
		reader = {input = buffer[:], reading = true, at = start, limit = cut}
		testing.expect_value(t, approval_stage_fields(&reader, {}), dd.Bundle{})
		testing.expect(t, reader.bad)
		testing.expect_value(t, reader.at, start)
		writer = {output = buffer[:], at = start, limit = cut}
		testing.expect_value(t, approval_stage_fields(&writer, frozen), dd.Bundle{})
		testing.expect(t, writer.bad)
		testing.expect_value(t, writer.at, start)
	}
	testing.expect_value(t, buffer, before)

	buffer[start] ~= 1
	comparer = {input = buffer[:], comparing = true, at = start, limit = end}
	testing.expect_value(t, approval_stage_fields(&comparer, frozen), dd.Bundle{})
	testing.expect(t, comparer.bad)
	testing.expect_value(t, comparer.at, start)
	reader = {input = buffer[:], reading = true, at = start, limit = len(buffer)+1}
	testing.expect_value(t, approval_stage_fields(&reader, {}), dd.Bundle{})
	testing.expect(t, reader.bad)
	writer = {output = buffer[:], at = start, limit = len(buffer)+1}
	testing.expect_value(t, approval_stage_fields(&writer, frozen), dd.Bundle{})
	testing.expect(t, writer.bad)
}
