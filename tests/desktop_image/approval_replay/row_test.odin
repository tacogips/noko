#+test

package main

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import dd "../../../odin/desktopdelivery"

@(private = "file")
TEST_INITIAL_CURSOR :: Cursor{1, 0, 0, 0, 0}

@(private = "file")
TEST_INITIAL_ROW :: Row{TEST_INITIAL_CURSOR, TEST_INITIAL_CURSOR, {0, 0, 0, 0, 0, 1}}

@(private = "file")
TEST_REPEAT_ROW :: Row{TEST_INITIAL_CURSOR, TEST_INITIAL_CURSOR, {2, 1, 4, 0, 0, 1}}

@(private = "file")
INITIAL_CURSOR_WIRE :: `{"pc":{"#bigint":"1"},"lane":{"#bigint":"0"},"number":{"#bigint":"0"},"carry":{"#bigint":"0"},"scope":{"#bigint":"0"}}`

@(private = "file")
INITIAL_ROW_WIRE :: `{"#meta":{"index":0},"audit":` + INITIAL_CURSOR_WIRE + `,"cursor":` + INITIAL_CURSOR_WIRE +
	`,"edge":{"offer":{"#bigint":"0"},"sample":{"#bigint":"0"},"disposition":{"#bigint":"0"},"output":{"#bigint":"0"},"effect":{"#bigint":"0"},"next":{"#bigint":"1"}}}`

// Doubled braces are literal braces in fmt.
@(private = "file")
CURSOR_WIRE_FORMAT :: `{{"pc":{{"#bigint":"%d"}},"lane":{{"#bigint":"%d"}},"number":{{"#bigint":"%d"}},"carry":{{"#bigint":"%d"}},"scope":{{"#bigint":"%d"}}}}`

@(private = "file")
ROW_WIRE_FORMAT :: `{{"#meta":{{"index":%d}},"audit":%s,"cursor":%s,` +
	`"edge":{{"offer":{{"#bigint":"%d"}},"sample":{{"#bigint":"%d"}},"disposition":{{"#bigint":"%d"}},"output":{{"#bigint":"%d"}},"effect":{{"#bigint":"%d"}},"next":{{"#bigint":"%d"}}}}}}`

@(private = "file")
write_test_row :: proc(buffer: []u8, row: Row, index: u64) -> string {
	audit_buffer, cursor_buffer: [192]u8
	a, c, e := row.audit, row.cursor, row.edge
	audit := fmt.bprintf(audit_buffer[:], CURSOR_WIRE_FORMAT, a.pc, a.lane, a.number, a.carry, a.scope)
	cursor := fmt.bprintf(cursor_buffer[:], CURSOR_WIRE_FORMAT, c.pc, c.lane, c.number, c.carry, c.scope)
	return fmt.bprintf(buffer, ROW_WIRE_FORMAT, index, audit, cursor,
		e.offer, e.sample, e.disposition, e.output, e.effect, e.next)
}

@(private = "file")
expect_test_row :: proc(t: ^testing.T, expected: Row, index: u64, wanted: dd.Error) {
	buffer: [768]u8
	wire := write_test_row(buffer[:], expected, index)
	actual, err := decode_row(transmute([]u8)wire, index)
	if wanted != .None {
		testing.expectf(t, err == wanted && actual == Row{}, "row %d %v returned %v, %v", index, expected, actual, err)
	} else {
		testing.expectf(t, err == .None && actual == expected, "row %d %v returned %v, %v", index, expected, actual, err)
	}
}

@(test)
approval_row_init_and_indices :: proc(t: ^testing.T) {
	buffer: [768]u8
	testing.expect_value(t, write_test_row(buffer[:], TEST_INITIAL_ROW, 0), string(INITIAL_ROW_WIRE))
	row, err := decode_row(transmute([]u8)string(INITIAL_ROW_WIRE), 0)
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, row, TEST_INITIAL_ROW)
	row, err = decode_row(transmute([]u8)string(INITIAL_ROW_WIRE), 1)
	testing.expect_value(t, err, dd.Error.Invalid)
	testing.expect_value(t, row, Row{})
	expect_test_row(t, TEST_INITIAL_ROW, 1, .Invalid)
	expect_test_row(t, TEST_REPEAT_ROW, 0, .Invalid)
	expect_test_row(t, TEST_REPEAT_ROW, 1, .None)
	expect_test_row(t, TEST_REPEAT_ROW, max(u64), .None)

	for field in 0..<16 {
		mutant := TEST_INITIAL_ROW
		switch field {
		case 0: mutant.audit.pc += 1
		case 1: mutant.audit.lane += 1
		case 2: mutant.audit.number += 1
		case 3: mutant.audit.carry += 1
		case 4: mutant.audit.scope += 1
		case 5: mutant.cursor.pc += 1
		case 6: mutant.cursor.lane += 1
		case 7: mutant.cursor.number += 1
		case 8: mutant.cursor.carry += 1
		case 9: mutant.cursor.scope += 1
		case 10: mutant.edge.offer += 1
		case 11: mutant.edge.sample += 1
		case 12: mutant.edge.disposition += 1
		case 13: mutant.edge.output += 1
		case 14: mutant.edge.effect += 1
		case 15: mutant.edge.next += 1
		}
		expect_test_row(t, mutant, 0, .Invalid)
	}
}

@(test)
approval_row_cursor_and_next_boundaries :: proc(t: ^testing.T) {
	lowest := TEST_INITIAL_CURSOR
	highest := Cursor{318, 39, 9, 699, 4}
	for cursor in ([?]Cursor{lowest, highest}) {
		sample := TEST_REPEAT_ROW
		sample.audit = cursor
		sample.cursor = cursor
		sample.edge.next = 12720 if cursor == highest else 1
		expect_test_row(t, sample, 1, .None)
	}
	for invalid in ([?]Cursor{
		{0, 0, 0, 0, 0}, {319, 0, 0, 0, 0}, {1, 40, 0, 0, 0},
		{1, 0, 10, 0, 0}, {1, 0, 0, 700, 0}, {1, 0, 0, 0, 5},
	}) {
		probe := TEST_REPEAT_ROW
		probe.audit = invalid
		expect_test_row(t, probe, 1, .Invalid)
		probe.audit = lowest
		probe.cursor = invalid
		probe.edge.next = invalid.pc + 318 * invalid.lane
		expect_test_row(t, probe, 1, .Invalid)
	}
	for wrong in ([?]u32{0, 1, 319, 12719, 12721, max(u32)}) {
		probe := TEST_REPEAT_ROW
		probe.cursor = highest
		probe.edge.next = wrong
		expect_test_row(t, probe, 1, .Invalid)
	}
}

@(test)
approval_row_offer_sample_and_disposition_alphabets :: proc(t: ^testing.T) {
	for offer in 0..=348 {
		probe := TEST_REPEAT_ROW
		probe.edge.offer = u32(offer)
		allowed := (1 <= offer && offer <= 28) || (101 <= offer && offer <= 175) ||
		           (256 <= offer && offer <= 347)
		expect_test_row(t, probe, 1, .None if allowed else .Invalid)
	}
	for sample in 0..=64 {
		probe := TEST_REPEAT_ROW
		probe.edge.sample = u32(sample)
		expect_test_row(t, probe, 1, .None if 1 <= sample && sample <= 63 else .Invalid)
	}
	// The 12 declared packed samples, from rankedScope and physicalChoices.
	for sample in ([?]u32{537, 538, 539, 793, 794, 795, 1049, 1050, 1051, 3862, 4118, 4374}) {
		probe := TEST_REPEAT_ROW
		probe.edge.offer = 1
		probe.edge.sample = sample
		expect_test_row(t, probe, 1, .None)
	}
	for sample in ([?]u32{
		255, 256, 281, 536, 540, 792, 796, 1048, 1052, 1305,
		3606, 3861, 3863, 4117, 4119, 4373, 4375, 4630, 65535, 65536, max(u32),
	}) {
		probe := TEST_REPEAT_ROW
		probe.edge.sample = sample
		expect_test_row(t, probe, 1, .Invalid)
	}
	for disposition in 0..=9 {
		probe := TEST_REPEAT_ROW
		probe.edge.disposition = u32(disposition)
		if disposition == 8 {
			probe.edge.offer = 6
			probe.edge.effect = 16398
		}
		expect_test_row(t, probe, 1, .None if 1 <= disposition && disposition <= 8 else .Invalid)
	}
}

@(test)
approval_row_directed_trustclaim_site_operand :: proc(t: ^testing.T) {
	// Directed manifest entry 7, row 9 of trustclaim_twin_0008. Q takes
	// prefix(8), then refuses otherPeerOpen with fenceOld + presented.
	wire := `{"#meta":{"index":9},"audit":{"pc":{"#bigint":"9"},"lane":{"#bigint":"0"},"number":{"#bigint":"0"},"carry":{"#bigint":"0"},"scope":{"#bigint":"1"}},` +
		`"cursor":{"pc":{"#bigint":"313"},"lane":{"#bigint":"0"},"number":{"#bigint":"0"},"carry":{"#bigint":"0"},"scope":{"#bigint":"0"}},` +
		`"edge":{"offer":{"#bigint":"108"},"sample":{"#bigint":"108"},"disposition":{"#bigint":"4"},"output":{"#bigint":"0"},"effect":{"#bigint":"110"},"next":{"#bigint":"313"}}}`
	row, err := decode_row(transmute([]u8)wire, 9)
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, row, Row{{9, 0, 0, 0, 1}, {313, 0, 0, 0, 0}, {108, 108, 4, 0, 110, 313}})
}

@(test)
approval_row_site_operand_alphabet :: proc(t: ^testing.T) {
	// Q's explicit siteOperand arms choose a primitive instead of the
	// operation. Use their complement as the oracle for the equal pairs.
	explicit_operand_sites := [46]u32{
		101, 102, 103, 104, 105, 106, 107, 110, 111, 112, 115, 116, 117, 120, 121, 122,
		123, 124, 125, 127, 128, 137, 138, 139, 140, 141, 142, 144, 145, 146, 147, 148,
		149, 155, 156, 158, 161, 163, 165, 166, 167, 168, 169, 171, 174, 175,
	}
	for offer in u32(100)..=176 {
		self_sample := 101 <= offer && offer <= 175
		for explicit_site in explicit_operand_sites {
			if offer == explicit_site {
				self_sample = false
				break
			}
		}
		probe := TEST_REPEAT_ROW
		probe.edge.offer = offer
		for sample in u32(100)..=176 {
			probe.edge.sample = sample
			expect_test_row(t, probe, 1, .None if self_sample && offer == sample else .Invalid)
		}
		// Even a matching low byte is invalid under every supported packed
		// outcome, the adjacent high classes and the u16 sample boundary.
		for outcome in ([?]u32{1, 2, 3, 4, 5, 14, 15, 16, 17, 18, 255, 256}) {
			probe.edge.sample = offer + 256 * outcome
			expect_test_row(t, probe, 1, .Invalid)
		}
	}

	// A matching symbolic effect does not admit a site operand on a
	// symbolic offer, or turn a site pair into a symbolic offer.
	for offer in ([?]u32{6, 108, 256}) {
		probe := TEST_REPEAT_ROW
		probe.edge = {offer, 108, 8, 0, 4096 + 8 * (256 * offer + 108) + 6, 1}
		expect_test_row(t, probe, 1, .Invalid)
	}
}

@(test)
approval_row_copy_and_delta_alphabets :: proc(t: ^testing.T) {
	for output in 0..=216 {
		probe := TEST_REPEAT_ROW
		probe.edge.output = u32(output)
		expect_test_row(t, probe, 1, .None if output == 0 || output >= 8 && output <= 215 else .Invalid)
	}
	for effect in 0..=192 {
		probe := TEST_REPEAT_ROW
		probe.edge.effect = u32(effect)
		allowed := effect == 0 || (8 <= effect && effect <= 96) || (104 <= effect && effect <= 191)
		expect_test_row(t, probe, 1, .None if allowed else .Invalid)
	}
	for effect in 2047..=2081 {
		probe := TEST_REPEAT_ROW
		probe.edge.effect = u32(effect)
		expect_test_row(t, probe, 1, .None if effect % 8 == 0 else .Invalid)
	}
}

@(test)
approval_row_symbolic_stopped_and_refusal_links :: proc(t: ^testing.T) {
	// Last three positions of the hand inventory for the 0012 ordinary twin.
	sent := Row{{10, 0, 1, 0, 1}, {11, 0, 1, 2, 1}, {1, 5, 1, 14, 14, 11}}
	refusal := Row{sent.cursor, {11, 36, 1, 0, 0}, {112, 1, 4, 39, 147, 11459}}
	delivery := Row{refusal.cursor, {313, 0, 0, 0, 0}, {1, 1, 7, 54, 42, 313}}
	// Pointwise Q encodings on the stopped cursor, and a passive refusal.
	stopped := delivery.cursor
	rows := [?]Row{
		sent, refusal, delivery,
		{stopped, stopped, {6, 1, 8, 0, 16398, 313}},
		{stopped, stopped, {7, 22, 8, 0, 18614, 313}},
		{stopped, stopped, {8, 16, 8, 0, 20614, 313}},
		{stopped, stopped, {256, 1, 8, 0, 528398, 313}},
		{stopped, stopped, {347, 1, 8, 0, 714766, 313}},
		{stopped, stopped, {20, 57, 4, 0, 0, 313}},
	}
	previous: Row
	for expected, i in rows {
		buffer: [768]u8
		index := u64(10 + i)
		wire := write_test_row(buffer[:], expected, index)
		row, err := decode_row(transmute([]u8)wire, index)
		if !testing.expect_value(t, err, dd.Error.None) do return
		for &byte in buffer do byte = 0
		testing.expect_value(t, row, expected)
		if i > 0 do testing.expect_value(t, check_link(previous, row), dd.Error.None)
		previous = row
	}
	testing.expect_value(t, check_link(sent, delivery), dd.Error.Invalid)
	testing.expect_value(t, check_link(TEST_INITIAL_ROW, TEST_INITIAL_ROW), dd.Error.Invalid)
	testing.expect_value(t, check_link(TEST_INITIAL_ROW, TEST_REPEAT_ROW), dd.Error.None)
	testing.expect_value(t, check_link(TEST_REPEAT_ROW, TEST_REPEAT_ROW), dd.Error.None)
	for wrong in ([?]Cursor{
		{12, 36, 1, 0, 0}, {11, 35, 1, 0, 0}, {11, 36, 2, 0, 0},
		{11, 36, 1, 1, 0}, {11, 36, 1, 0, 1},
	}) {
		probe := delivery
		probe.audit = wrong
		expect_test_row(t, probe, 12, .None)
		testing.expect_value(t, check_link(refusal, probe), dd.Error.Invalid)
	}

	for edge in ([?]Edge{
		{5, 1, 8, 0, 14350, 313}, // Non-symbolic offer.
		{6, 1, 8, 0, 4095, 313},
		{6, 1, 8, 0, 4096, 313},
		{6, 1, 8, 0, 16397, 313}, // Wrong selector.
		{6, 1, 8, 0, 16406, 313}, // Wrong primitive.
		{6, 1, 8, 0, 18446, 313}, // Wrong offer.
		{6, 1, 8, 8, 16398, 313},
		{6, 1, 7, 0, 16398, 313},
		{6, 1, 8, 0, max(u32), 313},
	}) {
		expect_test_row(t, {stopped, stopped, edge}, 13, .Invalid)
	}
	// Wire classification checks the primitive even when a high outcome is
	// present, without applying Q's per-offer/per-state sampling policy.
	expect_test_row(t, {stopped, stopped, {8, 3862, 8, 0, 20662, 313}}, 13, .None)
}

@(private = "file")
expect_row_replacement :: proc(t: ^testing.T, before, after: string, wanted: dd.Error) {
	source := string(INITIAL_ROW_WIRE)
	offset := strings.index(source, before)
	if !testing.expect(t, offset >= 0) do return
	buffer: [768]u8
	wire := fmt.bprintf(buffer[:], "%s%s%s", source[:offset], after, source[offset + len(before):])
	row, err := decode_row(transmute([]u8)wire, 0)
	testing.expectf(t, err == wanted, "replacement %q with %q returned %v", before, after, err)
	testing.expect_value(t, row, TEST_INITIAL_ROW if wanted == .None else Row{})
}

@(test)
approval_row_strict_members_and_numbers :: proc(t: ^testing.T) {
	for token in ([?]string{"-1", "-0", "00", "0.0", "0e0", `"0"`, "true", "null", "[]", "{}", "0 0"}) {
		buffer: [64]u8
		meta := fmt.bprintf(buffer[:], `"index":%s`, token)
		expect_row_replacement(t, `"index":0`, meta, .Invalid)
	}
	expect_row_replacement(t, `"index":0`, `"index":18446744073709551616`, .Bounds)
	for token in ([?]string{`""`, `"-0"`, `"-1"`, `"+1"`, `"01"`, `" 1"`, `"1 "`, `"1_0"`, `"1e0"`,
		`"١"`, `"1\u0000"`, `"\uD800"`, `"\uDC00"`, `"\u00zz"`, "\"\xff\"", "1", "true", "null"}) {
		buffer: [64]u8
		member := fmt.bprintf(buffer[:], `"#bigint":%s`, token)
		expect_row_replacement(t, `"#bigint":"1"`, member, .Invalid)
	}
	expect_row_replacement(t, `"#bigint":"1"`, `"#bigint":[]`, .Bounds)
	expect_row_replacement(t, `"#bigint":"1"`, `"#bigint":"4294967296"`, .Bounds)
	expect_row_replacement(t, `"#bigint":"1"`, `"#bigint":"1361129467683753853853498429727072845824"`, .Bounds)
	for mutation in ([?]struct{before, after: string}{
		{`"#meta":`, `"meta":`},
		{`"#meta":`, `"#META":`},
		{`"#meta":`, `"\u0023meta":{"index":0},"#meta":`},
		{`"index":0`, `"index":0,"index":0`},
		{`"index":0`, `"index":0,"\u0069ndex":0`},
		{`"index":0`, `"index":0,"extra":0`},
		{`"index":0`, ``},
		{`"audit":`, `"aud\u0069t":{},"audit":`},
		{`"cursor":`, `"audit":`},
		{`"pc":{"#bigint":"1"},`, ``},
		{`"lane":`, `"p\u0063":`},
		{`"scope":`, `"extra":`},
		{`"effect":`, `"Effect":`},
		{`"next":`, `"e\u0066fect":`},
		{`"#bigint":"1"`, ``},
		{`"#bigint":"1"`, `"#bigint":"1","#bigint":"1"`},
		{`"#bigint":"1"`, `"#bigint":"1","\u0023bigint":"1"`},
		{`"#bigint":"1"`, `"#bigint":"1","extra":"1"`},
		{`"#bigint":"1"`, `"#BigInt":"1"`},
	}) {
		expect_row_replacement(t, mutation.before, mutation.after, .Invalid)
	}
	expect_row_replacement(t, `"#meta"`, `"\u0023m\u0065ta"`, .None)
	expect_row_replacement(t, `"pc"`, `"p\u0063"`, .None)
	expect_row_replacement(t, `"#bigint":"1"`, `"\u0023bigint":"\u0031"`, .None)

	source := transmute([]u8)string(INITIAL_ROW_WIRE)
	for end in 0..<len(source) {
		row, err := decode_row(source[:end], 0)
		testing.expectf(t, err == .Invalid && row == Row{}, "accepted prefix of %d bytes", end)
	}
	wire := INITIAL_ROW_WIRE + "{}"
	row, err := decode_row(transmute([]u8)string(wire), 0)
	testing.expect_value(t, err, dd.Error.Invalid)
	testing.expect_value(t, row, Row{})

	// JSON object members are unordered, unlike the trace's vars array.
	wire = " \r\n" + `{"cursor":` + INITIAL_CURSOR_WIRE + `,"audit":` + INITIAL_CURSOR_WIRE +
		`,"edge":{"next":{"#bigint":"1"},"effect":{"#bigint":"0"},"output":{"#bigint":"0"},"disposition":{"#bigint":"0"},"sample":{"#bigint":"0"},"offer":{"#bigint":"0"}},"#meta":{"index":0}}` + "\t"
	row, err = decode_row(transmute([]u8)wire, 0)
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, row, TEST_INITIAL_ROW)
}

@(test)
approval_row_preflight_and_allocation_refusal :: proc(t: ^testing.T) {
	oversized: [4096]u8
	for &byte in oversized do byte = '1'
	backing := context.allocator
	context.allocator = mem.nil_allocator()
	valid, alloc_err := decode_row(transmute([]u8)string(INITIAL_ROW_WIRE), 0)
	deep, depth_err := decode_row(transmute([]u8)string(`{"a":{"b":{"c":{"d":0}}}}`), 0)
	array, array_err := decode_row(transmute([]u8)string(`[[[[]]]]`), 0)
	wide, wide_err := decode_row(oversized[:], 0)
	context.allocator = backing
	testing.expect_value(t, valid, Row{})
	testing.expect_value(t, alloc_err, dd.Error.Allocation)
	testing.expect_value(t, deep, Row{})
	testing.expect_value(t, depth_err, dd.Error.Bounds)
	testing.expect_value(t, array, Row{})
	testing.expect_value(t, array_err, dd.Error.Bounds)
	testing.expect_value(t, wide, Row{})
	testing.expect_value(t, wide_err, dd.Error.Bounds)

	for &byte in oversized do byte = ' '
	buffer: [4800]u8
	copy(buffer[:], oversized[:])
	count := copy(buffer[len(oversized):], INITIAL_ROW_WIRE)
	row, err := decode_row(buffer[:len(oversized) + count], 0)
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, row, TEST_INITIAL_ROW)
}

@(private = "file")
Row_Failure_Allocator :: struct {
	backing: mem.Allocator,
	calls, fail_at: int,
}

@(private = "file")
allocate_row_with_failure :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	failure := (^Row_Failure_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		call := failure.calls
		failure.calls += 1
		if call == failure.fail_at do return nil, .Out_Of_Memory
	}
	return failure.backing.procedure(failure.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
approval_row_allocation_failure_at_each_acquisition :: proc(t: ^testing.T) {
	source := transmute([]u8)string(INITIAL_ROW_WIRE)
	backing := context.allocator

	probe := Row_Failure_Allocator{backing = backing, fail_at = -1}
	context.allocator = {allocate_row_with_failure, &probe}
	row, err := decode_row(source, 0)
	context.allocator = backing
	if !testing.expect_value(t, err, dd.Error.None) do return
	testing.expect_value(t, row, TEST_INITIAL_ROW)
	if !testing.expect(t, probe.calls > 0) do return

	for fail_at in 0..<probe.calls {
		failure := Row_Failure_Allocator{backing = backing, fail_at = fail_at}
		context.allocator = {allocate_row_with_failure, &failure}
		row, err = decode_row(source, 0)
		context.allocator = backing
		if err == .None {
			// Arena destruction may try to pool a block before freeing it.
			// Failure there must leave an already decoded value intact.
			testing.expect(t, fail_at > 0)
			testing.expect_value(t, row, TEST_INITIAL_ROW)
		} else {
			testing.expect_value(t, err, dd.Error.Allocation)
			testing.expect_value(t, row, Row{})
		}
	}
}
