#+test

package main

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import dd "../../../odin/desktopdelivery"

// Bounds and example timestamps come from the independently reviewed Q
// pin table. Row literals below are synthetic and follow the documented
// wire contract. They carry no retained evidence or replay credit.
@(private = "file")
TEST_DIRECTED_TRACE :: Limits{depth = 5, trace_bytes = 316587, trace_rows = 708}
@(private = "file")
TEST_CONTINUATION_TRACE :: Limits{depth = 5, trace_bytes = 136657, trace_rows = 305}
@(private = "file")
TEST_SEEDED_TRACE :: Limits{depth = 5, trace_bytes = 459550, trace_rows = 1025}
@(private = "file")
TRACE_METADATA_FIELDS :: `"format":"ITF","format-description":"https://apalache-mc.org/docs/adr/015adr-trace.html",` +
	`"source":"specs/desktopimageapproval.qnt","status":"ok",`
@(private = "file")
TRACE_DESCRIPTION_PREFIX :: `"description":"Created by Quint on Fri Jan 01 2027 `
@(private = "file")
TRACE_DESCRIPTION_SUFFIX :: ` GMT+0900 (Japan Standard Time)","timestamp":`
@(private = "file")
TRACE_DIRECTED_META :: "{" + TRACE_METADATA_FIELDS + TRACE_DESCRIPTION_PREFIX + "06:48:09" +
	TRACE_DESCRIPTION_SUFFIX + "1798753689994}"
@(private = "file")
TRACE_CONTINUATION_META :: "{" + TRACE_METADATA_FIELDS + TRACE_DESCRIPTION_PREFIX + "06:59:03" +
	TRACE_DESCRIPTION_SUFFIX + "1798754343440}"
@(private = "file")
TRACE_SEEDED_META :: "{" + TRACE_METADATA_FIELDS + TRACE_DESCRIPTION_PREFIX + "07:11:10" +
	TRACE_DESCRIPTION_SUFFIX + "1798755070477}"
@(private = "file")
TRACE_VARS :: `["audit","cursor","edge"]`
@(private = "file")
TRACE_AT_ONE :: `{"pc":{"#bigint":"1"},"lane":{"#bigint":"0"},"number":{"#bigint":"0"},"carry":{"#bigint":"0"},"scope":{"#bigint":"0"}}`
@(private = "file")
TRACE_AT_TWO :: `{"pc":{"#bigint":"2"},"lane":{"#bigint":"0"},"number":{"#bigint":"0"},"carry":{"#bigint":"0"},"scope":{"#bigint":"0"}}`
@(private = "file")
TRACE_INIT :: `{"#meta":{"index":0},"audit":` + TRACE_AT_ONE + `,"cursor":` + TRACE_AT_ONE +
	`,"edge":{"offer":{"#bigint":"0"},"sample":{"#bigint":"0"},"disposition":{"#bigint":"0"},"output":{"#bigint":"0"},"effect":{"#bigint":"0"},"next":{"#bigint":"1"}}}`
@(private = "file")
TRACE_STEP :: `{"#meta":{"index":1},"audit":` + TRACE_AT_ONE + `,"cursor":` + TRACE_AT_TWO +
	`,"edge":{"offer":{"#bigint":"2"},"sample":{"#bigint":"1"},"disposition":{"#bigint":"4"},"output":{"#bigint":"0"},"effect":{"#bigint":"0"},"next":{"#bigint":"2"}}}`
@(private = "file")
TRACE_REPEAT_FIELDS :: `,"audit":` + TRACE_AT_TWO + `,"cursor":` + TRACE_AT_TWO +
	`,"edge":{"offer":{"#bigint":"2"},"sample":{"#bigint":"1"},"disposition":{"#bigint":"4"},"output":{"#bigint":"0"},"effect":{"#bigint":"0"},"next":{"#bigint":"2"}}}`
@(private = "file")
TRACE_REPEAT :: `{"#meta":{"index":2}` + TRACE_REPEAT_FIELDS
@(private = "file")
TRACE_MEMBERS :: `"#meta":` + TRACE_DIRECTED_META + `,"vars":` + TRACE_VARS
@(private = "file")
TRACE_HEAD :: "{" + TRACE_MEMBERS + `,"states":[`
@(private = "file")
TRACE_TWO :: TRACE_HEAD + TRACE_INIT + "," + TRACE_STEP + "]}"
@(private = "file")
TRACE_THREE :: TRACE_HEAD + TRACE_INIT + "," + TRACE_STEP + "," + TRACE_REPEAT + "]}"
@(private = "file")
TRACE_WANT_INIT :: Row{{1, 0, 0, 0, 0}, {1, 0, 0, 0, 0}, {0, 0, 0, 0, 0, 1}}
@(private = "file")
TRACE_WANT_STEP :: Row{{1, 0, 0, 0, 0}, {2, 0, 0, 0, 0}, {2, 1, 4, 0, 0, 2}}
@(private = "file")
TRACE_WANT_REPEAT :: Row{{2, 0, 0, 0, 0}, {2, 0, 0, 0, 0}, {2, 1, 4, 0, 0, 2}}
@(private = "file")
TRACE_SENTINEL :: Row{edge = {offer = 99}}

@(private = "file")
trace_entry :: proc(source: []u8, count: u64) -> Entry {
	return {name = "test.itf.json", rows = count, bytes = u64(len(source)), sha256 = dd.digest_bytes(source)}
}

@(private = "file")
trace_test_decode :: proc(wire: string, count: u64, limits: Limits, storage: []Row) -> (int, Issue) {
	source := transmute([]u8)wire
	return decode_trace(source, trace_entry(source, count), limits, storage)
}

@(private = "file")
expect_trace_replacement :: proc(
	t: ^testing.T, wire, from, to: string, count: u64, limits: Limits, want: Issue,
) {
	at := strings.index(wire, from)
	if !testing.expect(t, at >= 0) do return
	buffer, alloc_err := make([]u8, len(wire) - len(from) + len(to), context.allocator)
	if !testing.expect_value(t, alloc_err, mem.Allocator_Error.None) do return
	defer delete(buffer, context.allocator)
	n := copy(buffer, wire[:at])
	n += copy(buffer[n:], to)
	copy(buffer[n:], wire[at + len(from):])
	store: [3]Row
	got, issue := trace_test_decode(string(buffer), count, limits, store[:])
	testing.expect_value(t, got, 0)
	testing.expect_value(t, issue, want)
	testing.expect_value(t, store, [3]Row{})
}

@(test)
approval_trace_decodes_complete_ordered_prefix :: proc(t: ^testing.T) {
	for wire in ([?]string{
		TRACE_THREE,
		"\n " + `{"st\u0061tes":[` + TRACE_INIT + "," + TRACE_STEP + "," + TRACE_REPEAT +
			`],"vars":["aud\u0069t","cursor","edge"],"\u0023meta":` + TRACE_DIRECTED_META + "}\r\n\t",
	}) {
		rows := [4]Row{TRACE_SENTINEL, TRACE_SENTINEL, TRACE_SENTINEL, TRACE_SENTINEL}
		count, issue := trace_test_decode(wire, 3, TEST_DIRECTED_TRACE, rows[:])
		testing.expect_value(t, count, 3)
		testing.expect_value(t, issue, Issue{})
		testing.expect_value(t, rows, [4]Row{TRACE_WANT_INIT, TRACE_WANT_STEP, TRACE_WANT_REPEAT, TRACE_SENTINEL})
	}

	// A separately pinned, complete two-row envelope is valid. The same
	// bytes with a manifest demanding three rows are an omission.
	rows: [3]Row
	// The manifest digest and length were measured independently over the
	// literal TRACE_TWO. This joins the real manifest and trace readers.
	manifest := "2\ttest.itf.json\t1194\taa2acd2a710c349ed1afa553ad36bc0c44f729a216273e5794a95d8a3a71f062\n"
	entries: [1]Entry
	entry_count, manifest_err := decode_manifest(transmute([]u8)manifest, entries[:])
	if !testing.expect_value(t, manifest_err, dd.Error.None) do return
	if !testing.expect_value(t, entry_count, 1) do return
	count, issue := decode_trace(transmute([]u8)string(TRACE_TWO), entries[0], TEST_DIRECTED_TRACE, rows[:])
	testing.expect_value(t, count, 2)
	testing.expect_value(t, issue, Issue{})
	testing.expect_value(t, rows, [3]Row{TRACE_WANT_INIT, TRACE_WANT_STEP, {}})
	count, issue = trace_test_decode(TRACE_TWO, 3, TEST_DIRECTED_TRACE, rows[:])
	testing.expect_value(t, count, 0)
	testing.expect_value(t, issue, Issue{.Membership, "Trace_Envelope", "rows", -1, -1})
}

@(test)
approval_trace_matches_exact_bytes_digest_and_storage :: proc(t: ^testing.T) {
	source := transmute([]u8)string(TRACE_TWO)
	entry := trace_entry(source, 2)
	rows := [2]Row{TRACE_SENTINEL, TRACE_SENTINEL}
	bad := entry
	bad.sha256[31] ~= 1
	short := source[:len(source)-1]
	for probe in ([?]struct{wire: []u8, pin: Entry, cap: int, want: Issue}{
		{short, entry, 2, {.Pin, "Trace_Pin", "bytes", -1, -1}},
		{source, bad, 2, {.Pin, "Trace_Pin", "sha256", -1, -1}},
		{source, entry, 1, {.Allocation, "Trace_Output", "rows", -1, -1}},
		{source, entry, 0, {.Allocation, "Trace_Output", "rows", -1, -1}},
	}) {
		count, issue := decode_trace(probe.wire, probe.pin, TEST_DIRECTED_TRACE, rows[:probe.cap])
		testing.expect_value(t, count, 0)
		testing.expect_value(t, issue, probe.want)
		testing.expect_value(t, rows, [2]Row{TRACE_SENTINEL, TRACE_SENTINEL})
	}
	for limits in ([?]Limits{
		{}, {depth = 6, trace_bytes = 316587, trace_rows = 708},
		{depth = 5, trace_bytes = 316588, trace_rows = 708},
		{depth = 5, trace_bytes = 316587, trace_rows = 305},
	}) {
		count, issue := decode_trace(source, entry, limits, rows[:])
		testing.expect_value(t, count, 0)
		testing.expect_value(t, issue, Issue{.Authority, "Trace_Pin", "limits", -1, -1})
	}
}

@(test)
approval_trace_validates_metadata_schema_and_corpus_windows :: proc(t: ^testing.T) {
	for probe in ([?]struct{meta: string, limits: Limits}{
		{TRACE_DIRECTED_META, TEST_DIRECTED_TRACE},
		{TRACE_CONTINUATION_META, TEST_CONTINUATION_TRACE},
		{TRACE_SEEDED_META, TEST_SEEDED_TRACE},
		// Inclusive high endpoints from the same review, with descriptions
		// independently converted to JST whole seconds.
		{"{" + TRACE_METADATA_FIELDS + TRACE_DESCRIPTION_PREFIX + "06:58:49" +
			TRACE_DESCRIPTION_SUFFIX + "1798754329844}", TEST_DIRECTED_TRACE},
		{"{" + TRACE_METADATA_FIELDS + TRACE_DESCRIPTION_PREFIX + "06:59:37" +
			TRACE_DESCRIPTION_SUFFIX + "1798754377467}", TEST_CONTINUATION_TRACE},
		{"{" + TRACE_METADATA_FIELDS + TRACE_DESCRIPTION_PREFIX + "07:11:25" +
			TRACE_DESCRIPTION_SUFFIX + "1798755085288}", TEST_SEEDED_TRACE},
	}) {
		buf: [1024]u8
		wire := fmt.bprintf(buf[:], `{{"#meta":%s,"vars":%s,"states":[%s]}}`, probe.meta, TRACE_VARS, TRACE_INIT)
		rows: [1]Row
		count, issue := trace_test_decode(wire, 1, probe.limits, rows[:])
		testing.expect_value(t, count, 1)
		testing.expect_value(t, issue, Issue{})
		testing.expect_value(t, rows[0], TRACE_WANT_INIT)
	}
	stage :: "Trace_Envelope"
	for probe in ([?]struct{from, to: string, err: dd.Error, field: string}{
		{`"format":"ITF"`, `"format":"Q"`, .Invalid, "#meta.format"},
		{`"status":"ok"`, `"status":"fail"`, .Invalid, "#meta.status"},
		{`"status":"ok",`, "", .Invalid, "#meta"},
		{`"status":"ok"`, `"status":"ok","extra":null`, .Invalid, "#meta"},
		{`"status":"ok"`, `"extra":"ok"`, .Invalid, "#meta"},
		{`"status":"ok"`, `"st\u0061tus":"ok","status":"ok"`, .Invalid, "#meta"},
		{"desktopimageapproval.qnt", "desktopimagework.qnt", .Invalid, "#meta.source"},
		{"adr-trace.html", "bad-trace.html", .Invalid, "#meta.format-description"},
		{"Fri Jan", "Sat Jan", .Invalid, "#meta.description"},
		{"06:48:09", "06:48:10", .Invalid, "#meta.description"},
		{"06:48:09", "6:48:09", .Bounds, "#meta.description"},
		{"06:48:09", "006:48:09", .Bounds, "#meta.description"},
		{"Quint", "\xc0\xafint", .Invalid, "#meta"},
		{"1798753689994", `"1798753689994"`, .Invalid, "#meta.timestamp"},
		{"1798753689994", "null", .Invalid, "#meta.timestamp"},
		{"1798753689994", "01798753689994", .Invalid, "#meta"},
		{"1798753689994", "1798753689994.0", .Invalid, "#meta"},
		{"1798753689994", "1798753689994e0", .Invalid, "#meta"},
		{"1798753689994", "-1798753689994", .Invalid, "#meta.timestamp"},
		{"1798753689994", "179875368999", .Bounds, "#meta.timestamp"},
		{"1798753689994", "17987536899940", .Bounds, "#meta.timestamp"},
		{"1798753689994", "1798753689993", .Bounds, "#meta.timestamp"},
		{"1798753689994", "1798754329845", .Bounds, "#meta.timestamp"},
		{"1798753689994", "1798754343440", .Bounds, "#meta.timestamp"},
	}) {
		expect_trace_replacement(t, TRACE_TWO, probe.from, probe.to, 2, TEST_DIRECTED_TRACE,
			{probe.err, stage, probe.field, -1, -1})
	}
}

@(test)
approval_trace_rejects_envelope_aliases_omissions_and_trailing_data :: proc(t: ^testing.T) {
	stage :: "Trace_Envelope"
	for probe in ([?]struct{wire: string, rows: u64, want: Issue}{
		{TRACE_TWO + "{}", 2, {.Invalid, "Trace_Frame", "", -1, -1}},
		{TRACE_TWO[:len(TRACE_TWO) - 1], 2, {.Invalid, "Trace_Frame", "", -1, -1}},
		{"{" + TRACE_MEMBERS + "}", 2, {.Invalid, "Trace_Frame", "", -1, -1}},
		{TRACE_TWO[:len(TRACE_TWO) - 1] + `,"extra":0}`, 2, {.Invalid, "Trace_Frame", "", -1, -1}},
		{TRACE_HEAD + "]}", 1, {.Membership, stage, "rows", -1, -1}},
		{TRACE_THREE, 2, {.Membership, stage, "rows", -1, -1}},
		{TRACE_TWO, 0, {.Invalid, "Trace_Pin", "rows", -1, -1}},
		{"{" + TRACE_MEMBERS + `,"states":{}}`, 1, {.Invalid, stage, "states", -1, -1}},
		{`{"vars":` + TRACE_VARS + `,"v\u0061rs":` + TRACE_VARS + `,"states":[]}`, 1, {.Invalid, stage, "key", -1, -1}},
		{`{"vars":` + TRACE_VARS + `,"#meta":` + TRACE_DIRECTED_META + `,"\u0023meta":` + TRACE_DIRECTED_META + "}", 1,
			{.Invalid, stage, "key", -1, -1}},
		{`{"states":[` + TRACE_INIT + "]," + TRACE_MEMBERS + "}", 2, {.Membership, stage, "rows", -1, -1}},
	}) {
		rows: [3]Row
		count, issue := trace_test_decode(probe.wire, probe.rows, TEST_DIRECTED_TRACE, rows[:])
		testing.expect_value(t, count, 0)
		testing.expect_value(t, issue, probe.want)
		testing.expect_value(t, rows, [3]Row{})
	}
	for vars in ([?]string{
		`["cursor","audit","edge"]`, `["audit","cursor"]`, `["audit","cursor","edge","added"]`,
		`["audit","audit","edge"]`, `["audit","cursor",0]`, `["audit","cursor","\uD800"]`,
	}) {
		expect_trace_replacement(t, TRACE_TWO, TRACE_VARS, vars, 2, TEST_DIRECTED_TRACE, {.Invalid, stage, "vars", -1, -1})
	}
}

@(test)
approval_trace_late_row_index_and_link_leave_no_prefix :: proc(t: ^testing.T) {
	source := transmute([]u8)string(TRACE_THREE)
	for probe in ([?]struct{bad_row: string, err: dd.Error, stage, field: string}{
		{`{"#meta":{"index":3}` + TRACE_REPEAT_FIELDS, .Invalid, "Trace_Row", "states"},
		{`{"#meta":{"index":1}` + TRACE_REPEAT_FIELDS, .Invalid, "Trace_Row", "states"},
		{`{"#meta":{"index":02}` + TRACE_REPEAT_FIELDS, .Invalid, "Trace_Row", "states"},
		{`{"#meta":{"index":"2"}` + TRACE_REPEAT_FIELDS, .Invalid, "Trace_Row", "states"},
		{`{"#meta":{"index":18446744073709551616}` + TRACE_REPEAT_FIELDS, .Bounds, "Trace_Row", "states"},
		{`{"#meta":{"index":2,"in\u0064ex":2}` + TRACE_REPEAT_FIELDS, .Invalid, "Trace_Row", "states"},
		{`{"#meta":{"index":2},"audit":{"pc":{"#bigint":"2","\u0023bigint":"2"},` +
			TRACE_REPEAT_FIELDS[len(`,"audit":{"pc":{"#bigint":"2"},`):], .Invalid, "Trace_Row", "states"},
		{`{"#meta":{"index":2}` + TRACE_REPEAT_FIELDS[:len(TRACE_REPEAT_FIELDS)-1] + `,"\u0061udit":` + TRACE_AT_TWO + "}",
			.Invalid, "Trace_Row", "states"},
		{`{"#meta":{"index":2}` + TRACE_REPEAT_FIELDS[:len(TRACE_REPEAT_FIELDS)-1] + `,"bad\ud800":0}`,
			.Invalid, "Trace_Row", "states"},
		{`{"#meta":{"index":2}` + TRACE_REPEAT_FIELDS[:len(TRACE_REPEAT_FIELDS)-1] + `,"bad\u0000":0}`,
			.Invalid, "Trace_Row", "states"},
		{`{"#meta":{"index":2}` + TRACE_INIT[len(`{"#meta":{"index":0}`):], .Invalid, "Trace_Row", "states"},
		{`{"#meta":{"index":2}` + TRACE_REPEAT_FIELDS[:len(`,"audit":`)] + TRACE_AT_ONE +
			TRACE_REPEAT_FIELDS[len(`,"audit":` + TRACE_AT_TWO):], .Invalid, "Trace_Link", "audit"},
	}) {
		buf: [2048]u8
		at := len(TRACE_THREE) - len(TRACE_REPEAT) - len("]}")
		n := copy(buf[:], source[:at])
		n += copy(buf[n:], probe.bad_row)
		n += copy(buf[n:], "]}")
		rows := [4]Row{TRACE_SENTINEL, TRACE_SENTINEL, TRACE_SENTINEL, TRACE_SENTINEL}
		count, issue := decode_trace(buf[:n], trace_entry(buf[:n], 3), TEST_DIRECTED_TRACE, rows[:])
		testing.expect_value(t, count, 0)
		testing.expect_value(t, issue, Issue{probe.err, probe.stage, probe.field, -1, 2})
		testing.expect_value(t, rows, [4]Row{{}, {}, TRACE_SENTINEL, TRACE_SENTINEL})
	}
}

@(test)
approval_trace_frames_depth_counts_and_every_incomplete_prefix_before_parse :: proc(t: ^testing.T) {
	source := transmute([]u8)string(TRACE_TWO)
	rows: [2]Row
	backing := context.allocator
	for n in 0..<len(source) {
		entry := trace_entry(source[:n], 2)
		context.allocator = mem.nil_allocator()
		count, issue := decode_trace(source[:n], entry, TEST_DIRECTED_TRACE, rows[:])
		context.allocator = backing
		testing.expect_value(t, count, 0)
		if n == 0 {
			testing.expect_value(t, issue, Issue{.Pin, "Trace_Pin", "bytes", -1, -1})
		} else {
			testing.expect_value(t, issue, Issue{.Invalid, "Trace_Frame", "", -1, -1})
		}
	}
	for wire in ([?]string{
		TRACE_HEAD + `{"audit":{"pc":{"#bigint":{"deep":0}}}}]}`,
		`{"states":[` + TRACE_INIT + `],"vars":` + TRACE_VARS + `,"#meta":{"deep":[[[[]]]]}}`,
	}) {
		context.allocator = mem.nil_allocator()
		count, issue := trace_test_decode(wire, 1, TEST_DIRECTED_TRACE, rows[:])
		context.allocator = backing
		testing.expect_value(t, count, 0)
		testing.expect_value(t, issue, Issue{.Bounds, "Trace_Frame", "", -1, -1})
	}

	// The array has 709 elements, including an intentionally non-row value
	// at slot zero. The corpus bound must win before parsing, even with
	// states first and its decoded name escaped.
	buf: [2048]u8
	n := copy(buf[:], `{"st\u0061tes":[0`)
	for _ in 1..=708 do n += copy(buf[n:], ",0")
	n += copy(buf[n:], "]," + TRACE_MEMBERS + "}")
	context.allocator = mem.nil_allocator()
	count, issue := trace_test_decode(string(buf[:n]), 708, TEST_DIRECTED_TRACE, rows[:])
	context.allocator = backing
	testing.expect_value(t, count, 0)
	testing.expect_value(t, issue, Issue{.Bounds, "Trace_Frame", "", -1, -1})
}

@(test)
approval_trace_checks_corpus_boundaries_and_last_index :: proc(t: ^testing.T) {
	// The short continuation-sized sample covers positions 23 and 24.
	// The synthetic seeded sample reaches the independently indexed
	// 1,025-row length. The coordinator retains both original sequences.
	for probe in ([?]struct{meta: string, limits: Limits, count: int}{
		{TRACE_DIRECTED_META, TEST_DIRECTED_TRACE, 708},
		{TRACE_CONTINUATION_META, TEST_CONTINUATION_TRACE, 305},
		{TRACE_CONTINUATION_META, TEST_CONTINUATION_TRACE, 25},
		{TRACE_SEEDED_META, TEST_SEEDED_TRACE, 1025},
	}) {
		cap := int(probe.limits.trace_bytes)
		wire, wire_err := make([]u8, cap + 1, context.allocator)
		if !testing.expect_value(t, wire_err, mem.Allocator_Error.None) do return
		defer delete(wire, context.allocator)
		rows, row_err := make([]Row, probe.count, context.allocator)
		if !testing.expect_value(t, row_err, mem.Allocator_Error.None) do return
		defer delete(rows, context.allocator)

		n := copy(wire, `{"#meta":`)
		n += copy(wire[n:], probe.meta)
		n += copy(wire[n:], `,"vars":` + TRACE_VARS + `,"states":[` + TRACE_INIT + "," + TRACE_STEP)
		final_index_end := 0
		for index in 2..<probe.count {
			encoded := fmt.bprintf(wire[n:], `,{{"#meta":{{"index":%d}}`, index)
			n += len(encoded)
			final_index_end = n
			n += copy(wire[n:], TRACE_REPEAT_FIELDS)
		}
		n += copy(wire[n:], "]}")
		if !testing.expect(t, n < cap) do return
		for &byte in wire[n:] do byte = ' '
		entry := trace_entry(wire[:cap], u64(probe.count))
		count, issue := decode_trace(wire[:cap], entry, probe.limits, rows)
		testing.expect_value(t, count, probe.count)
		testing.expect_value(t, issue, Issue{})
		testing.expect_value(t, rows[0], TRACE_WANT_INIT)
		testing.expect_value(t, rows[1], TRACE_WANT_STEP)
		for row in rows[2:] do testing.expect_value(t, row, TRACE_WANT_REPEAT)

		count, issue = decode_trace(wire, trace_entry(wire, entry.rows), probe.limits, rows)
		testing.expect_value(t, count, 0)
		testing.expect_value(t, issue, Issue{.Bounds, "Trace_Pin", "trace_bytes", -1, -1})
		too_many := entry
		too_many.rows = probe.limits.trace_rows + 1
		count, issue = decode_trace(wire[:cap], too_many, probe.limits, rows)
		testing.expect_value(t, count, 0)
		testing.expect_value(t, issue, Issue{.Bounds, "Trace_Pin", "trace_rows", -1, -1})

		// Replace the last digit without changing any span or its length.
		last_digit := &wire[final_index_end - 2]
		last_digit^ = '1' if last_digit^ == '0' else '0'
		entry = trace_entry(wire[:cap], entry.rows)
		count, issue = decode_trace(wire[:cap], entry, probe.limits, rows)
		testing.expect_value(t, count, 0)
		testing.expect_value(t, issue, Issue{.Invalid, "Trace_Row", "states", -1, probe.count - 1})
		for row in rows[:probe.count - 1] do testing.expect_value(t, row, Row{})
		testing.expect_value(t, rows[probe.count - 1], TRACE_WANT_REPEAT)
	}
}

@(private = "file")
Trace_Test_Allocator :: struct {
	backing: mem.Allocator,
	blocks, refuse: int,
}

@(private = "file")
trace_test_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	state := (^Trace_Test_Allocator)(data)
	if mode == .Alloc && size == 4096 {
		state.blocks += 1
		if state.blocks == state.refuse do return nil, .Out_Of_Memory
	}
	return state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
approval_trace_allocation_refusals_do_not_publish_rows :: proc(t: ^testing.T) {
	source := transmute([]u8)string(TRACE_THREE)
	entry := trace_entry(source, 3)
	backing := context.allocator
	state := Trace_Test_Allocator{backing = backing}
	// lifetime: the backing state outlives the envelope and row arenas.
	allocator := mem.Allocator{procedure = trace_test_allocate, data = &state}
	rows: [3]Row
	context.allocator = allocator
	count, issue := decode_trace(source, entry, TEST_DIRECTED_TRACE, rows[:])
	context.allocator = backing
	if !testing.expect_value(t, count, 3) do return
	if !testing.expect_value(t, issue, Issue{}) do return
	if !testing.expect(t, state.blocks >= 4) do return
	total := state.blocks
	saw_late_refusal := false
	for refusal in 1..=total {
		rows = {}
		state.blocks, state.refuse = 0, refusal
		context.allocator = allocator
		count, issue = decode_trace(source, entry, TEST_DIRECTED_TRACE, rows[:])
		context.allocator = backing
		testing.expect_value(t, count, 0)
		testing.expect_value(t, issue.err, dd.Error.Allocation)
		if refusal == 1 {
			testing.expect_value(t, issue, Issue{.Allocation, "Trace_Envelope", "key", -1, -1})
		} else if issue.stage == "Trace_Row" {
			testing.expect(t, 0 <= issue.row && issue.row < 3)
			saw_late_refusal ||= issue.row == 2
		} else {
			testing.expect_value(t, issue.stage, "Trace_Envelope")
		}
		testing.expect_value(t, rows, [3]Row{})
	}
	testing.expect(t, saw_late_refusal)
}
