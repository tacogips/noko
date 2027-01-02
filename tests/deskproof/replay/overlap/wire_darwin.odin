#+build darwin
package overlap

import "core:bytes"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:reflect"
import "core:strconv"
import "core:strings"
import app "../../../../odin/appmodel"
import x "../../../../odin/instanceexecution"

@(private)
Site :: struct {path: string, step: int, failure: ^Failure}

@(private)
Failure :: struct {
	step, length: int,
	field: [128]byte,
}

@(private)
Start_Mode :: enum {Declared, Historical, Physical}

@(private)
fail :: proc(s: Site, field: string, expected, actual: any) -> bool {
	if s.failure != nil && s.failure.length == 0 {
		s.failure.step = s.step
		s.failure.length = copy(s.failure.field[:], field)
	}
	fmt.eprintf("overlap trace=%s step=%d field=%s expected=%v actual=%v\n",
		s.path, s.step, field, expected, actual)
	return false
}

@(private)
same :: proc(s: Site, field: string, expected, actual: $T) -> bool {
	return expected == actual || fail(s, field, expected, actual)
}

@(private)
Row :: struct {
	id, revision, plan, instance, grant, label: u64,
	phase: x.Phase,
	retired: bool,
}

@(private)
Projection :: struct {
	rows: [4]Row, // a malformed probe can contain a fourth active row
	length, count: int,
	held, row, next, selected, selected_rev: u64,
	authorized, live: bool,
}

@(private)
Op :: enum {init, Run, Reload, Start, Cancel, Settle, freezeTwo, probe, slotProbe}

@(private)
Input :: struct {op: Op, target, arg: u64}

@(private)
Verdict :: enum {None, Denied, Not_Found, Stale, Busy, Mismatch, Unselected, Exhausted, Settled, Unavailable, Invalid, Reserve}

@(private)
Run_Observation :: struct {
	policy, writer: Verdict,
	fit, prepare, reserved, create: bool,
}

@(private)
Frozen_Admission :: struct {
	row, selected, selected_rev, next: u64,
	sessions: [x.MAX_CONCURRENT]u64,
	count: int,
}

@(private)
Event :: struct {
	input: Input,
	before: Projection,
	reason: x.Reason,
	effect: x.Effect,
	first: bool,
	physical: app.Desktop_State,
	run: Run_Observation,
}

@(private)
State :: struct {
	current: Projection,
	event: Event,
	frozen: u64,
	full_seen, race_seen, locked_writer: bool,
	frozen_admission: Frozen_Admission,
}

@(private)
object :: proc(s: Site, name: string, v: json.Value, keys: int) -> (record: json.Object, success: bool) {
	o, ok := v.(json.Object)
	if !ok {return nil, fail(s, name, "object", v)}
	if len(o) != keys {return nil, fail(s, name, keys, len(o))}
	return o, true
}

@(private)
field :: proc(s: Site, o: json.Object, key: string, $T: typeid) -> (value_out: T, success: bool) {
	v, ok := o[key].(T)
	if !ok {return {}, fail(s, key, type_info_of(T), o[key])}
	return v, true
}

@(private)
bigint :: proc(s: Site, o: json.Object, key: string) -> (decimal: string, success: bool) {
	wrapper := object(s, key, o[key], 1) or_return
	v, ok := wrapper["#bigint"].(json.String)
	if !ok {return "", fail(s, key, "ITF #bigint decimal string", o[key])}
	return v, true
}

@(private)
natural :: proc(s: Site, o: json.Object, key: string, limit: u64) -> (number: u64, success: bool) {
	v := bigint(s, o, key) or_return
	return decimal_natural(s, key, v, limit)
}

@(private)
decimal_natural :: proc(s: Site, key, v: string, limit: u64) -> (number: u64, success: bool) {
	n, ok := strconv.parse_u64(v, 10)
	buf: [24]u8
	if !ok || n > limit || v != fmt.bprintf(buf[:], "%d", n) {
		return 0, fail(s, key, "canonical nonnegative integer within bound", v)
	}
	return n, true
}

@(private)
enum_field :: proc(s: Site, o: json.Object, key: string, $T: typeid) -> (tag: T, success: bool) {
	v := field(s, o, key, json.String) or_return
	e, ok := reflect.enum_from_name(T, v)
	if !ok {return {}, fail(s, key, type_info_of(T), v)}
	return e, true
}

@(private)
decode_projection :: proc(s: Site, name: string, v: json.Value) -> (projection: Projection, success: bool) {
	o := object(s, name, v, 9) or_return
	p: Projection
	p.authorized = bool(field(s, o, "authorized", json.Boolean) or_return)
	p.live = bool(field(s, o, "live", json.Boolean) or_return)
	p.held = natural(s, o, "held", 4) or_return
	p.row = natural(s, o, "row", 1) or_return
	p.next = natural(s, o, "nextId", x.MAX_SESSION + 1) or_return
	p.selected = natural(s, o, "selected", 2) or_return
	p.selected_rev = natural(s, o, "selectedRev", 1) or_return
	count := bigint(s, o, "count") or_return
	n, ok := strconv.parse_int(count, 10)
	buf: [24]u8
	if !ok || n < -1 || n > 4 || count != fmt.bprintf(buf[:], "%d", n) {
		return {}, fail(s, "count", "canonical integer in -1..4", count)
	}
	p.count = n
	rows := field(s, o, "rows", json.Array) or_return
	if len(rows) > len(p.rows) {return {}, fail(s, "rows.length", "at most 4", len(rows))}
	p.length = len(rows)
	for item, i in rows {
		r := object(s, "rows[]", item, 8) or_return
		p.rows[i] = {
			id = natural(s, r, "id", 4) or_return,
			revision = natural(s, r, "revision", 2) or_return,
			plan = natural(s, r, "plan", 2) or_return,
			instance = natural(s, r, "instance", 12) or_return,
			grant = natural(s, r, "grant", 22) or_return,
			label = natural(s, r, "label", 1) or_return,
			phase = enum_field(s, r, "phase", x.Phase) or_return,
			retired = bool(field(s, r, "retired", json.Boolean) or_return),
		}
	}
	return p, true
}

@(private)
decode_frozen :: proc(s: Site, value: json.Value) -> (admission: Frozen_Admission, success: bool) {
	o := object(s, "frozenAdmission", value, 6) or_return
	f := Frozen_Admission{
		row = natural(s, o, "row", 1) or_return,
		selected = natural(s, o, "selected", 2) or_return,
		selected_rev = natural(s, o, "selectedRev", 1) or_return,
		next = natural(s, o, "nextId", 1) or_return,
		count = int(natural(s, o, "count", x.MAX_CONCURRENT) or_return),
	}
	sessions := field(s, o, "sessions", json.Array) or_return
	if !same(s, "frozenAdmission.sessions.length", f.count, len(sessions)) {return {}, false}
	for v, i in sessions {
		entry := object(s, "frozenAdmission.sessions[]", v, 1) or_return
		decimal := field(s, entry, "#bigint", json.String) or_return
		f.sessions[i] = decimal_natural(s, "frozenAdmission.sessions[]", decimal, 4) or_return
	}
	return f, true
}

@(private)
valid_input :: proc(s: Site, input: Input) -> bool {
	valid := false
	switch input.op {
	case .init: valid = s.step == 0 && input.target == 0 && input.arg == 0
	case .freezeTwo: valid = input.target == 1 && input.arg == 0
	case .Run: valid = input.target >= 1 && input.target <= 4 && input.arg <= 1
	case .Reload: valid = input.target >= 1 && input.target <= 2 && input.arg == 0
	case .Start: valid = input.target >= 1 && input.target <= 4 && input.arg == 0
	case .Cancel: valid = input.target >= 1 && input.target <= 4 && input.arg <= 1
	case .Settle: valid = input.target >= 1 && input.target <= 4 && input.arg <= 2
	case .probe: valid = input.target >= 1 && (input.arg == 0 || input.target == 1)
	case .slotProbe: valid = (input.target == 2 || input.target == 3) && input.arg == 0
	}
	if !valid || (s.step == 0 && input.op != .init) {
		return fail(s, "last.input", "operation and operands in the overlap domain", input)
	}
	return true
}

@(private)
decode_state :: proc(s: Site, value: json.Value, wire: json.Parser) -> (state: State, success: bool) {
	o := object(s, "state", value, 8) or_return
	_ = object(s, "state.#meta", o["#meta"], 1) or_return
	if !check_index(s, wire) {return {}, false}
	v := object(s, "last", o["last"], 14) or_return
	input := Input{
		op = enum_field(s, v, "op", Op) or_return,
		target = natural(s, v, "target", 22) or_return,
		arg = natural(s, v, "arg", 3) or_return,
	}
	if !valid_input(s, input) {return {}, false}
	physical := enum_field(s, v, "physical", app.Desktop_State) or_return
	if physical != .None && physical != .Busy && physical != .Pending {
		return {}, fail(s, "last.physical", "None, Busy or Pending", physical)
	}
	return {
		current = decode_projection(s, "c", o["c"]) or_return,
		event = {
			input = input,
			before = decode_projection(s, "last.before", v["before"]) or_return,
			reason = enum_field(s, v, "reason", x.Reason) or_return,
			effect = enum_field(s, v, "effect", x.Effect) or_return,
			first = bool(field(s, v, "first", json.Boolean) or_return),
			physical = physical,
			run = {
				policy = enum_field(s, v, "policy", Verdict) or_return,
				writer = enum_field(s, v, "writer", Verdict) or_return,
				fit = bool(field(s, v, "fit", json.Boolean) or_return),
				prepare = bool(field(s, v, "prepare", json.Boolean) or_return),
				reserved = bool(field(s, v, "reserved", json.Boolean) or_return),
				create = bool(field(s, v, "create", json.Boolean) or_return),
			},
		},
		frozen = natural(s, o, "frozen", 1) or_return,
		frozen_admission = decode_frozen(s, o["frozenAdmission"]) or_return,
		locked_writer = bool(field(s, o, "lockedWriter", json.Boolean) or_return),
		full_seen = bool(field(s, o, "fullSeen", json.Boolean) or_return),
		race_seen = bool(field(s, o, "raceSeen", json.Boolean) or_return),
	}, true
}

// Use a cursor over the validated JSON to recover the original index token.
// Skipping a value only advances tokens, without converting any numbers.
@(private = "file")
skip_wire_value :: proc(wire: ^json.Parser) -> bool {
	depth := 0
	for {
		if wire.curr_token_err != nil {return false}
		#partial switch wire.curr_token.kind {
		case .Open_Brace, .Open_Bracket: depth += 1
		case .Close_Brace, .Close_Bracket: depth -= 1
		}
		json.advance_token(wire)
		if depth <= 0 {return depth == 0}
	}
}

// On success the cursor points at the direct member's value.
@(private = "file")
wire_member :: proc(wire: ^json.Parser, name: string) -> bool {
	if !json.allow_token(wire, .Open_Brace) {return false}
	for wire.curr_token.kind == .String {
		key := wire.curr_token
		json.advance_token(wire)
		if !json.allow_token(wire, .Colon) {return false}
		text := key.text[1:len(key.text)-1]
		if strings.index_byte(text, '\\') >= 0 {
			decoded, err := json.unquote_string(key, .JSON, context.temp_allocator)
			if err != nil {return false}
			text = decoded
		}
		if text == name {return true}
		if !skip_wire_value(wire) || !json.allow_token(wire, .Comma) {return false}
	}
	return false
}

@(private = "file")
check_index :: proc(s: Site, row: json.Parser) -> bool {
	wire := row
	buf: [24]byte
	expected := fmt.bprintf(buf[:], "%d", s.step)
	if !wire_member(&wire, "#meta") || !wire_member(&wire, "index") {
		return fail(s, "state.#meta.index", expected, "missing")
	}
	// Only the exact decimal spelling can equal the row number. The DOM's
	// json.Integer narrows to i64 and can turn an oversized token into that number.
	index := wire.curr_token
	return (index.kind == .Integer && index.text == expected) ||
		fail(s, "state.#meta.index", expected, index.text)
}

@(private)
decode_root :: proc(s: Site, data: []byte, allocator: mem.Allocator) -> (root: json.Value, items: json.Array, success: bool) {
	if bytes.index_byte(data, 0) >= 0 {return nil, nil, fail(s, "JSON", "no NUL bytes", "NUL byte")}
	v, err := json.parse(data, .JSON, true, allocator)
	if err != .None {return nil, nil, fail(s, "JSON", json.Error.None, err)}
	owned := false
	defer if !owned {json.destroy_value(v, allocator)}
	o := object(s, "trace", v, 3) or_return
	meta := object(s, "#meta", o["#meta"], 6) or_return
	format := field(s, meta, "format", json.String) or_return
	source := field(s, meta, "source", json.String) or_return
	status := field(s, meta, "status", json.String) or_return
	_ = field(s, meta, "description", json.String) or_return
	_ = field(s, meta, "format-description", json.String) or_return
	_ = field(s, meta, "timestamp", json.Integer) or_return
	if !same(s, "#meta.format", "ITF", string(format)) ||
	   !same(s, "#meta.source", "tests/deskproof/overlap.qnt", string(source)) ||
	   !same(s, "#meta.status", "ok", string(status)) {return nil, nil, false}
	vars := field(s, o, "vars", json.Array) or_return
	names := [?]string{"c", "frozen", "frozenAdmission", "fullSeen", "last", "lockedWriter", "raceSeen"}
	if !same(s, "vars.length", len(names), len(vars)) {return nil, nil, false}
	for name, i in names {
		count := 0
		for item in vars {
			if text, ok := item.(json.String); ok && text == name {count += 1}
		}
		if !same(s, fmt.tprintf("vars[%d] %s occurrences", i, name), 1, count) {return nil, nil, false}
	}
	states := field(s, o, "states", json.Array) or_return
	if len(states) == 0 {return nil, nil, fail(s, "states.length", "at least init", 0)}
	owned = true
	return v, states, true
}

// Keep the existing CLI entry point. Canonical directed exports and simulation
// directories carry their reviewed initializer; renamed files retain legacy decoding.
check_trace :: proc(path: string, allocator: mem.Allocator) -> bool {
	switch os.base(path) {
	case "frozen_full_writer_run.itf.json", "frozen_selection_writer_run.itf.json",
	     "frozen_101_writer_run.itf.json", "physical_109_prefix_run.itf.json",
	     "equal_a_run.itf.json", "repeated_b_run.itf.json", "captured_b_run.itf.json",
	     "fresh_b_after_refusal_run.itf.json":
		return check_trace_mode(path, allocator, true)
	case "full_run.itf.json", "race_run.itf.json", "cancel_run.itf.json",
	     "precedence_run.itf.json", "invalid_projection_run.itf.json",
	     "physical_slots_run.itf.json", "next_boundary_run.itf.json", "abstract_101_policy_run.itf.json",
	     "historical_109_min.itf.json", "historical_109_prefix.itf.json":
		return check_trace_mode(path, allocator, false)
	}
	switch os.base(os.dir(path)) {
	case "sim": return check_trace_mode(path, allocator, false)
	case "physicalInit": return check_trace_mode(path, allocator, true)
	}
	return check_file(path, allocator, .Declared)
}

// Use the initializer from the reviewed inventory even for rehomed traces.
check_trace_mode :: proc(path: string, allocator: mem.Allocator, physical: bool) -> bool {
	return check_file(path, allocator, .Physical if physical else .Historical)
}

@(private)
check_file :: proc(path: string, allocator: mem.Allocator, mode: Start_Mode, failure: ^Failure = nil) -> bool {
	context.allocator = allocator
	s := Site{path = path, failure = failure}
	scratch: virtual.Arena
	if err := virtual.arena_init_growing(&scratch); err != nil {
		return fail(s, "trace.workspace", "arena", err)
	}
	defer virtual.arena_destroy(&scratch)
	context.temp_allocator = virtual.arena_allocator(&scratch)
	f, err := os.open(path)
	if err != nil {return fail(s, "trace.open", "readable ITF", err)}
	data, read_ok := read_trace(s, f, allocator)
	closed := os.close(f)
	if !read_ok {return false}
	defer delete(data, allocator)
	if closed != nil {return fail(s, "trace.close", "closed ITF", closed)}
	root, items := decode_root(s, data, allocator) or_return
	defer json.destroy_value(root, allocator)

	wire := json.make_parser(data, .JSON, true, allocator)
	if !wire_member(&wire, "states") || !json.allow_token(&wire, .Open_Bracket) {
		return fail(s, "states", "array in trace JSON", wire.curr_token.text)
	}
	// Validate every row before opening a store or dispatching an operation.
	states := make([]State, len(items), allocator) or_else nil
	if states == nil {return fail(s, "trace.states", "allocated states", "allocation failed")}
	defer delete(states, allocator)
	for item, i in items {
		s.step = i
		states[i] = decode_state(s, item, wire) or_return
		if !skip_wire_value(&wire) ||
		   !json.allow_token(&wire, .Close_Bracket if i == len(items) - 1 else .Comma) {
			return fail(s, "states", "next state or array end", wire.curr_token.text)
		}
	}
	physical := mode == .Physical || (mode == .Declared && states[0].locked_writer)
	return replay(path, states, physical, failure)
}


@(private)
read_trace :: proc(s: Site, f: ^os.File, allocator: mem.Allocator) -> ([]byte, bool) {
	size, size_err := os.file_size(f)
	if size_err != nil || size <= 0 || size > i64(max(int)) {
		return nil, fail(s, "trace.size", "nonempty readable file", size)
	}
	data, alloc_err := make([]byte, int(size), allocator)
	if alloc_err != nil {return nil, fail(s, "trace.allocate", size, alloc_err)}
	kept := false
	defer if !kept {delete(data, allocator)}
	n, err := os.read_full(f, data)
	if err != nil || n != len(data) {return nil, fail(s, "trace.read", len(data), n)}
	extra: [1]byte
	n, err = os.read(f, extra[:])
	if err != .EOF || n != 0 {return nil, fail(s, "trace.end", "end of file", err)}
	kept = true
	return data, true
}
