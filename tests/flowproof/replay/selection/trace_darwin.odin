package selection

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import "core:strings"
import "core:unicode/utf8"
import fp "../../../../odin/flowplan"

@(private)
SOURCE :: "tests/flowproof/selection.qnt"
@(private)
MAX_TRACE_BYTES :: 256 * 1024
@(private)
MAX_STATES :: 61

@(private)
Input :: struct {
	op, saved, location, coordinate, selector, variant: string,
	sequence: int,
}

@(private)
Lowered :: struct {tag, arm, operation, account: string}

@(private)
Preview :: struct {
	service, gmail, google: bool,
	stepId, source, instance: string,
	sequence: int,
}

@(private)
Grant :: struct {
	arm, operation, account, readerAccount, readerRight, readPath, storageAccount: string,
	bucketRight, objectRight, listRight, payment, approvalId, confirmation: string,
}

@(private)
Dispatch :: struct {
	serviceOnly, activePresent, livePresent, cancelPresent, startedPresent, deadlinePresent: bool,
	previewValid, policyPresent: bool,
	inode, runId, serial, wave, item: int,
	productivityBound: bool,
}

@(private)
Observation :: struct {
	parseKind: string,
	grant: Grant,
	structural, binding, preparation, guardResult: string,
	dispatch: Dispatch,
	remainingMs, budgetMs: int,
	anchoredBeforeSample: bool,
	workerEntries: int,
}

@(private)
State :: struct {
	inp: Input,
	saved: string,
	lowered: Lowered,
	preview: Preview,
	observed: Observation,
	draftBeforeSend, previousExact: bool,
}

@(private)
Trace_Context :: struct {path: string, step: int, a: mem.Allocator}

@(private)
failure :: proc(c: Trace_Context, field, format: string, args: ..any) -> bool {
	fmt.eprintf("flowproof selection %s (%s) step %d %s: ", c.path, SOURCE, c.step, field)
	fmt.eprintf(format, ..args)
	fmt.eprintln()
	return false
}

// The caller owns the trace file. The decoder, fixtures and all borrows are
// confined to the call. Each trace begins with a fresh, empty driver.
check_trace :: proc(path: string, a: mem.Allocator) -> bool {
	return check_trace_file(Trace_Context{path, -1, a}, nil)
}

@(private)
check_trace_file :: proc(c: Trace_Context, pair: ^Paired_Trace) -> bool {
	file, open_err := os.open(c.path, {.Read, .Non_Blocking})
	if open_err != nil {return failure(c, "file", "%v", open_err)}
	ok := check_file(c, file, pair)
	if close_err := os.close(file); close_err != nil {return failure(c, "file.close", "%v", close_err)}
	return ok
}

@(private)
check_file :: proc(c: Trace_Context, file: ^os.File, pair: ^Paired_Trace) -> bool {
	info, stat_err := os.fstat(file, c.a)
	if stat_err != nil {return failure(c, "file", "%v", stat_err)}
	defer os.file_info_delete(info, c.a)
	if info.type != .Regular || info.size <= 0 || info.size > MAX_TRACE_BYTES {
		return failure(c, "file.size", "expected a regular 1..%d byte file, got %v with %d bytes", MAX_TRACE_BYTES, info.type, info.size)
	}
	data, alloc_err := make([]byte, int(info.size), c.a)
	if alloc_err != nil {return failure(c, "file", "allocation failed: %v", alloc_err)}
	defer delete(data, c.a)
	n, read_err := os.read_full(file, data)
	if read_err != nil || n != len(data) {return failure(c, "file", "read %d of %d bytes: %v", n, len(data), read_err)}
	extra: [1]byte
	extra_n, extra_err := os.read(file, extra[:])
	if extra_n != 0 || extra_err != .EOF {return failure(c, "file", "changed length or trailing read failed: %v", extra_err)}
	return check_bytes(c, data, pair)
}

@(private)
check_bytes :: proc(c: Trace_Context, data: []byte, pair: ^Paired_Trace = nil) -> bool {
	if len(data) > MAX_TRACE_BYTES || !utf8.valid_string(string(data)) || strings.index_byte(string(data), 0) >= 0 {
		return failure(c, "file", "invalid JSON bytes")
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, c.a, c.a)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	if pair != nil && !pair_header(c, pair, data, a) {return false}
	value, parse_err := json.parse(data, .JSON, true, a)
	if parse_err != nil {return failure(c, "JSON", "%v", parse_err)}

	doc, doc_ok := value.(json.Object)
	if !doc_ok || len(doc) != 3 {return failure(c, "root", "expected #meta, vars and states")}
	meta, meta_ok := doc["#meta"].(json.Object)
	if !meta_ok || !json_text_is(meta["format"], "ITF") || !json_text_is(meta["status"], "ok") {
		return failure(c, "#meta", "expected a successful ITF trace")
	}
	source, source_ok := meta["source"].(json.String)
	if !source_ok || string(source) != SOURCE {
		return failure(c, "#meta.source", "expected %q, got %v", SOURCE, meta["source"])
	}
	vars, vars_ok := doc["vars"].(json.Array)
	if !vars_ok || len(vars) != reflect.struct_field_count(State) {
		return failure(c, "vars", "expected all seven selection variables")
	}
	seen: [7]bool
	for item in vars {
		key, ok := item.(json.String)
		field := reflect.struct_field_by_name(State, string(key))
		if !ok || field.name == "" {return failure(c, "vars", "unexpected %v", item)}
		for i in 0..<len(seen) {
			if reflect.struct_field_at(State, i).name != field.name {continue}
			if seen[i] {return failure(c, "vars", "duplicate %v", item)}
			seen[i] = true
		}
	}
	rows, rows_ok := doc["states"].(json.Array)
	if !rows_ok || len(rows) == 0 || len(rows) > MAX_STATES {return failure(c, "states", "invalid state count")}

	if pair != nil && len(rows) != pair.count {return failure(c, "states", "expected %d states, got %d", pair.count, len(rows))}

	driver: Driver
	defer fp.release(&driver.plan)
	for entry, index in rows {
		row_ctx := c
		row_ctx.step = index
		row, row_ok := entry.(json.Object)
		if !row_ok || len(row) != len(seen) + 1 {return failure(row_ctx, "state", "invalid row shape")}
		index_meta, index_ok := row["#meta"].(json.Object)
		if !index_ok || len(index_meta) != 1 || !json_index_is(index_meta["index"], index) {
			return failure(row_ctx, "#meta.index", "expected %d", index)
		}
		input: Input
		if !decode_record(row_ctx, "inp", row["inp"], any{&input, typeid_of(Input)}, true) {return false}
		if pair == nil {
			if !apply(row_ctx, &driver, input) {return false}
		} else {
			actual: State
			if !pair_row(row_ctx, pair, input, &actual, a) ||
			   !apply_paired(row_ctx, &driver, input, actual) {return false}
		}
		// The expected observations are read only after the action has run.
		for i in 0..<len(seen) {
			field := reflect.struct_field_at(State, i)
			if !decode_record(row_ctx, field.name, row[field.name], reflect.struct_field_value(driver.state, field), false) {
				return false
			}
		}
		if pair != nil {pair.receipt.count += 1}
	}
	if pair != nil && len(pair.remaining) != 0 {
		return failure(c, "pair", "trailing bytes after %d rows", pair.receipt.count)
	}
	return true
}

@(private)
itf_integer :: proc(value: json.Value) -> (int, bool) {
	tag, tagged := value.(json.Object)
	if !tagged {return 0, false}
	digits, typed := tag["#bigint"].(json.String)
	if !typed || len(tag) != 1 {return 0, false}
	return nonnegative_integer(string(digits))
}

@(private)
nonnegative_integer :: proc(digits: string) -> (int, bool) {
	if len(digits) == 0 || len(digits) > 1 && digits[0] == '0' {return 0, false}
	number := 0
	for digit in transmute([]byte)digits {
		if digit < '0' || digit > '9' {return 0, false}
		n := int(digit - '0')
		if number > (max(int) - n) / 10 {return 0, false}
		number = number * 10 + n
	}
	return number, true
}

// All keys are mandatory. The input reader writes only to the local Input.
// Comparison visits fields in declaration order, independent of JSON key order.
@(private)
decode_record :: proc(c: Trace_Context, path: string, value: json.Value, native: any, read: bool) -> bool {
	switch concrete in native {
	case string:
		s, ok := value.(json.String)
		if !ok {return failure(c, path, "expected an ITF string")}
		if read {(^string)(native.data)^ = string(s); return true}
		if string(s) == concrete {return true}
	case bool:
		b, ok := value.(json.Boolean)
		if !ok {return failure(c, path, "expected an ITF boolean")}
		if read {(^bool)(native.data)^ = bool(b); return true}
		if bool(b) == concrete {return true}
	case int:
		n, ok := itf_integer(value)
		if !ok {return failure(c, path, "expected a canonical nonnegative ITF integer")}
		if read {(^int)(native.data)^ = n; return true}
		if n == concrete {return true}
	case:
		object, ok := value.(json.Object)
		count := reflect.struct_field_count(native.id)
		if !ok {return failure(c, path, "expected a record")}
		for i in 0..<count {
			field := reflect.struct_field_at(native.id, i)
			child, exists := object[field.name]
			buf: [256]byte
			name := fmt.bprintf(buf[:], "%s.%s", path, field.name)
			if !exists {return failure(c, name, "missing field")}
			if !decode_record(c, name, child, reflect.struct_field_value(native, field), read) {return false}
		}
		if len(object) != count {return failure(c, path, "unexpected fields")}
		return true
	}
	return failure(c, path, "expected %v, observed %v", value, native)
}

@(private)
json_text_is :: proc(value: json.Value, want: string) -> bool {
	text, ok := value.(json.String)
	return ok && string(text) == want
}

@(private)
json_index_is :: proc(value: json.Value, want: int) -> bool {
	number, ok := value.(json.Integer)
	return ok && number == json.Integer(want)
}
