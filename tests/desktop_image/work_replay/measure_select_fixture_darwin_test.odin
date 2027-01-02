#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import dd "../../../odin/desktopdelivery"

@(private = "file")
SELECT_TEST_META :: `{"format":"ITF","status":"ok","source":"specs/desktopimagework.qnt",` +
	`"format-description":"","description":"fixture: \"states\": [}] \\","timestamp":0}`

@(private = "file")
SELECT_TEST_VARS :: `,"vars":["audit","input","output","state"],"#meta":` + SELECT_TEST_META + "}"

@(private = "file")
Select_Wire_Fault :: enum {
	None, Erased_States, Duplicate_States, Missing_Row, Extra_Row, Wrong_Audit, Wrong_Index, Erased_Field, Trailing,
}

// A synthetic stopped-before-work sequence. It exercises framing and
// custody of bytes without standing in for a directed inventory entry.
@(private = "file")
select_fixture_wire :: proc(buffer: []u8, fault: Select_Wire_Fault = .None) -> []u8 {
	key := `"st\u0061tes"` if fault != .Erased_States else `"history"`
	at := copy(buffer, "{ ")
	at += copy(buffer[at:], key)
	at += copy(buffer[at:], " : [ " + INIT_ROW_JSON + ", " + BAD_BIND_ROW_JSON)
	end := 11 if fault == .Missing_Row else 12
	for index in 2 ..< end {
		wire_index := 10 if fault == .Wrong_Index && index == 11 else index
		audit := STOPPED_PRODUCE_JSON
		if fault == .Wrong_Audit && index == 11 {
			// Legal when decoded alone, but no longer the preceding state.
			audit = `{"operation":{"#bigint":"1"},"prefix":{"#bigint":"1"},"phase":{"#bigint":"0"},"stopped":true}`
		}
		at += copy(buffer[at:], ",\n ")
		row_start := at
		index_text: [8]u8
		number := fmt.bprintf(index_text[:], "%d", wire_index)
		wire := fmt.bprintf(buffer[at:], ROW_FORMAT, number, audit, `inspec\u0074`,
			BIGINT_ZERO_JSON, STOPPED_PRODUCE_JSON, `{"#bigint":"6"}`, BIGINT_ZERO_JSON)
		at += len(wire)
		if fault == .Erased_Field && index == 11 {
			// Change the name in place and leave a valid JSON object.
			_, field, rest := strings.partition(wire, `"output"`)
			if field != "" do buffer[row_start + len(wire) - len(rest) - len(field) + 1] = 'x'
		}
	}
	if fault == .Extra_Row do at += copy(buffer[at:], ", {}")
	at += copy(buffer[at:], " ]")
	if fault == .Duplicate_States {
		at += copy(buffer[at:], `,"states":[],"#meta":` + SELECT_TEST_META + "}")
	} else {
		at += copy(buffer[at:], SELECT_TEST_VARS)
	}
	if fault == .Trailing do at += copy(buffer[at:], " {}")
	return buffer[:at]
}

@(test)
work_measure_select_original_spans_and_pins :: proc(t: ^testing.T) {
	buffer: [8192]u8
	source := select_fixture_wire(buffer[:])
	entry := Entry{"unit_select_fixture.itf.json", 12, u64(len(source)), dd.digest_bytes(source)}
	rows, issue := measure_read_rows(source, entry)
	if !testing.expect_value(t, issue, Inventory_Issue{}) do return
	// The typed values survive overwriting the wire and freeing the arenas.
	for &byte in source do byte = 0
	stopped := Cursor{1, 0, 0, true}
	testing.expect_value(t, rows[0], Row{})
	testing.expect_value(t, rows[1], Row{{}, {.Bind, 3}, stopped, {2, 1}})
	for row in rows[2:] {
		testing.expect_value(t, row, Row{stopped, {.Inspect, 0}, stopped, {6, 0}})
	}
	testing.expect(t, !measure_plan_rows_match({rows, entry.sha256, true}, MEASURE_ALL_ROWS))
	testing.expect(t, !measure_plan_rows_match({rows, MEASURE_W_ENTRY.sha256, true}, MEASURE_ALL_ROWS))
	_, issue = measure_read_rows(source, entry)
	testing.expect_value(t, issue, Inventory_Issue{.Pin, "Selection_Validate_Trace", MEASURE_W_INDEX})
}

@(test)
work_measure_select_rejects_erased_duplicate_and_late_wire :: proc(t: ^testing.T) {
	for probe in ([?]struct {fault: Select_Wire_Fault, issue: Inventory_Issue, validation: dd.Error}{
		{.Erased_States, {.Invalid, "Selection_States", MEASURE_W_INDEX}, .Invalid},
		{.Duplicate_States, {.Invalid, "Selection_States", MEASURE_W_INDEX}, .Invalid},
		{.Missing_Row, {.Membership, "Selection_Row_Count", 11}, .Membership},
		{.Extra_Row, {.Membership, "Selection_Row_Count", 12}, .Membership},
		{.Wrong_Audit, {.Invalid, "Selection_Row_Audit", 11}, .Invalid},
		{.Wrong_Index, {.Invalid, "Selection_Row_Decode", 11}, .Invalid},
		{.Erased_Field, {.Invalid, "Selection_Row_Decode", 11}, .Invalid},
		{.Trailing, {.Invalid, "Selection_States", MEASURE_W_INDEX}, .Invalid},
	}) {
		buffer: [8192]u8
		source := select_fixture_wire(buffer[:], probe.fault)
		// Use a fresh fixture pin so the independent failures reach framing
		// and row decoding instead of failing an earlier digest check.
		entry := Entry{"unit_select_fixture.itf.json", 12, u64(len(source)), dd.digest_bytes(source)}
		rows, issue := measure_read_rows(source, entry)
		testing.expect_value(t, issue, Inventory_Issue{probe.validation, "Selection_Validate_Trace", MEASURE_W_INDEX})
		testing.expect_value(t, rows, Measure_Rows{})
		rows, issue = measure_extract_rows(source)
		testing.expect_value(t, issue, probe.issue)
		testing.expect_value(t, rows, Measure_Rows{})
	}

	buffer: [8192]u8
	short := select_fixture_wire(buffer[:], .Missing_Row)
	entry := Entry{"unit_select_fixture.itf.json", 11, u64(len(short)), dd.digest_bytes(short)}
	testing.expect_value(t, validate_trace(short, entry, .Directed), dd.Error.None)
	rows, issue := measure_read_rows(short, entry)
	testing.expect_value(t, issue, Inventory_Issue{.Membership, "Selection_Row_Count", MEASURE_W_INDEX})
	testing.expect_value(t, rows, Measure_Rows{})
}

@(test)
work_measure_select_allocator_refusal_keeps_rows_empty :: proc(t: ^testing.T) {
	buffer: [8192]u8
	source := select_fixture_wire(buffer[:])
	entry := Entry{"unit_select_fixture.itf.json", 12, u64(len(source)), dd.digest_bytes(source)}
	backing := context.allocator
	context.allocator = mem.nil_allocator()
	validated, issue := measure_read_rows(source, entry)
	extracted, framing := measure_extract_rows(source)
	context.allocator = backing
	testing.expect_value(t, validated, Measure_Rows{})
	testing.expect_value(t, issue, Inventory_Issue{.Allocation, "Selection_Validate_Trace", MEASURE_W_INDEX})
	testing.expect_value(t, extracted, Measure_Rows{})
	testing.expect_value(t, framing, Inventory_Issue{.Allocation, "Selection_States", MEASURE_W_INDEX})
}

@(test)
work_measure_select_pinned_entry_outlives_manifest_name :: proc(t: ^testing.T) {
	name_buffer: [len(MEASURE_W_ENTRY.name)]u8
	copy(name_buffer[:], MEASURE_W_ENTRY.name)
	measured := MEASURE_W_ENTRY
	measured.name = string(name_buffer[:])
	testing.expect(t, raw_data(measured.name) == raw_data(name_buffer[:]))

	entry, issue := measure_pin_entry(MEASURE_DIRECTED, MEASURE_DIRECTED_PIN, measured)
	if !testing.expect_value(t, issue, Inventory_Issue{}) {
		return
	}
	testing.expect(t, raw_data(entry.name) != raw_data(measured.name))
	for &byte in name_buffer {
		byte = 'x'
	}
	testing.expect_value(t, entry, MEASURE_W_ENTRY)

	wrong_rows := MEASURE_W_ENTRY
	wrong_rows.rows -= 1
	wrong_bytes := MEASURE_W_ENTRY
	wrong_bytes.bytes += 1
	wrong_digest := MEASURE_W_ENTRY
	wrong_digest.sha256[0] ~= 1
	for drift in ([?]Entry{measured, wrong_rows, wrong_bytes, wrong_digest}) {
		refused, refusal := measure_pin_entry(MEASURE_DIRECTED, MEASURE_DIRECTED_PIN, drift)
		testing.expect_value(t, refusal, Inventory_Issue{.Pin, "Selection_Entry_Pin", MEASURE_W_INDEX})
		testing.expect_value(t, refused, Entry{})
	}
}

@(test)
work_measure_select_rejects_wrong_request_and_rolls_back :: proc(t: ^testing.T) {
	allocator := context.allocator
	for request in ([?]Inventory_Request{
		{.Directed, "Directed.tsv", "directed"}, {.Directed, "directed.tsv", "Directed"},
		{.Seeded, "directed.tsv", "directed"}, {},
	}) {
		selection := Selection{digest = MEASURE_W_ENTRY.sha256, present = true}
		selection.rows[11].input.op = .Foreign
		result := measure_select(request, {-1, -1}, allocator, &selection)
		testing.expect_value(t, result, Inventory_Result{first = {.Pin, "Selection_Plan", -1}})
		testing.expect_value(t, selection, Selection{})
	}
	result := measure_select(MEASURE_DIRECTED, {-1, -1}, allocator, nil)
	testing.expect_value(t, result, Inventory_Result{first = {.Invalid, "Selection_Output", -1}})

	source := transmute([]u8)string("forged manifest")
	entry, issue := measure_decode_entry(MEASURE_DIRECTED, MEASURE_DIRECTED_PIN, source)
	testing.expect_value(t, entry, Entry{})
	testing.expect_value(t, issue, Inventory_Issue{.Pin, "Manifest_Digest", -1})
}

@(test)
work_measure_select_borrows_parents_and_checks_duplicate_cleanup :: proc(t: ^testing.T) {
	first, second: [2]posix.FD
	if !testing.expect_value(t, posix.pipe(&first), posix.result.OK) do return
	defer testing.expect_value(t, posix.close(first[1]), posix.result.OK)
	defer testing.expect_value(t, posix.close(first[0]), posix.result.OK)
	if !testing.expect_value(t, posix.pipe(&second), posix.result.OK) do return
	defer testing.expect_value(t, posix.close(second[1]), posix.result.OK)
	defer testing.expect_value(t, posix.close(second[0]), posix.result.OK)

	parents := Inventory_Parents{first[0], second[0]}
	allocator := context.allocator
	args := []string{"inventory", "directed", MEASURE_DIRECTED_PIN.digest, MEASURE_DIRECTED.manifest, MEASURE_DIRECTED.directory}
	bad_pin := args[2]
	args[2] = MEASURE_SEEDED_PIN.digest
	result := measure_inventory_gate(args, {-1, -1}, allocator)
	testing.expect_value(t, result, Inventory_Result{first = {.Pin, "Caller_Pin", 2}})
	args[2] = bad_pin
	// The runner serializes this descriptor census with other tests.
	before := posix.FD(posix.fcntl(first[0], .DUPFD_CLOEXEC, 0))
	if !testing.expect(t, before >= 0) do return
	if !testing.expect_value(t, posix.close(before), posix.result.OK) do return
	for _ in 0 ..< 8 {
		// The original command runs on checked duplicates and rejects a pipe
		// at its first directory check. A close failure must survive refusal.
		result = measure_inventory_gate(args, parents, allocator)
		testing.expect_value(t, result, Inventory_Result{first = {.Identity, "Manifest_Parent", -1}})
		selection := Selection{present = true}
		result = measure_select(MEASURE_DIRECTED, parents, allocator, &selection)
		testing.expect_value(t, result, Inventory_Result{first = {.Identity, "Manifest_Parent", -1}})
		testing.expect_value(t, selection, Selection{})
	}
	duplicates, duplicated := measure_duplicate_parents(parents)
	if !testing.expect_value(t, duplicated, Inventory_Result{}) do return
	testing.expect(t, duplicates.manifest != first[0] && duplicates.corpus != second[0])
	testing.expect_value(t, duplicates.manifest, before)
	for fd in ([2]posix.FD{duplicates.manifest, duplicates.corpus}) {
		testing.expect_value(t, posix.fcntl(fd, .GETFD), posix.FD_CLOEXEC)
	}
	inventory_close_parents(&duplicated, duplicates)
	testing.expect_value(t, duplicated, Inventory_Result{})
	for invalid in ([2]posix.FD{duplicates.manifest, duplicates.corpus}) {
		// No descriptor is opened by this test between close and inquiry.
		// The runtime runner should execute this descriptor probe serially.
		testing.expect_value(t, posix.fcntl(invalid, .GETFD), -1)
	}
	_, refused := measure_duplicate_parents({first[0], first[1]})
	testing.expect_value(t, refused, Inventory_Result{first = {.Authority, "Selection_Corpus_Access", -1}})
	_, refused = measure_duplicate_parents({first[0], max(posix.FD)})
	testing.expect_value(t, refused, Inventory_Result{first = {.IO, "Selection_Corpus_Access", -1}})

	result = {first = inventory_issue(.Pin, "Fixture_Primary", 11)}
	measure_close(&result, max(posix.FD), "Fixture_Close", 11)
	testing.expect_value(t, result, Inventory_Result{
		first = {.Pin, "Fixture_Primary", 11}, cleanup = {.IO, "Fixture_Close", 11},
	})

	// Simulate a changed held identity without any filesystem names.
	stamp, stat_error := retained_stat(second[0])
	if !testing.expect_value(t, stat_error, dd.Error.None) do return
	stamp.ino ~= 1
	inputs := Measure_Inputs{manifest = {stamp = stamp}, manifest_fd = second[0]}
	testing.expect_value(t, measure_check_inputs(MEASURE_DIRECTED, &inputs),
		Inventory_Issue{.Identity, "Selection_Manifest_Stability", -1})
}
