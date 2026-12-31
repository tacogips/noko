#+test

package main

import "core:fmt"
import "core:mem"
import "core:testing"
import dd "../../../odin/desktopdelivery"

EMPTY_CURSOR_JSON :: `{"operation":{"#bigint":"0"},"prefix":{"#bigint":"0"},"phase":{"#bigint":"0"},"stopped":false}`
STOPPED_PRODUCE_JSON :: `{"operation":{"#bigint":"1"},"prefix":{"#bigint":"0"},"phase":{"#bigint":"0"},"stopped":true}`
INIT_ROW_JSON :: `{"#meta":{"index":0},"audit":` + EMPTY_CURSOR_JSON +
	`,"input":{"op":"init","sample":{"#bigint":"0"}},"state":` + EMPTY_CURSOR_JSON +
	`,"output":{"reply":{"#bigint":"0"},"change":{"#bigint":"0"}}}`
BAD_BIND_ROW_JSON :: `{"#meta":{"index":1},"audit":` + EMPTY_CURSOR_JSON +
	`,"input":{"op":"bind","sample":{"#bigint":"3"}},"state":` + STOPPED_PRODUCE_JSON +
	`,"output":{"reply":{"#bigint":"2"},"change":{"#bigint":"1"}}}`
STOPPED_PRE_ROW_JSON :: `{"#meta":{"index":2},"audit":` + STOPPED_PRODUCE_JSON +
	`,"input":{"op":"pre","sample":{"#bigint":"0"}},"state":` + STOPPED_PRODUCE_JSON +
	`,"output":{"reply":{"#bigint":"2"},"change":{"#bigint":"0"}}}`
STOPPED_INSPECT_ROW_JSON :: `{"#meta":{"index":3},"audit":` + STOPPED_PRODUCE_JSON +
	`,"input":{"op":"inspec\u0074","sample":{"#bigint":"0"}},"state":` + STOPPED_PRODUCE_JSON +
	`,"output":{"reply":{"#bigint":"6"},"change":{"#bigint":"0"}}}`

@(test)
work_row_literal_clean_physical_cut :: proc(t: ^testing.T) {
	// The first physical-new cut of the clean Produce trace, at index 4.
	wire := `{"#meta":{"index":4},` +
		`"audit":{"operation":{"#bigint":"1"},"prefix":{"#bigint":"0"},"phase":{"#bigint":"2"},"stopped":false},` +
		`"input":{"op":"physical","sample":{"#bigint":"1"}},` +
		`"state":{"operation":{"#bigint":"1"},"prefix":{"#bigint":"0"},"phase":{"#bigint":"4"},"stopped":false},` +
		`"output":{"reply":{"#bigint":"1"},"change":{"#bigint":"6"}}}`
	row, err := decode_work(transmute([]u8)wire, 4)
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, row, Row{{1, 0, 2, false}, {.Physical, 1}, {1, 0, 4, false}, {1, 6}})
}

@(test)
work_row_literal_bad_initial_sequence :: proc(t: ^testing.T) {
	stopped := Cursor{1, 0, 0, true}
	// The four retained cuts in 0002, with an escaped spelling of inspect.
	cases := [?]struct {source: string, expected: Row}{
		{INIT_ROW_JSON, {{}, {.Init, 0}, {}, {}}},
		{BAD_BIND_ROW_JSON, {{}, {.Bind, 3}, stopped, {2, 1}}},
		{STOPPED_PRE_ROW_JSON, {stopped, {.Pre, 0}, stopped, {2, 0}}},
		{STOPPED_INSPECT_ROW_JSON, {stopped, {.Inspect, 0}, stopped, {6, 0}}},
	}
	previous: Row
	for test_case, index in cases {
		source: [512]u8
		n := copy(source[:], test_case.source)
		row, err := decode_work(source[:n], u64(index))
		if !testing.expect_value(t, err, dd.Error.None) do return
		for &byte in source do byte = 0
		testing.expect_value(t, row, test_case.expected)
		if index > 0 do testing.expect_value(t, check_work_audit_link(previous, row), dd.Error.None)
		previous = row
	}

	init := cases[0].expected
	bind := cases[1].expected
	inspect := cases[3].expected
	testing.expect_value(t, check_work_audit_link(init, inspect), dd.Error.Invalid)
	testing.expect_value(t, check_work_audit_link(bind, init), dd.Error.Invalid)
	for changed in ([?]Cursor{{2, 0, 0, true}, {1, 1, 0, true}, {1, 0, 2, true}, {1, 0, 0, false}}) {
		probe := inspect
		probe.audit = changed
		testing.expect_value(t, check_work_audit_link(bind, probe), dd.Error.Invalid)
	}
}

// fmt treats braces as format syntax. Double each literal brace in a format.
CURSOR_FORMAT :: `{{"operation":{{"#bigint":"%d"}},"prefix":{{"#bigint":"%d"}},"phase":{{"#bigint":"%d"}},"stopped":%v}}`
ROW_FORMAT :: `{{"#meta":{{"index":%s}},"audit":%s,"input":{{"op":"%s","sample":%s}},"state":%s,"output":{{"reply":%s,"change":%s}}}}`
BIGINT_FORMAT :: `{{"#bigint":"%d"}}`
BIGINT_ZERO_JSON :: `{"#bigint":"0"}`
BIGINT_ONE_JSON :: `{"#bigint":"1"}`

@(test)
work_row_generated_fixture_matches_literal :: proc(t: ^testing.T) {
	audit_storage, state_storage: [128]u8
	audit := fmt.bprintf(audit_storage[:], CURSOR_FORMAT, u8(0), u8(0), u8(0), false)
	state := fmt.bprintf(state_storage[:], CURSOR_FORMAT, u8(1), u8(0), u8(0), true)
	sample_storage, reply_storage: [24]u8
	sample := fmt.bprintf(sample_storage[:], BIGINT_FORMAT, u8(3))
	reply := fmt.bprintf(reply_storage[:], BIGINT_FORMAT, u8(2))
	source: [512]u8
	wire := fmt.bprintf(source[:], ROW_FORMAT, "1", audit, "bind", sample, state, reply, BIGINT_ONE_JSON)
	if !testing.expect_value(t, wire, string(BAD_BIND_ROW_JSON)) do return
	row, err := decode_work(transmute([]u8)wire, 1)
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, row, Row{{}, {.Bind, 3}, {1, 0, 0, true}, {2, 1}})
}

decode_test_letters :: proc(audit, state: Cursor, label: string, sample: u8) -> (Row, dd.Error) {
	audit_storage, state_storage: [128]u8
	audit_json := fmt.bprintf(audit_storage[:], CURSOR_FORMAT, audit.operation, audit.prefix, audit.phase, audit.stopped)
	state_json := fmt.bprintf(state_storage[:], CURSOR_FORMAT, state.operation, state.prefix, state.phase, state.stopped)
	sample_storage: [24]u8
	code := fmt.bprintf(sample_storage[:], BIGINT_FORMAT, sample)
	source: [512]u8
	wire := fmt.bprintf(source[:], ROW_FORMAT, "1", audit_json, label, code, state_json, BIGINT_ONE_JSON, BIGINT_ZERO_JSON)
	return decode_work(transmute([]u8)wire, 1)
}

@(test)
work_row_cursor_boundaries :: proc(t: ^testing.T) {
	legal := [?]Cursor{
		{1, 0, 5, true}, {1, 2, 7, false}, {1, 3, 0, true}, {1, 3, 8, false},
		{2, 1, 6, false}, {2, 2, 8, true}, {3, 2, 4, true},
		{3, 3, 5, true}, {3, 3, 7, false}, {3, 4, 8, true},
	}
	for cursor in legal {
		row, err := decode_test_letters(cursor, cursor, "inspect", 0)
		testing.expect_value(t, err, dd.Error.None)
		testing.expect_value(t, row.audit, cursor)
		testing.expect_value(t, row.state, cursor)
	}
	invalid := [?]Cursor{
		{0, 0, 0, true}, {0, 1, 0, false}, {0, 0, 1, false}, {4, 0, 0, false},
		{1, 4, 0, false}, {2, 3, 0, false}, {3, 5, 0, false},
		{1, 3, 1, false}, {2, 2, 7, false}, {3, 4, 6, true},
		{1, 2, 8, false}, {2, 1, 9, false}, {3, 1, 1, true}, {3, 3, 6, false},
		{1, 2, 5, false}, {2, 1, 5, false}, {3, 2, 5, true},
	}
	for cursor in invalid {
		label := "bind" if cursor.operation == 0 else "inspect"
		// Keep the other cursor legal, with the same operation wherever possible.
		peer := Cursor{min(cursor.operation, 3), 0, 0, false}
		row, err := decode_test_letters(cursor, peer, label, 0)
		testing.expectf(t, err != .None && row == Row{}, "accepted audit %v", cursor)
		row, err = decode_test_letters(peer, cursor, label, 0)
		testing.expectf(t, err != .None && row == Row{}, "accepted state %v", cursor)
	}
	live := Cursor{1, 0, 0, false}
	row, err := decode_test_letters(live, {2, 0, 0, false}, "inspect", 0)
	testing.expect_value(t, err, dd.Error.Invalid)
	testing.expect_value(t, row, Row{})
	row, err = decode_test_letters(live, {}, "inspect", 0)
	testing.expect_value(t, err, dd.Error.Invalid)
	testing.expect_value(t, row, Row{})
}

@(test)
work_row_alphabet_boundaries :: proc(t: ^testing.T) {
	// Each mask is a literal set of legal samples 0..5 in this audit. The
	// decoder receives both allowed and prohibited letters in each context.
	idle := Cursor{1, 0, 0, false}
	full := Cursor{1, 3, 0, true}
	frozen := Cursor{3, 4, 8, true}
	cases := [?]struct {name: string, op: Op, audit: Cursor, samples: bit_set[0..=5]}{
		{"init", .Init, idle, {}},
		{"bind", .Bind, {}, {0, 1, 2, 3, 4, 5}},
		{"bind", .Bind, idle, {}},
		{"pre", .Pre, {}, {}},
		{"pre", .Pre, idle, {0, 1, 2, 3}},
		{"pre", .Pre, full, {0}},
		{"poll", .Poll, {1, 0, 1, false}, {0, 1}},
		{"poll", .Poll, idle, {0}},
		{"start", .Start, {1, 0, 5, true}, {0, 1, 2}},
		{"start", .Start, frozen, {0}},
		{"physical", .Physical, {3, 3, 2, true}, {0, 1, 2, 3, 4, 5}},
		{"physical", .Physical, {1, 2, 2, true}, {0, 1, 3, 4}},
		{"physical", .Physical, {2, 1, 2, false}, {0, 1, 3, 4}},
		{"physical", .Physical, {3, 2, 2, false}, {0, 1, 3, 4}},
		{"physical", .Physical, full, {0}},
		{"observe", .Observe, {1, 0, 2, true}, {0}},
		{"observe", .Observe, {1, 0, 3, true}, {0, 1, 2, 3, 4}},
		{"observe", .Observe, {2, 1, 4, true}, {0, 1, 3, 4}},
		{"observe", .Observe, {3, 3, 5, false}, {0, 1, 2, 3, 4}},
		{"observe", .Observe, {1, 0, 6, false}, {0}},
		{"sync", .Sync, {1, 0, 6, true}, {0, 1, 2}},
		{"sync", .Sync, {1, 0, 7, true}, {0}},
		{"post", .Post, {1, 0, 7, true}, {0, 1, 2}},
		{"post", .Post, {1, 0, 6, true}, {0}},
		{"cross", .Cross, idle, {0, 1}},
		{"cross", .Cross, {1, 0, 1, false}, {0, 2}},
		{"cross", .Cross, {1, 0, 7, true}, {0, 2}},
		{"cross", .Cross, full, {0}},
		{"cross", .Cross, frozen, {0}},
		{"freeze", .Freeze, idle, {0, 1, 2}},
		{"freeze", .Freeze, frozen, {0, 1, 2}},
		{"use", .Use, frozen, {0, 1}},
		{"use", .Use, full, {0}},
		{"mutate", .Mutate, idle, {}},
		{"mutate", .Mutate, full, {0}},
		{"mutate", .Mutate, frozen, {0}},
		{"stop", .Stop, frozen, {0, 1, 2, 3}},
		{"contain", .Contain, idle, {0, 1}},
		{"contain", .Contain, frozen, {0, 1}},
		{"inspect", .Inspect, frozen, {0}},
		{"foreign", .Foreign, frozen, {0}},
		{"PRE", .Pre, idle, {}},
		{"unknown", .Foreign, idle, {}},
	}
	for test_case in cases {
		for ordinal in 0..=6 {
			sample := u8(ordinal)
			state := test_case.audit
			if test_case.name == "bind" && state.operation == 0 {
				state.operation = 1 + sample % 3
				state.stopped = sample >= 3
			}
			row, err := decode_test_letters(test_case.audit, state, test_case.name, sample)
			if ordinal <= 5 && ordinal in test_case.samples {
				expected := Row{test_case.audit, {test_case.op, sample}, state, {1, 0}}
				testing.expectf(t, err == .None && row == expected,
					"%s/%d at %v returned %v, %v", test_case.name, sample, test_case.audit, row, err)
			} else {
				testing.expectf(t, err != .None && row == Row{},
					"accepted %s/%d at %v", test_case.name, sample, test_case.audit)
			}
		}
	}
}

@(test)
work_row_exact_indices_and_integer_forms :: proc(t: ^testing.T) {
	source: [512]u8
	cases := [?]struct {index: string, expected: u64, err: dd.Error}{
		{"1", 1, .None}, {"1024", 1024, .None},
		{"18446744073709551615", max(u64), .None},
		{"18446744073709551616", 0, .Bounds},
		{"1", 2, .Invalid}, {"0", 0, .Invalid}, {"-1", 1, .Invalid},
		{"+1", 1, .Invalid}, {"-0", 0, .Invalid}, {"01", 1, .Invalid},
		{"1.0", 1, .Invalid}, {"1e0", 1, .Invalid}, {`"1"`, 1, .Invalid},
		{BIGINT_ONE_JSON, 1, .Invalid}, {"true", 1, .Invalid},
	}
	for test_case in cases {
		wire := fmt.bprintf(source[:], ROW_FORMAT, test_case.index, EMPTY_CURSOR_JSON, "bind", BIGINT_ZERO_JSON,
			STOPPED_PRODUCE_JSON, BIGINT_ONE_JSON, BIGINT_ONE_JSON)
		row, err := decode_work(transmute([]u8)wire, test_case.expected)
		testing.expectf(t, err == test_case.err, "index %s returned %v, expected %v", test_case.index, err, test_case.err)
		if err != .None do testing.expect_value(t, row, Row{})
	}
	bad_samples := [?]string{
		`{"#bigint":0}`, "0", `"0"`, "false", "null", "[]", "{}",
		`{"#bigint":"0","spare":"0"}`, `{"#bigint":"0","\u0023bigint":"0"}`,
		`{"#bigint":""}`, `{"#bigint":"00"}`, `{"#bigint":"-0"}`, `{"#bigint":"+0"}`,
		`{"#bigint":"0 "}`, `{"#bigint":"0_0"}`, `{"#bigint":"0.0"}`, `{"#bigint":"０"}`,
		`{"#bigint":"256"}`, `{"#bigint":"18446744073709551616"}`,
	}
	for sample in bad_samples {
		wire := fmt.bprintf(source[:], ROW_FORMAT, "1", EMPTY_CURSOR_JSON, "bind", sample,
			STOPPED_PRODUCE_JSON, BIGINT_ONE_JSON, BIGINT_ONE_JSON)
		row, err := decode_work(transmute([]u8)wire, 1)
		testing.expectf(t, err != .None && row == Row{}, "accepted sample %s", sample)
	}
}

@(test)
work_row_preserves_first_field_error :: proc(t: ^testing.T) {
	out_of_range_phase :: `{"operation":{"#bigint":"1"},"prefix":{"#bigint":"0"},"phase":{"#bigint":"9"},"stopped":false}`
	out_of_range_change :: `{"#bigint":"13"}`
	cases := [?]struct {audit, op, state, reply: string, err: dd.Error}{
		{out_of_range_phase, "unknown", STOPPED_PRODUCE_JSON, BIGINT_ONE_JSON, .Bounds},
		{STOPPED_PRODUCE_JSON, "unknown", out_of_range_phase, BIGINT_ONE_JSON, .Invalid},
		{STOPPED_PRODUCE_JSON, "inspect", out_of_range_phase, "false", .Bounds},
		{STOPPED_PRODUCE_JSON, "inspect", STOPPED_PRODUCE_JSON, "false", .Invalid},
		{STOPPED_PRODUCE_JSON, "inspect", STOPPED_PRODUCE_JSON, BIGINT_ONE_JSON, .Bounds},
	}
	source: [512]u8
	for test_case in cases {
		wire := fmt.bprintf(source[:], ROW_FORMAT, "1", test_case.audit, test_case.op,
			BIGINT_ZERO_JSON, test_case.state, test_case.reply, out_of_range_change)
		row, err := decode_work(transmute([]u8)wire, 1)
		testing.expect_value(t, err, test_case.err)
		testing.expect_value(t, row, Row{})
	}
}

@(test)
work_row_initial_shape_and_output_bounds :: proc(t: ^testing.T) {
	source: [512]u8
	cases := [?]struct {
		index, audit, op, sample, state, reply, change: string,
		expected_index: u64,
		err: dd.Error,
	}{
		{"0", EMPTY_CURSOR_JSON, "init", BIGINT_ONE_JSON, EMPTY_CURSOR_JSON, BIGINT_ZERO_JSON, BIGINT_ZERO_JSON, 0, .Invalid},
		{"0", STOPPED_PRODUCE_JSON, "init", BIGINT_ZERO_JSON, EMPTY_CURSOR_JSON, BIGINT_ZERO_JSON, BIGINT_ZERO_JSON, 0, .Invalid},
		{"0", EMPTY_CURSOR_JSON, "init", BIGINT_ZERO_JSON, STOPPED_PRODUCE_JSON, BIGINT_ZERO_JSON, BIGINT_ZERO_JSON, 0, .Invalid},
		{"0", EMPTY_CURSOR_JSON, "init", BIGINT_ZERO_JSON, EMPTY_CURSOR_JSON, BIGINT_ONE_JSON, BIGINT_ZERO_JSON, 0, .Invalid},
		{"0", EMPTY_CURSOR_JSON, "init", BIGINT_ZERO_JSON, EMPTY_CURSOR_JSON, BIGINT_ZERO_JSON, BIGINT_ONE_JSON, 0, .Invalid},
		{"1", EMPTY_CURSOR_JSON, "init", BIGINT_ZERO_JSON, EMPTY_CURSOR_JSON, BIGINT_ZERO_JSON, BIGINT_ZERO_JSON, 1, .Invalid},
		{"1", EMPTY_CURSOR_JSON, "bind", BIGINT_ONE_JSON, STOPPED_PRODUCE_JSON, BIGINT_ZERO_JSON, BIGINT_ZERO_JSON, 1, .Invalid},
		{"1", STOPPED_PRODUCE_JSON, "inspect", BIGINT_ZERO_JSON, STOPPED_PRODUCE_JSON, `{"#bigint":"7"}`, `{"#bigint":"12"}`, 1, .None},
		{"1", STOPPED_PRODUCE_JSON, "inspect", BIGINT_ZERO_JSON, STOPPED_PRODUCE_JSON, `{"#bigint":"8"}`, BIGINT_ZERO_JSON, 1, .Bounds},
		{"1", STOPPED_PRODUCE_JSON, "inspect", BIGINT_ZERO_JSON, STOPPED_PRODUCE_JSON, BIGINT_ONE_JSON, `{"#bigint":"13"}`, 1, .Bounds},
	}
	for test_case, i in cases {
		wire := fmt.bprintf(source[:], ROW_FORMAT, test_case.index, test_case.audit, test_case.op,
			test_case.sample, test_case.state, test_case.reply, test_case.change)
		row, err := decode_work(transmute([]u8)wire, test_case.expected_index)
		testing.expectf(t, err == test_case.err, "case %d returned %v, expected %v", i, err, test_case.err)
		if err == .None {
			testing.expect_value(t, row.output, Output{7, 12})
		} else {
			testing.expect_value(t, row, Row{})
		}
	}
}

@(test)
work_row_strict_json_and_record_shapes :: proc(t: ^testing.T) {
	cases := [?]string{
		"", "{}", "null", "[]", INIT_ROW_JSON + "{}", INIT_ROW_JSON + ",",
		`{` + INIT_ROW_JSON[1:len(INIT_ROW_JSON)-1] + ",}",
		`{"\u0023meta":{"index":0},` + INIT_ROW_JSON[1:],
		`{"#meta":{"index":0,"\u0069ndex":0},` + INIT_ROW_JSON[len(`{"#meta":{"index":0},`):],
		`{"#meta":{"index":0,"other":0},` + INIT_ROW_JSON[len(`{"#meta":{"index":0},`):],
		`{"#meta":{"index":0},"audit":` + EMPTY_CURSOR_JSON + `,"input":{"op":"init","sample":{"#bigint":"0"}},"state":` +
			EMPTY_CURSOR_JSON + `,"reply":{"#bigint":"0"}}`,
	}
	for wire, i in cases {
		row, err := decode_work(transmute([]u8)wire, 0)
		testing.expectf(t, err == .Invalid && row == Row{}, "malformed case %d returned %v, %v", i, row, err)
	}

	bad_cursors := [?]string{
		`{"operation":{"#bigint":"0"},"prefix":{"#bigint":"0"},"phase":{"#bigint":"0"},"stopped":0}`,
		`{"operation":{"#bigint":"0"},"prefix":{"#bigint":"0"},"phase":{"#bigint":"0"},"stopped":"false"}`,
		`{"operation":{"#bigint":"0"},"prefix":{"#bigint":"0"},"phase":{"#bigint":"0"},"stopped":false,"extra":false}`,
		`{"operation":{"#bigint":"0"},"prefix":{"#bigint":"0"},"phase":{"#bigint":"0"},"\u0070hase":{"#bigint":"0"}}`,
		`{"operation":{"#bigint":"0"},"prefix":{"#bigint":"0"},"phase":{"#bigint":"0"},"other":false}`,
		`{"operation":{"#bigint":"0"},"prefix":{"#bigint":"0"},"phase":{"#bigint":"0"}}`,
	}
	source: [512]u8
	for cursor in bad_cursors {
		wire := fmt.bprintf(source[:], ROW_FORMAT, "0", cursor, "init", BIGINT_ZERO_JSON,
			EMPTY_CURSOR_JSON, BIGINT_ZERO_JSON, BIGINT_ZERO_JSON)
		row, err := decode_work(transmute([]u8)wire, 0)
		testing.expectf(t, err == .Invalid && row == Row{}, "accepted malformed cursor %s", cursor)
	}

	for label in ([?]string{`\uD800`, `\uDC00`, `\u001Z`, `\x69nit`, "init\n", "\xff"}) {
		wire := fmt.bprintf(source[:], ROW_FORMAT, "0", EMPTY_CURSOR_JSON, label, BIGINT_ZERO_JSON,
			EMPTY_CURSOR_JSON, BIGINT_ZERO_JSON, BIGINT_ZERO_JSON)
		row, err := decode_work(transmute([]u8)wire, 0)
		testing.expectf(t, err == .Invalid && row == Row{}, "accepted malformed op %q", label)
	}

	wire := " \t" + INIT_ROW_JSON + "\r\n"
	row, err := decode_work(transmute([]u8)wire, 0)
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, row, Row{})
}

@(test)
work_row_allocation_refusal_and_early_depth_bound :: proc(t: ^testing.T) {
	backing := context.allocator
	context.allocator = mem.nil_allocator()
	valid, alloc_err := decode_work(transmute([]u8)string(INIT_ROW_JSON), 0)
	arrays, arrays_err := decode_work(transmute([]u8)string(`[[[[]]]]`), 0)
	objects, objects_err := decode_work(transmute([]u8)string(`{"a":{"b":{"c":{"d":0}}}}`), 0)
	// Restore the harness allocator before asserting or logging.
	context.allocator = backing
	testing.expect_value(t, alloc_err, dd.Error.Allocation)
	testing.expect_value(t, valid, Row{})
	testing.expect_value(t, arrays_err, dd.Error.Bounds)
	testing.expect_value(t, arrays, Row{})
	testing.expect_value(t, objects_err, dd.Error.Bounds)
	testing.expect_value(t, objects, Row{})
}
