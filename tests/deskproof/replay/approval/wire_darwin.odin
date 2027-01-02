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
import "core:sys/posix"
import link "../../transport/link"
import dd "../../../../odin/desktopdelivery"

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
	foreign_tree, positive, negative, lost, regressed, peer, wire,
}
@(private)
Op :: enum {
	init, preview, acquire, consume, reply, effect, clock, release, outerAcquire,
	validateWire, acquireConflict, consumeConflict, sampleGrant, publishReceipt, outerRelease,
}
@(private)
Result :: enum {
	None, Preview, Complete, Allow, Busy, Recovery_Required, Stale, Unauthorized,
	Mismatch, Attempted, Spent, Positive, Applied, Released, Malformed, Invalid, Held, Validated, Published,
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
Argv :: [3][2]u8

@(private)
ORIGINAL_ARGV :: Argv{{'u', 'p'}, {'A', 0}, {'B', 0}}
@(private)
CHANGED_ARGV :: Argv{{'u', 'p'}, {'B', 0}, {'A', 0}}

@(private)
Input :: struct {op: Op, fault: Fault, time: u64, verb: Verb, argv: Argv}
@(private)
Actor :: enum {Holder, Competitor}
@(private)
Event :: struct {
	input: Input,
	grant: Binding,
	result: Result,
	actor: Actor,
	primary, cleanup: dd.Error,
	publication: dd.Publication,
}
@(private)
Projection :: struct {
	phase: Phase,
	review, grant: Binding,
	layout: Fault,
	now, effects: u64,
	held, spent, reply, lost, approved_recovery: bool,
	physical, outer, checked: bool,
	accepted_at, snapshot_at, grant_at: u64,
	attempts, acquisitions, releases, journal, receipt, inode_changes: u64,
}
@(private)
Row :: struct {last: Event, state: Projection, dispatched: bool}
@(private)
History :: enum {Historical, Reviewed}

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
	return natural_value(s, key, o[key], lo, hi)
}

@(private)
natural_value :: proc(s: Site, key: string, value: json.Value, lo, hi: u64) -> (decoded: u64, success: bool) {
	wrap := object(s, key, value, 1) or_return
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
	case .init, .release, .outerAcquire, .outerRelease, .sampleGrant, .publishReceipt: return i.fault == .exact
	case .preview: return i.fault == .exact && i.verb != .Install
	case .acquire: return i.fault <= .foreign_tree
	case .consume: return i.fault == .exact || i.fault == .review || i.fault == .conflict
	case .reply: return i.fault >= .positive && i.fault <= .lost
	case .effect: return i.fault == .exact || i.fault == .root || i.fault == .foreign_tree
	case .clock: return i.fault == .regressed
	case .acquireConflict, .consumeConflict: return i.fault == .conflict
	case .validateWire: return i.fault == .exact || i.fault == .peer || i.fault == .wire
	}
	return false
}

@(private)
valid_time :: proc(t: u64) -> bool {
	switch t {
	case 0, LIVE-1, LIVE, LIVE+1, DEADLINE-1, DEADLINE, DEADLINE+1: return true
	}
	return false
}

@(private)
decode_argv :: proc(s: Site, l: json.Object, op: Op) -> (decoded: Argv, success: bool) {
	items := field(s, l, "argv", json.Array) or_return
	if op != .validateWire {
		return {}, same(s, "last.argv.length", 0, len(items))
	}
	if !same(s, "last.argv.length", 3, len(items)) {return {}, false}
	argv: Argv
	for item, n in items {
		part, ok := item.(json.Array)
		if !ok || len(part) != (2 if n == 0 else 1) {
			return {}, fail(s, "last.argv.member", "two-byte verb and one-byte operands", item)
		}
		for value, b in part {
			byte_value := natural_value(s, "last.argv.byte", value, 0, 255) or_return
			argv[n][b] = u8(byte_value)
		}
	}
	if argv != ORIGINAL_ARGV && argv != CHANGED_ARGV {
		return {}, fail(s, "last.argv", "reviewed ordered byte vectors", argv)
	}
	fault := enum_field(s, l, "fault", Fault) or_return
	if fault != .exact && argv != ORIGINAL_ARGV {
		return {}, fail(s, "last.argv", ORIGINAL_ARGV, argv)
	}
	return argv, true
}

@(private)
decode_row :: proc(s: Site, v: json.Value, history: History) -> (decoded: Row, success: bool) {
	reviewed := history == .Reviewed
	o := object(s, "row", v, 4 if reviewed else 3) or_return
	meta := object(s, "row.#meta", o["#meta"], 1) or_return
	index := field(s, meta, "index", json.Integer) or_return
	if !same(s, "row.#meta.index", i128(s.step), i128(index)) {return {}, false}
	l := object(s, "last", o["last"], 10 if reviewed else 5) or_return
	p := object(s, "s", o["s"], 23 if reviewed else 11) or_return
	last_grant := binding(s, "last.grant", l["grant"]) or_return
	i := Input{
		op = enum_field(s, l, "op", Op) or_return,
		fault = enum_field(s, l, "fault", Fault) or_return,
		time = natural(s, l, "time", 0, DEADLINE+1) or_return,
	}
	// The preview action has exactly one argument. Every other binding is an
	// observation of the session or of a fault applied to its submitted grant.
	if i.op == .preview {i.verb = last_grant.verb}
	if reviewed {i.argv = decode_argv(s, l, i.op) or_return}
	if !valid_input(i) || (s.step == 0) != (i.op == .init) || !valid_time(i.time) ||
	   (!reviewed && (i.op > .release || i.time == LIVE+1)) {
		return {}, fail(s, "last.input", "approval action with a valid input", i)
	}
	row := Row{
		last = {input = i, grant = last_grant, result = enum_field(s, l, "result", Result) or_return},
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
	}
	if reviewed {
		row.dispatched = bool(field(s, o, "dispatched", json.Boolean) or_return)
		row.last.actor = enum_field(s, l, "actor", Actor) or_return
		row.last.primary = enum_field(s, l, "primary", dd.Error) or_return
		row.last.cleanup = enum_field(s, l, "cleanup", dd.Error) or_return
		row.last.publication = enum_field(s, l, "publication", dd.Publication) or_return
		row.state.physical = bool(field(s, p, "physical", json.Boolean) or_return)
		row.state.outer = bool(field(s, p, "outer", json.Boolean) or_return)
		row.state.checked = bool(field(s, p, "checked", json.Boolean) or_return)
		row.state.accepted_at = natural(s, p, "acceptedAt", 0, DEADLINE+1) or_return
		row.state.snapshot_at = natural(s, p, "snapshotAt", 0, DEADLINE+1) or_return
		row.state.grant_at = natural(s, p, "grantAt", 0, DEADLINE+1) or_return
		row.state.attempts = natural(s, p, "attempts", 0, 1) or_return
		row.state.acquisitions = natural(s, p, "acquisitions", 0, 1) or_return
		row.state.releases = natural(s, p, "releases", 0, 1) or_return
		row.state.journal = natural(s, p, "journal", 0, 1) or_return
		row.state.receipt = natural(s, p, "receipt", 0, 1) or_return
		row.state.inode_changes = natural(s, p, "inodeChanges", 0, 1) or_return
	}
	return row, true
}

@(private)
decode_root :: proc(s: Site, v: json.Value, history: ^History) -> (decoded: json.Array, success: bool) {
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
	seen: bit_set[enum {Last, State, Dispatch}]
	for value in vars {
		name, ok := value.(json.String)
		if !ok {return nil, fail(s, "vars", "variable names", value)}
		old := seen
		switch name {
		case "last": seen += {.Last}
		case "s": seen += {.State}
		case "dispatched": seen += {.Dispatch}
		case: return nil, fail(s, "vars", "approval variables", name)
		}
		if seen == old {return nil, fail(s, "vars", "unique variables", name)}
	}
	if !({.Last, .State} <= seen) {return nil, fail(s, "vars", "last and s", vars)}
	history^ = .Reviewed if .Dispatch in seen else .Historical
	items := field(s, o, "states", json.Array) or_return
	if len(items) == 0 {return nil, fail(s, "states.length", "at least init", 0)}
	return items, true
}

@(private)
APPROVAL_BOUND :: #config(DESKPROOF_BOUND, false)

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
	when APPROVAL_BOUND {
		if len(os.args) != 3 do return fail(s, "launch.argv", "exactly one approval history", len(os.args))
		return check_bound_trace(path, allocator)
	} else {
		data, err := os.read_entire_file(path, allocator)
		if err != nil {return fail(s, "trace.read", "readable ITF", err)}
		defer delete(data, allocator)
		return check_bytes(path, data, allocator)
	}
}

@(private)
check_bytes :: proc(path: string, data: []byte, allocator: mem.Allocator) -> bool {
	rows, history, ok := decode_rows(path, data, allocator)
	if !ok do return false
	defer delete(rows, allocator)
	return replay(path, rows, history)
}

@(private)
decode_rows :: proc(path: string, data: []byte, allocator: mem.Allocator) -> (decoded: []Row, scheme: History, success: bool) {
	s := Site{path, 0}
	if bytes.index_byte(data, 0) >= 0 {return nil, {}, fail(s, "JSON", "no NUL bytes", "NUL byte")}
	root, err := json.parse(data, .JSON, true, allocator)
	if err != nil {return nil, {}, fail(s, "JSON", json.Error.None, err)}
	defer json.destroy_value(root, allocator)
	history: History
	items := decode_root(s, root, &history) or_return
	rows, alloc_err := make([]Row, len(items), allocator)
	if alloc_err != nil {return nil, {}, fail(s, "states.allocate", "allocated rows", alloc_err)}
	for item, n in items {
		s.step = n
		row, ok := decode_row(s, item, history)
		if !ok {
			delete(rows, allocator)
			return nil, {}, false
		}
		rows[n] = row
	}
	return rows, history, true
}

@(private)
read_bound_trace :: proc(path: string, allocator: mem.Allocator) -> ([]u8, link.Error) {
	name: link.Path
	if len(path) < 2 || len(path) >= len(name) || path[0] != '/' || bytes.index_byte(transmute([]u8)path, 0) >= 0 {
		return nil, .Path
	}
	copy(name[:], path)
	fd := posix.open(cstring(raw_data(name[:])), {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 do return nil, .Read
	st: posix.stat_t
	err := link.Error.None
	if posix.fstat(fd, &st) != .OK || transmute(u16)st.st_mode != 0o100400 ||
	   st.st_uid != posix.geteuid() || st.st_nlink != 1 || st.st_size <= 0 || st.st_size >= posix.off_t(max(int)) {
		err = .Path
	}
	data: []u8
	if err == .None {
		alloc_err: mem.Allocator_Error
		data, alloc_err = make([]u8, int(st.st_size), allocator)
		if alloc_err != nil do err = .Allocate
	}
	if err == .None do err = read_trace_bytes(fd, cstring(raw_data(name[:])), st, data)
	if posix.close(fd) != .OK {
		if err == .None do err = .Close
		_ = fail({path, 0}, "trace.close", POSIX_OK, posix.errno())
	}
	if err == .None do return data, err
	delete(data, allocator)
	return nil, err
}

@(private)
read_trace_bytes :: proc(fd: posix.FD, name: cstring, st: posix.stat_t, data: []u8) -> link.Error {
	for at := 0; at < len(data); {
		n := posix.pread(fd, raw_data(data[at:]), uint(len(data))-uint(at), posix.off_t(at))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do return .Read
		at += int(n)
	}
	extra: u8
	for {
		n := posix.pread(fd, &extra, 1, posix.off_t(len(data)))
		if n < 0 && posix.errno() == .EINTR do continue
		if n != 0 do return .Trailing
		break
	}
	opened, named: posix.stat_t
	if posix.fstat(fd, &opened) != .OK || posix.lstat(name, &named) != .OK do return .Path
	for state in ([2]posix.stat_t{opened, named}) {
		if state.st_dev != st.st_dev || state.st_ino != st.st_ino || state.st_mode != st.st_mode ||
		   state.st_uid != st.st_uid || state.st_nlink != st.st_nlink || state.st_size != st.st_size ||
		   state.st_mtim != st.st_mtim || state.st_ctim != st.st_ctim {return .Path}
	}
	return .None
}
