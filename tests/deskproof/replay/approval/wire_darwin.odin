#+build darwin
package approval

import "core:bytes"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:reflect"
import "core:strconv"

@(private)
Site :: struct {path: string, step: int}

@(private)
fail :: proc(s: Site, field: string, expected, actual: any) -> bool {
	fmt.eprintf("approval trace=%s step=%d field=%s expected=%v actual=%v\n",
		s.path, s.step, field, expected, actual)
	return false
}

@(private)
same :: proc(s: Site, field: string, expected, actual: $T) -> bool {
	return expected == actual || fail(s, field, expected, actual)
}

@(private)
Verb :: enum {Upgrade, Rollback, Recover, Complete, Install}
@(private)
Fault :: enum {
	exact, argv, caller, run, nonce, unverified, root, verb, sequence, source, pin,
	desired, transaction, review, conflict, incompatible, interrupted, fenced, aliased,
	foreign_tree, positive, negative, lost, regressed,
}
@(private)
Op :: enum {init, preview, acquire, consume, reply, effect, clock, release}
@(private)
Result :: enum {
	None, Preview, Complete, Allow, Busy, Recovery_Required, Stale, Unauthorized,
	Mismatch, Attempted, Spent, Positive, Applied, Released, Malformed, Invalid,
}
@(private)
Phase :: enum {Initial, Preview, Lease, ReadOnly, Done, Denied, Attempt, Positive, Applied}

@(private)
Binding :: struct {
	argv, caller, run_id, nonce, root, sequence, source, desired, transaction, review: u64,
	verb: Verb,
	verified: bool,
}

@(private)
Input :: struct {op: Op, fault: Fault, time: u64, verb: Verb}
@(private)
Event :: struct {input: Input, grant: Binding, result: Result}
@(private)
Projection :: struct {
	phase: Phase,
	review, grant: Binding,
	layout: Fault,
	now, effects: u64,
	held, spent, reply, lost, approved_recovery: bool,
}
@(private)
Row :: struct {last: Event, state: Projection}

@(private)
DEADLINE :: 800_000_000_000
@(private)
LIVE :: 200_000_000_000

@(private)
object :: proc(s: Site, name: string, value: json.Value, keys: int) -> (json.Object, bool) {
	o, ok := value.(json.Object)
	if !ok {return nil, fail(s, name, "object", value)}
	if len(o) != keys {return nil, fail(s, name, keys, len(o))}
	return o, true
}

@(private)
field :: proc(s: Site, o: json.Object, key: string, $T: typeid) -> (decoded: T, success: bool) {
	v, ok := o[key].(T)
	if !ok {return {}, fail(s, key, type_info_of(T), o[key])}
	return v, true
}

@(private)
enum_field :: proc(s: Site, o: json.Object, key: string, $T: typeid) -> (decoded: T, success: bool) {
	name := field(s, o, key, json.String) or_return
	when T == Fault {
		if name == "foreign" {return .foreign_tree, true}
		if name == "foreign_tree" {return {}, fail(s, key, "foreign", name)}
	}
	v, ok := reflect.enum_from_name(T, name)
	if !ok {return {}, fail(s, key, type_info_of(T), name)}
	return v, true
}

@(private)
natural :: proc(s: Site, o: json.Object, key: string, lo, hi: u64) -> (decoded: u64, success: bool) {
	wrap := object(s, key, o[key], 1) or_return
	v := field(s, wrap, "#bigint", json.String) or_return
	n, ok := strconv.parse_u64(v, 10)
	buf: [24]u8
	if !ok || n < lo || n > hi || v != fmt.bprintf(buf[:], "%d", n) {
		return 0, fail(s, key, fmt.tprintf("canonical decimal in %d..%d", lo, hi), v)
	}
	return n, true
}

@(private)
binding :: proc(s: Site, name: string, v: json.Value) -> (decoded: Binding, success: bool) {
	o := object(s, name, v, 12) or_return
	return {
		argv = natural(s, o, "argv", 1, 2) or_return,
		caller = natural(s, o, "caller", 1, 2) or_return,
		run_id = natural(s, o, "runID", 1, 2) or_return,
		nonce = natural(s, o, "nonce", 0, 1) or_return,
		verified = bool(field(s, o, "verified", json.Boolean) or_return),
		root = natural(s, o, "root", 1, 2) or_return,
		verb = enum_field(s, o, "verb", Verb) or_return,
		sequence = natural(s, o, "sequence", 1, 2) or_return,
		source = natural(s, o, "source", 1, 2) or_return,
		desired = natural(s, o, "desired", 0, 4) or_return,
		transaction = natural(s, o, "transaction", 1, 2) or_return,
		review = natural(s, o, "review", 1, 2) or_return,
	}, true
}

@(private)
valid_input :: proc(i: Input) -> bool {
	switch i.op {
	case .init, .release: return i.fault == .exact
	case .preview: return i.fault == .exact && i.verb != .Install
	case .acquire: return i.fault <= .foreign_tree
	case .consume: return i.fault == .exact || i.fault == .review || i.fault == .conflict
	case .reply: return i.fault >= .positive && i.fault <= .lost
	case .effect: return i.fault == .exact || i.fault == .root || i.fault == .foreign_tree
	case .clock: return i.fault == .regressed
	}
	return false
}

@(private)
valid_time :: proc(t: u64) -> bool {
	switch t {
	case 0, LIVE-1, LIVE, DEADLINE-1, DEADLINE, DEADLINE+1: return true
	}
	return false
}

@(private)
decode_row :: proc(s: Site, v: json.Value) -> (decoded: Row, success: bool) {
	o := object(s, "row", v, 3) or_return
	meta := object(s, "row.#meta", o["#meta"], 1) or_return
	index := field(s, meta, "index", json.Integer) or_return
	if !same(s, "row.#meta.index", i128(s.step), i128(index)) {return {}, false}
	l := object(s, "last", o["last"], 5) or_return
	p := object(s, "s", o["s"], 11) or_return
	last_grant := binding(s, "last.grant", l["grant"]) or_return
	i := Input{
		op = enum_field(s, l, "op", Op) or_return,
		fault = enum_field(s, l, "fault", Fault) or_return,
		time = natural(s, l, "time", 0, DEADLINE+1) or_return,
	}
	// The preview action has exactly one argument. Every other binding is an
	// observation of the session or of a fault applied to its submitted grant.
	if i.op == .preview {i.verb = last_grant.verb}
	if !valid_input(i) || (s.step == 0) != (i.op == .init) || !valid_time(i.time) {
		return {}, fail(s, "last.input", "approval action with a valid input", i)
	}
	return {
		last = {i, last_grant, enum_field(s, l, "result", Result) or_return},
		state = {
			phase = enum_field(s, p, "phase", Phase) or_return,
			review = binding(s, "s.review", p["review"]) or_return,
			grant = binding(s, "s.grant", p["grant"]) or_return,
			layout = enum_field(s, p, "layout", Fault) or_return,
			now = natural(s, p, "now", 0, DEADLINE+1) or_return,
			effects = natural(s, p, "effects", 0, 1) or_return,
			held = bool(field(s, p, "held", json.Boolean) or_return),
			spent = bool(field(s, p, "spent", json.Boolean) or_return),
			reply = bool(field(s, p, "reply", json.Boolean) or_return),
			lost = bool(field(s, p, "lost", json.Boolean) or_return),
			approved_recovery = bool(field(s, p, "approvedRecovery", json.Boolean) or_return),
		},
	}, true
}

@(private)
decode_root :: proc(s: Site, v: json.Value) -> (decoded: json.Array, success: bool) {
	o := object(s, "trace", v, 3) or_return
	meta := object(s, "#meta", o["#meta"], 6) or_return
	format := field(s, meta, "format", json.String) or_return
	source := field(s, meta, "source", json.String) or_return
	status := field(s, meta, "status", json.String) or_return
	_ = field(s, meta, "description", json.String) or_return
	_ = field(s, meta, "format-description", json.String) or_return
	_ = field(s, meta, "timestamp", json.Integer) or_return
	if !same(s, "#meta.format", "ITF", string(format)) ||
	   !same(s, "#meta.source", "tests/deskproof/approval.qnt", string(source)) ||
	   !same(s, "#meta.status", "ok", string(status)) {return nil, false}
	vars := field(s, o, "vars", json.Array) or_return
	if len(vars) != 2 {return nil, fail(s, "vars", "[last,s] in either order", vars)}
	a, a_ok := vars[0].(json.String)
	b, b_ok := vars[1].(json.String)
	if !a_ok || !b_ok || !((a == "last" && b == "s") || (a == "s" && b == "last")) {
		return nil, fail(s, "vars", "[last,s] in either order", vars)
	}
	items := field(s, o, "states", json.Array) or_return
	if len(items) == 0 {return nil, fail(s, "states.length", "at least init", 0)}
	return items, true
}

// Validate all rows before allocating any native fixture. The coordinator owns argv.
check_trace :: proc(path: string, allocator: mem.Allocator) -> bool {
	s := Site{path, 0}
	scratch: virtual.Arena
	if err := virtual.arena_init_growing(&scratch); err != nil {
		return fail(s, "trace.scratch", "arena", err)
	}
	defer virtual.arena_destroy(&scratch)
	context.temp_allocator = virtual.arena_allocator(&scratch)
	context.allocator = allocator
	data, err := os.read_entire_file(path, allocator)
	if err != nil {return fail(s, "trace.read", "readable ITF", err)}
	defer delete(data, allocator)
	return check_bytes(path, data, allocator)
}

@(private)
check_bytes :: proc(path: string, data: []byte, allocator: mem.Allocator) -> bool {
	s := Site{path, 0}
	if bytes.index_byte(data, 0) >= 0 {return fail(s, "JSON", "no NUL bytes", "NUL byte")}
	root, err := json.parse(data, .JSON, true, allocator)
	if err != nil {return fail(s, "JSON", json.Error.None, err)}
	defer json.destroy_value(root, allocator)
	items := decode_root(s, root) or_return
	rows, alloc_err := make([]Row, len(items), allocator)
	if alloc_err != nil {return fail(s, "states.allocate", "allocated rows", alloc_err)}
	defer delete(rows, allocator)
	for item, n in items {
		s.step = n
		rows[n] = decode_row(s, item) or_return
	}
	return replay(path, rows)
}
