#+test

package main

import "core:fmt"
import "core:mem"
import "core:testing"
import dd "../../../odin/desktopdelivery"

@(private = "file")
TRACE_TEST_META :: `{"format":"ITF","status":"ok","source":"specs/desktopimagework.qnt",` +
	`"format-description":"ITF traces: \\ [ ] { } \" demo","description":"bad initial","timestamp":1234567890123}`
@(private = "file")
TRACE_TEST_VARS :: `["audit","input","output","state"]`
@(private = "file")
TRACE_TEST_ENVELOPE :: `{"#meta":` + TRACE_TEST_META + `,"vars":` + TRACE_TEST_VARS + `,"states":[`
@(private = "file")
TRACE_TEST_PREFIX :: TRACE_TEST_ENVELOPE + INIT_ROW_JSON + "," + BAD_BIND_ROW_JSON + "," + STOPPED_PRE_ROW_JSON + ","
@(private = "file")
TRACE_TEST_BAD_INITIAL :: TRACE_TEST_PREFIX + STOPPED_INSPECT_ROW_JSON + "]}"

@(private = "file")
pinned_trace_test_entry :: proc(source: []u8, rows: u64) -> Entry {
	return {name = "iwc_produce_0_bind_badinitial_0002_run.itf.json", rows = rows,
		bytes = u64(len(source)), sha256 = dd.digest_bytes(source)}
}

@(private = "file")
expect_trace_wire :: proc(t: ^testing.T, wire: string, rows: u64, want: dd.Error) {
	source := transmute([]u8)wire
	// Pin each supplied wire independently of the validator so inner gate
	// tests reach structure and row checks with an intact size and digest.
	got := validate_trace(source, pinned_trace_test_entry(source, rows), .Directed)
	testing.expect_value(t, got, want)
}

@(test)
work_trace_exact_bytes_and_digest :: proc(t: ^testing.T) {
	source := transmute([]u8)string(TRACE_TEST_BAD_INITIAL)
	entry := pinned_trace_test_entry(source, 4)
	testing.expect_value(t, validate_trace(source, entry, .Directed), dd.Error.None)
	testing.expect_value(t, validate_trace(source, entry, .Invalid), dd.Error.Invalid)

	short := source[:len(source) - 1]
	testing.expect_value(t, validate_trace(short, entry, .Directed), dd.Error.Invalid)
	stale := entry
	stale.sha256[0] ~= 1
	testing.expect_value(t, validate_trace(source, stale, .Directed), dd.Error.Pin)
	altered := transmute([]u8)string(TRACE_TEST_PREFIX +
		`{"#meta":{"index":3},"audit":` + STOPPED_PRODUCE_JSON + `,"input":{"op":"inspec\u0074","sample":{"#bigint":"0"}},` +
		`"state":` + STOPPED_PRODUCE_JSON + `,"output":{"reply":{"#bigint":"6"},"change":{"#bigint":"1"}}}]}`)
	if !testing.expect_value(t, len(altered), len(source)) do return
	testing.expect_value(t, validate_trace(altered, entry, .Directed), dd.Error.Pin)

	// A wire-legal forbidden admission reaches this passive gate unchanged.
	expect_trace_wire(t, TRACE_TEST_PREFIX +
		`{"#meta":{"index":3},"audit":` + STOPPED_PRODUCE_JSON + `,"input":{"op":"inspect","sample":{"#bigint":"0"}},` +
		`"state":` + STOPPED_PRODUCE_JSON + `,"output":{"reply":{"#bigint":"6"},"change":{"#bigint":"12"}}}]}`, 4, .None)
}

@(test)
work_trace_decoded_names_and_exact_envelope :: proc(t: ^testing.T) {
	expect_trace_wire(t, " \t" +
		`{"st\u0061tes":[` + INIT_ROW_JSON + `],"\u0076ars":["\u0061udit","input","output","state"],"\u0023meta":` +
		TRACE_TEST_META + "}\r\n", 1, .None)
	cases := [?]string{
		"null", "[]", "{}",
		TRACE_TEST_BAD_INITIAL + "{}",
		TRACE_TEST_BAD_INITIAL + "\v",
		TRACE_TEST_BAD_INITIAL[:len(TRACE_TEST_BAD_INITIAL)-1] + ",}",
		`{"#meta":` + TRACE_TEST_META + `,"vars":` + TRACE_TEST_VARS + `,"st\u0061tes":[` + INIT_ROW_JSON + `],"states":[]}`,
		// Same member count as a valid root, with the duplicate displacing vars.
		`{"#meta":` + TRACE_TEST_META + `,"\u0023meta":` + TRACE_TEST_META + `,"states":[` + INIT_ROW_JSON + "]}",
		`{"#meta":` + TRACE_TEST_META + `,"variables":` + TRACE_TEST_VARS + `,"states":[` + INIT_ROW_JSON + "]}",
		`{"#meta":` + TRACE_TEST_META + `,"vars":` + TRACE_TEST_VARS + `,"states":{}}`,
		`{"#meta":` + TRACE_TEST_META + `,"vars":` + TRACE_TEST_VARS + `,"states":[` + INIT_ROW_JSON + ",]}",
	}
	for wire in cases do expect_trace_wire(t, wire, 1, .Invalid)

	for vars in ([?]string{`["input","audit","output","state"]`, `["audit","input","state","output"]`,
		`["audit","input","output","output"]`, `["audit","input","output",true]`, `["audit","input","output"]`,
		`["audit","input","output","state","extra"]`, `{"audit":"input","output":"state"}`,
		`["audit","input","output","\uD800"]`}) {
		wire: [1024]u8
		expect_trace_wire(t, fmt.bprintf(wire[:], `{{"#meta":%s,"vars":%s,"states":[%s]}}`,
			TRACE_TEST_META, vars, INIT_ROW_JSON), 1, .Invalid)
	}
}

@(test)
work_trace_original_metadata_shape_and_limits :: proc(t: ^testing.T) {
	meta_start :: `{"format":"ITF","status":"ok","source":"specs/desktopimagework.qnt",`
	meta_text :: meta_start + `"description":"", "format-description":"",`
	metadata := [?]struct {value: string, want: dd.Error}{
		{`[]`, .Invalid},
		{`null`, .Invalid},
		{`{"format":"ITF","status":"ok"}`, .Invalid},
		{`{"format":"itf","status":"ok","source":"specs/desktopimagework.qnt","description":"","format-description":"","timestamp":0}`, .Invalid},
		{`{"format":"ITF","status":"error","source":"specs/desktopimagework.qnt","description":"","format-description":"","timestamp":0}`, .Invalid},
		{`{"format":"ITF","status":"ok","source":"specs/other.qnt","description":"","format-description":"","timestamp":0}`, .Invalid},
		{meta_start + `"description":[],"format-description":"","timestamp":0}`, .Invalid},
		{meta_start + `"description":"","format-description":false,"timestamp":0}`, .Invalid},
		{meta_start + `"description":"","\u0064escription":"","timestamp":0}`, .Invalid},
		{meta_start + `"description":"","extra":"","timestamp":0}`, .Invalid},
		{meta_text + `"timestamp":"0"}`, .Invalid},
		{meta_text + `"timestamp":false}`, .Invalid},
		{meta_text + `"timestamp":-1}`, .Invalid},
		{meta_text + `"timestamp":-0}`, .Invalid},
		{meta_text + `"timestamp":00}`, .Invalid},
		{meta_text + `"timestamp":1.0}`, .Invalid},
		{meta_text + `"timestamp":1e0}`, .Invalid},
		{meta_text + `"timestamp":10000000000000}`, .Bounds},
		{meta_text + `"timestamp":9999999999999}`, .None},
		{meta_text + `"timestamp":0}`, .None},
	}
	for test_case in metadata {
		wire: [1024]u8
		expect_trace_wire(t, fmt.bprintf(wire[:], `{{"#meta":%s,"vars":%s,"states":[%s]}}`,
			test_case.value, TRACE_TEST_VARS, INIT_ROW_JSON), 1, test_case.want)
	}

	// The bounds apply to decoded UTF-8 byte lengths, including escapes.
	fifty :: "01234567890123456789012345678901234567890123456789"
	seventy_three :: fifty + "01234567890123456789012"
	for extra in ([?]string{"", "x"}) {
		want := dd.Error.None if extra == "" else dd.Error.Bounds
		wire: [1024]u8
		checked := fmt.bprintf(wire[:], `{{"#meta":%s"description":"%s\u00e9%s","format-description":"%s","timestamp":0}},"vars":%s,"states":[%s]}}`,
			meta_start, seventy_three, extra, fifty, TRACE_TEST_VARS, INIT_ROW_JSON)
		expect_trace_wire(t, checked, 1, want)
		checked = fmt.bprintf(wire[:], `{{"#meta":%s"description":"","format-description":"%s%s","timestamp":0}},"vars":%s,"states":[%s]}}`,
			meta_start, fifty, extra, TRACE_TEST_VARS, INIT_ROW_JSON)
		expect_trace_wire(t, checked, 1, want)
	}
}

@(test)
work_trace_complete_rows_and_audit_link :: proc(t: ^testing.T) {
	expect_trace_wire(t, TRACE_TEST_ENVELOPE + "]}", 1, .Membership)
	expect_trace_wire(t, TRACE_TEST_ENVELOPE + INIT_ROW_JSON + "]}", 0, .Invalid)
	expect_trace_wire(t, TRACE_TEST_ENVELOPE + INIT_ROW_JSON + "]}", 2, .Membership)
	expect_trace_wire(t, TRACE_TEST_ENVELOPE + INIT_ROW_JSON + "," + BAD_BIND_ROW_JSON + "," + STOPPED_INSPECT_ROW_JSON + "]}", 4, .Membership)
	expect_trace_wire(t, TRACE_TEST_BAD_INITIAL[:len(TRACE_TEST_BAD_INITIAL)-3], 4, .Invalid)
	expect_trace_wire(t, TRACE_TEST_ENVELOPE + INIT_ROW_JSON + "," + BAD_BIND_ROW_JSON + "," + STOPPED_INSPECT_ROW_JSON + "," + STOPPED_PRE_ROW_JSON + "]}", 4, .Invalid)
	expect_trace_wire(t, TRACE_TEST_PREFIX + INIT_ROW_JSON + "]}", 4, .Invalid)

	// Each wrong late row is the fourth item with a fresh byte pin. The
	// audit mismatch is legal in isolation and needs the preceding state.
	late_rows := [?]struct {wire: string, err: dd.Error}{
		{`{"#meta":{"index":3},"audit":` + STOPPED_PRODUCE_JSON + `,"input":{"op":"inspect","sample":{"#bigint":"0"}},"state":` +
			STOPPED_PRODUCE_JSON + `,"output":{"reply":{"#bigint":"8"},"change":{"#bigint":"0"}}}`, .Bounds},
		{`{"#meta":{"index":3,"\u0069ndex":3},` + STOPPED_INSPECT_ROW_JSON[len(`{"#meta":{"index":3},`):], .Invalid},
		{`{"#meta":{"index":-1},` + STOPPED_INSPECT_ROW_JSON[len(`{"#meta":{"index":3},`):], .Invalid},
		{`{"#meta":{"index":3},"audit":` + STOPPED_PRODUCE_JSON + `,"input":{"op":"inspect","sample":{"#bigint":"0"}},"state":` +
			`{"operation":{"#bigint":"2"},"prefix":{"#bigint":"0"},"phase":{"#bigint":"0"},"stopped":true},` +
			`"output":{"reply":{"#bigint":"6"},"change":{"#bigint":"0"}}}`, .Invalid},
		{`{"#meta":{"index":3},"audit":` +
			`{"operation":{"#bigint":"1"},"prefix":{"#bigint":"0"},"phase":{"#bigint":"0"},"stopped":false},` +
			`"input":{"op":"inspect","sample":{"#bigint":"0"}},"state":` + STOPPED_PRODUCE_JSON +
			`,"output":{"reply":{"#bigint":"6"},"change":{"#bigint":"0"}}}`, .Invalid},
		{`{"#meta":{"index":3},"audit":` + STOPPED_PRODUCE_JSON + `,"input":{"op":"inspect","sample":{"#bigint":"0","\u0023bigint":"0"}},"state":` +
			STOPPED_PRODUCE_JSON + `,"output":{"reply":{"#bigint":"6"},"change":{"#bigint":"0"}}}`, .Invalid},
	}
	for test_case in late_rows {
		wire: [2048]u8
		expect_trace_wire(t, fmt.bprintf(wire[:], "%s%s]}", TRACE_TEST_PREFIX, test_case.wire), 4, test_case.err)
	}
}

@(test)
work_trace_exact_corpus_caps :: proc(t: ^testing.T) {
	budgets := [?]struct {corpus: Corpus, bytes, rows: int}{
		{.Directed, 12095, 35},
		{.Seeded, 346681, 1025},
	}
	for budget in budgets {
		allocator := context.allocator
		storage, alloc_err := make([]u8, budget.bytes + 1, allocator)
		if !testing.expect_value(t, alloc_err, mem.Allocator_Error.None) do return
		defer delete(storage, allocator)

		pos := copy(storage, TRACE_TEST_ENVELOPE + INIT_ROW_JSON + "," + BAD_BIND_ROW_JSON)
		for index in 2..<budget.rows {
			index_text: [8]u8
			ordinal := fmt.bprintf(index_text[:], "%d", index)
			row_storage: [512]u8
			row := fmt.bprintf(row_storage[:], "," + ROW_FORMAT, ordinal, STOPPED_PRODUCE_JSON,
				"pre", BIGINT_ZERO_JSON, STOPPED_PRODUCE_JSON, `{"#bigint":"2"}`, BIGINT_ZERO_JSON)
			if !testing.expect(t, len(row) + len("]}") <= budget.bytes - pos) do return
			pos += copy(storage[pos:], row)
		}

		compact_size := pos + copy(storage[pos:], "]}")
		// Pad only outside the complete envelope, leaving the exact row count.
		for &byte in storage[compact_size:] do byte = ' '
		boundary := storage[:budget.bytes]
		entry := pinned_trace_test_entry(boundary, u64(budget.rows))
		testing.expect_value(t, validate_trace(boundary, entry, budget.corpus), dd.Error.None)

		above_bytes := pinned_trace_test_entry(storage, entry.rows)
		testing.expect_value(t, validate_trace(storage, above_bytes, budget.corpus), dd.Error.Bounds)
		testing.expect_value(t, validate_trace(storage, entry, budget.corpus), dd.Error.Bounds)
		testing.expect_value(t, validate_trace(boundary, above_bytes, budget.corpus), dd.Error.Bounds)
		above_rows := entry
		above_rows.rows += 1
		testing.expect_value(t, validate_trace(boundary, above_rows, budget.corpus), dd.Error.Bounds)

		// A full extra row would exceed the directed byte cap. Use an empty
		// object to exercise the array count before allocation or row decoding.
		extra_suffix :: ",{}]}"
		if !testing.expect(t, len(extra_suffix) <= budget.bytes - pos) do return
		extra_size := pos + copy(storage[pos:], extra_suffix)
		extra_row := storage[:extra_size]
		extra_entry := pinned_trace_test_entry(extra_row, entry.rows)
		backing := context.allocator
		context.allocator = mem.nil_allocator()
		over_count := validate_trace(extra_row, extra_entry, budget.corpus)
		context.allocator = backing
		testing.expect_value(t, over_count, dd.Error.Bounds)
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
	// Count arena blocks. The arena can allocate its cleanup bookkeeping
	// during destruction and handles refusal there by freeing the block.
	if mode == .Alloc && size == 4096 {
		state.blocks += 1
		if state.blocks == state.refuse do return nil, .Out_Of_Memory
	}
	return state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
work_trace_allocation_refusal_and_pre_descent_depth :: proc(t: ^testing.T) {
	good := transmute([]u8)string(TRACE_TEST_BAD_INITIAL)
	good_entry := pinned_trace_test_entry(good, 4)
	deep_cases := [?]string{
		TRACE_TEST_ENVELOPE + `{"audit":{"operation":{"#bigint":{"deep":0}}}}]}`,
		`{"#meta":{"description":[[[[[]]]]]},"vars":` + TRACE_TEST_VARS + `,"states":[` + INIT_ROW_JSON + "]}",
	}
	for wire in deep_cases {
		source := transmute([]u8)wire
		entry := pinned_trace_test_entry(source, 1)
		backing := context.allocator
		context.allocator = mem.nil_allocator()
		too_deep := validate_trace(source, entry, .Directed)
		allocated := validate_trace(good, good_entry, .Directed)
		context.allocator = backing
		testing.expect_value(t, too_deep, dd.Error.Bounds)
		testing.expect_value(t, allocated, dd.Error.Allocation)
	}

	backing := context.allocator
	state := Trace_Test_Allocator{backing = backing}
	// lifetime: the parser arenas are destroyed before the call returns.
	allocator := mem.Allocator{procedure = trace_test_allocate, data = &state}
	context.allocator = allocator
	accepted := validate_trace(good, good_entry, .Directed)
	context.allocator = backing
	if !testing.expect_value(t, accepted, dd.Error.None) do return
	if !testing.expect(t, state.blocks >= 5) do return
	total := state.blocks
	for refusal in 1..=total {
		state.blocks, state.refuse = 0, refusal
		context.allocator = allocator
		result := validate_trace(good, good_entry, .Directed)
		context.allocator = backing
		testing.expectf(t, result == .Allocation, "arena block %d of %d returned %v", refusal, total, result)
	}
}
