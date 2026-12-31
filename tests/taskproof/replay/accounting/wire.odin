package accounting

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import tc "../../../../odin/taskcommand"

@(private)
CASE_IDS := [?]string{
	"meter_repeat", "meter_missing_last", "meter_missing_replaced", "meter_empty_id",
	"meter_saturated_two_attempts", "meter_prior_cost_preferred", "meter_fallback_absent",
	"meter_fallback_null", "meter_fallback_empty", "meter_unsettled_fallback",
	"meter_invalid_cost_source", "meter_suspended_missing_time", "meter_unbound_outcome",
	"headroom_fit", "headroom_version_one_short", "headroom_fence_one_short", "headroom_maximum",
	"headroom_negative", "admit_exhausted_missing", "admit_missing",
	"attempt_zero", "attempt_below", "attempt_unknown_exact", "attempt_unknown_below",
	"attempt_retry_saturates", "attempt_retry_exact", "attempt_successful_no_charge", "attempt_disabled",
	"history_candidate_empty", "history_candidate_missing", "history_report_empty",
	"history_separate_gates", "history_new_identity", "history_accept_reset", "history_unknown_then_proven",
	"history_unknown_then_accept", "history_accept_last", "history_reject_last", "history_corrupt",
	"clear_latest", "clear_stale", "clear_duplicate", "clear_step_mismatch",
	"clear_fresh_missing_output", "clear_historical_output",
	"projection_commit", "projection_rollback", "projection_denied",
	"proposals_bound_partition", "proposals_unbound_lower_bound",
}

@(private)
Vector :: struct {
	line: int,
	input, output: []u64,
}

@(private)
Field :: struct {
	name: string,
	value: u64,
}

@(private)
Fields :: [dynamic]Field

@(private)
add :: proc(out: ^Fields, fields: ..Field) -> bool {
	n, err := append(out, ..fields)
	return err == nil && n == len(fields)
}

@(private)
input_error :: proc(id: string, line: int, reason: string) -> int {
	fmt.eprintfln("taskproof accounting: %s: line %d: %s", id, line, reason)
	return 2
}

// The complete JSONL must be readable before checking coverage or observations.
run :: proc(path: string, allocator: mem.Allocator) -> int {
	file, open_error := os.open(path)
	if open_error != nil {return input_error("<file>", 0, "cannot open vector file")}
	storage: virtual.Arena
	if virtual.arena_init_growing(&storage) != nil {
		close_error := os.close(file)
		return input_error("<file>", 0, "cannot close vector file" if close_error != nil else "cannot allocate vector arena")
	}
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)
	data, reason := read_file(file, allocator)
	close_error := os.close(file)
	if reason != "" {return input_error("<file>", 0, reason)}
	defer delete(data, allocator)
	if close_error != nil {return input_error("<file>", 0, "cannot close vector file")}

	vectors: [len(CASE_IDS)]Vector
	remainder := string(data)
	order: [len(CASE_IDS)]int
	line := 0
	for remainder != "" {
		end := strings.index_byte(remainder, '\n')
		terminated := end >= 0
		raw := remainder
		remainder = ""
		if terminated {
			raw, remainder = raw[:end], raw[end+1:]
		}
		line += 1
		row, parsed := tc.json_parse(raw, arena)
		if !parsed || row.kind != .Object {return input_error("<file>", line, "invalid JSON object")}
		id, named := tc.json_string(row, "id")
		if !named {return input_error("<file>", line, "missing or invalid id")}
		index := -1
		for known, i in CASE_IDS {
			if id == known {index = i; break}
		}
		if index < 0 {
			fmt.eprintfln("taskproof accounting: %q: line %d: unknown vector id", id, line)
			return 2
		}
		if vectors[index].line != 0 {return input_error(id, line, "duplicate vector id")}
		if !terminated || len(row.keys) != 3 || strings.contains(raw, "\\") {
			return input_error(id, line, "expected an LF-terminated object with id, input and output")
		}
		input, input_ok := decimal_array(row, "input", arena)
		output, output_ok := decimal_array(row, "output", arena)
		if !input_ok || !output_ok {return input_error(id, line, "expected nonempty input and output arrays of canonical u64 decimal strings")}
		vectors[index] = {line, input, output}
		// A new known ID bounds line by the inventory length.
		order[line-1] = index
	}
	for vector, i in vectors {
		if vector.line == 0 {return input_error(CASE_IDS[i], 0, "missing vector id")}
	}

	// Use file order for the first comparison error. The inventory itself is a set.
	for i in order {
		status := check_vector(CASE_IDS[i], vectors[i])
		if status != 0 {return status}
	}
	return 0
}

@(private)
read_file :: proc(file: ^os.File, allocator: mem.Allocator) -> ([]byte, string) {
	// Bound untrusted input well above the reviewed export's size.
	size, size_error := os.file_size(file)
	if size_error != nil || size < 0 || size > 1024 * 1024 {return nil, "invalid vector file size"}
	data, allocation := make([]byte, int(size), allocator)
	if allocation != nil {return nil, "cannot allocate vector buffer"}
	n, read_error := os.read_full(file, data)
	tail: [1]byte
	extra, end_error := os.read(file, tail[:])
	if n != len(data) || read_error != nil || extra != 0 || end_error != .EOF {
		delete(data, allocator)
		return nil, "cannot read complete vector file"
	}
	return data, ""
}

@(private)
decimal_array :: proc(row: tc.Json, key: string, arena: mem.Allocator) -> (value_out: []u64, ok: bool) {
	array := tc.json_get(row, key) or_return
	if array.kind != .Array || len(array.items) == 0 {return nil, false}
	values, err := make([]u64, len(array.items), arena)
	if err != nil {return nil, false}
	for item, i in array.items {
		if item.kind != .String {return nil, false}
		values[i] = decimal(item.text) or_return
	}
	return values, true
}

@(private)
decimal :: proc(text: string) -> (value_out: u64, ok: bool) {
	if len(text) == 0 || (len(text) > 1 && text[0] == '0') {return 0, false}
	n: u64
	for i in 0 ..< len(text) {
		b := text[i]
		if b < '0' || b > '9' {return 0, false}
		digit := u64(b - '0')
		if n > (max(u64) - digit) / 10 {return 0, false}
		n = n * 10 + digit
	}
	return n, true
}

@(private)
check_vector :: proc(id: string, row: Vector) -> int {
	storage: virtual.Arena
	if virtual.arena_init_growing(&storage) != nil {return input_error(id, row.line, "cannot allocate fixture arena")}
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)
	fields, err := make(Fields, arena)
	if err != nil {return input_error(id, row.line, "cannot allocate observations")}
	input := Cursor{row.input[1:]}
	ok := false
	switch row.input[0] {
	case 0: ok = meter(&input, &fields, arena)
	case 1: ok = admission(&input, &fields, arena)
	case 2: ok = attempts(&input, &fields, arena)
	case 3: ok = history(&input, &fields, arena)
	case 4: ok = clearance(&input, &fields, arena)
	case 5: ok = projection(&input, &fields, arena)
	case 6: ok = proposals(&input, &fields, arena)
	}
	if !ok || len(input.rest) != 0 {return input_error(id, row.line, "invalid vector operands or unavailable native fixture")}
	for i in 0 ..< min(len(fields), len(row.output)) {
		if fields[i].value != row.output[i] {
			fmt.eprintfln("taskproof accounting: %s: output[%d] %s: expected %d, actual %d",
				id, i, fields[i].name, row.output[i], fields[i].value)
			return 1
		}
	}
	if len(fields) != len(row.output) {
		fmt.eprintfln("taskproof accounting: %s: output length: expected %d, actual %d", id, len(row.output), len(fields))
		return 1
	}
	return 0
}

@(private)
Cursor :: struct {
	rest: []u64,
}

// Return a borrow valid for the lifetime of the input vector.
@(private)
take :: proc(c: ^Cursor, n: int) -> (value_out: []u64, ok: bool) {
	if n > len(c.rest) {return nil, false}
	values := c.rest[:n]
	c.rest = c.rest[n:]
	return values, true
}

@(private)
row_count :: proc(c: ^Cursor, width: int) -> (value_out: int, ok: bool) {
	n := take(c, 1) or_return
	if n[0] > u64(len(c.rest) / width) {return 0, false}
	return int(n[0]), true
}

@(private)
optional :: proc(present, value: u64) -> (value_out: tc.Policy_Limit, ok: bool) {
	if present > 1 || (present == 0 && value != 0) {return {}, false}
	return {enabled = present == 1, limit = value}, true
}

@(private)
phase_of :: proc(code: u64) -> (value_out: tc.Policy_Phase, ok: bool) {
	switch code {
	case 0: return .Candidate, true
	case 1: return .Report, true
	case 2: return .Human, true
	}
	return .Unset, false
}
