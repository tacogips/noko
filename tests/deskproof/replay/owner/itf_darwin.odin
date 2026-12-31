#+build darwin
package owner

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

@(private)
Site :: struct {path: string, step: int}

@(private)
fail :: proc(s: Site, field: string, expected, actual: any) -> bool {
	fmt.eprintf("owner trace=%s step=%d field=%s expected=%v actual=%v\n",
		s.path, s.step, field, expected, actual)
	return false
}

@(private)
same :: proc(s: Site, field: string, expected, actual: $T) -> bool {
	return expected == actual || fail(s, field, expected, actual)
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
	   !same(s, "#meta.source", "tests/deskproof/owner.qnt", string(source)) ||
	   !same(s, "#meta.status", "ok", string(status)) {return nil, nil, false}
	vars := field(s, o, "vars", json.Array) or_return
	names := [?]string{"last", "s"}
	if !same(s, "vars.length", len(names), len(vars)) {return nil, nil, false}
	for name, i in names {
		count := 0
		for item in vars {
			if text, ok := item.(json.String); ok && text == name {count += 1}
		}
		if !same(s, fmt.tprintf("vars[%d] %s occurrences", i, name), 1, count) {return nil, nil, false}
	}
	states := field(s, o, "states", json.Array) or_return
	if len(states) == 0 || u64(len(states)) > u64(max(u32)) {
		return nil, nil, fail(s, "states.length", "1..uint32 max", len(states))
	}
	owned = true
	return v, states, true
}

@(private)
BOUND :: #config(DESKPROOF_BOUND, false)

// Replay one complete owner ITF. The sealed launch chooses the bound route.
check_trace :: proc(path: string, allocator: mem.Allocator) -> bool {
	context.allocator = allocator
	if !BOUND {return check_owner_trace(path, allocator, {}, nil)}
	projection_owned := false
	id, launch_error := link.launch_identity()
	ok := false
	if launch_error != .None || id.lane != .Owner || id.schema != .Current ||
	   (id.start != .Init && id.start != .Physical) {
		_ = fail(Site{path, 0}, "launch.identity", "current owner identity", launch_error)
	} else {
		ok = check_owner_trace(path, allocator, id, &projection_owned)
	}
	projection_closed := !projection_owned || posix.close(link.PROJECTION_FD) == .OK
	record_closed := posix.close(link.RECORD_FD) == .OK
	return ok && projection_closed && record_closed
}

@(private)
check_owner_trace :: proc(path: string, allocator: mem.Allocator, admitted: link.Identity,
	projection_owned: ^bool) -> bool {
	s := Site{path, 0}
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
	plan: link.Plan
	root_path: link.Path
	root_pin: link.Pin
	bound_private := false
	if BOUND {
		bind_error: link.Error
		plan, bind_error = link.bind(path, data, .Owner, .Current, admitted.start, admitted.rows)
		if bind_error != .None {return fail(s, "launch.bind", link.Error.None, bind_error)}
		id, private_route, path_root, pin_root, info_error := link.launch_info(&plan)
		if info_error != .None || id != admitted {
			return fail(s, "launch.route", "same sealed identity", info_error)
		}
		bound_private, root_path, root_pin = private_route, path_root, pin_root
		projection_owned^ = private_route
	}
	root, items := decode_root(s, data, allocator) or_return
	defer json.destroy_value(root, allocator)

	// Validate every row before creating a fixture or dispatching an operation.
	states := make([]State, len(items), allocator) or_else nil
	if states == nil {return fail(s, "trace.states", "allocated states", "allocation failed")}
	defer delete(states, allocator)
	physical := decode_rows(s, items, states) or_return
	if !BOUND {return replay(path, states, physical, allocator)}
	start := link.Start.Physical if physical else link.Start.Init
	if start != admitted.start || u32(len(states)) != admitted.rows {
		return fail(s, "launch.trace", "sealed initial action and row count", "mismatch")
	}
	if bound_private {
		return replay_private(path, states, &plan, admitted, &root_path, root_pin, allocator, projection_owned)
	}
	scratch_path := fmt.tprintf("%s/scratch", string(cstring(raw_data(root_path[:]))))
	return replay(path, states, physical, allocator, scratch_path)
}


// Quint encodes the choice of initial action in s.physical because both
// initializers emit last.op = "init". Treat only the initial marker as input.
@(private)
decode_rows :: proc(s: Site, items: json.Array, states: []State) -> (physical: bool, success: bool) {
	s := s
	for item, i in items {
		s.step = i
		states[i] = decode_state(s, item) or_return
		if i == 0 {physical = states[i].post.physical}
		if !same(s, "s.physical", physical, states[i].post.physical) {return false, false}
		#partial switch states[i].input.op {
		case .probeLock, .renameOpen, .readProcess, .takeAck, .publishAck, .shutdown:
			if !physical {return false, fail(s, "last.op", "physical history", states[i].input.op)}
		case .reply:
			if physical {return false, fail(s, "last.op", "abstract history", states[i].input.op)}
		}
	}
	return physical, true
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

@(private)
Stamp :: struct {owner, epoch, lock, generation, profile, challenge: u64}

@(private)
Request :: struct {
	stamp: Stamp,
	nonce: u64,
	chain, materialized, live: bool,
}

@(private)
Projection :: struct {
	stamp, ready, ready_bytes: Stamp,
	frozen, wire, claimed, pending, accepted, reply, ack, process_bytes: Request,
	host_attached: bool,
	submitted_at: u64,
	expired, accepting, physical, fault, retired, decoded: bool,
}

@(private)
Op :: enum {
	init, lock, probeLock, hostAttach, ready, freeze, submit, renameOpen, readProcess, consume, rotate,
	deliver, takeAck, publishAck, reply, read, select, generationBoundary, expire, stop, crash, replaceLock, shutdown,
}

@(private)
Result :: enum {
	None, Elected, Held, HostAttached, Detached, Ready, Refused, Frozen, Submitted,
	Claimed, Pending, Delivered, Replied, Attached, Invalidated, Selected, Max, Cut,
	HistoryLimit, Acquired, Contended, Renamed, Read, InFlight, Fault, Waiting, Retired,
}

@(private)
Input :: struct {op: Op, arg: int}
@(private)
Effect :: struct {result: Result, input, echoed: Request, called: bool}
@(private)
State :: struct {input: Input, effect: Effect, post: Projection}

@(private)
boolean :: proc(s: Site, o: json.Object, name: string) -> (bool, bool) {
	b, ok := field(s, o, name, json.Boolean)
	return bool(b), ok
}

@(private)
decode_stamp :: proc(s: Site, name: string, v: json.Value) -> (decoded: Stamp, ok: bool) {
	o := object(s, name, v, 6) or_return
	generation := natural(s, o, "generation", max(u64)) or_return
	if generation > 3 && generation != max(u64) {
		return {}, fail(s, "generation", "0..3 or uint64 max", generation)
	}
	return {
		owner = natural(s, o, "owner", 2) or_return,
		epoch = natural(s, o, "epoch", 2) or_return,
		lock = natural(s, o, "lock", 2) or_return,
		generation = generation,
		profile = natural(s, o, "profile", 2) or_return,
		challenge = natural(s, o, "challenge", 2) or_return,
	}, true
}

@(private)
decode_request :: proc(s: Site, name: string, v: json.Value) -> (decoded: Request, ok: bool) {
	o := object(s, name, v, 5) or_return
	return {
		stamp = decode_stamp(s, "request.stamp", o["stamp"]) or_return,
		nonce = natural(s, o, "nonce", 1) or_return,
		chain = boolean(s, o, "chain") or_return,
		materialized = boolean(s, o, "materialized") or_return,
		live = boolean(s, o, "live") or_return,
	}, true
}

@(private)
decode_state :: proc(s: Site, v: json.Value) -> (decoded: State, ok: bool) {
	o := object(s, "state", v, 3) or_return
	meta := object(s, "state.#meta", o["#meta"], 1) or_return
	index := field(s, meta, "index", json.Integer) or_return
	if !same(s, "state.#meta.index", json.Integer(s.step), index) {return {}, false}
	e := object(s, "last", o["last"], 6) or_return
	op := enum_field(s, e, "op", Op) or_return
	arg_text := bigint(s, e, "arg") or_return
	arg, parsed := strconv.parse_int(arg_text, 10)
	buf: [24]u8
	if !parsed || arg_text != fmt.bprintf(buf[:], "%d", arg) {
		return {}, fail(s, "last.arg", "canonical integer", arg_text)
	}
	valid := false
	switch op {
	case .init, .freeze, .takeAck, .reply, .generationBoundary, .expire, .stop, .crash, .replaceLock:
		valid = arg == 0
	case .lock, .probeLock, .read, .select:
		valid = arg == 1 || arg == 2
	case .ready:
		valid = arg >= -2 && arg <= 2 && arg != 0
	case .hostAttach, .rotate, .deliver, .publishAck, .shutdown:
		valid = arg == 0 || arg == 1
	case .submit:
		valid = arg >= 0 && arg <= 3
	case .renameOpen, .readProcess, .consume:
		valid = arg >= 1 && arg <= 2
	}
	if !valid || ((op == .init) != (s.step == 0)) {
		return {}, fail(s, "last.op/arg", "operation and argument in the owner domain", Input{op, arg})
	}
	p := object(s, "s", o["s"], 19) or_return
	return {
		input = {op, arg},
		effect = {
			result = enum_field(s, e, "result", Result) or_return,
			input = decode_request(s, "last.input", e["input"]) or_return,
			echoed = decode_request(s, "last.echoed", e["echoed"]) or_return,
			called = boolean(s, e, "called") or_return,
		},
		post = {
			stamp = decode_stamp(s, "s.stamp", p["stamp"]) or_return,
			ready = decode_stamp(s, "s.ready", p["ready"]) or_return,
			ready_bytes = decode_stamp(s, "s.readyBytes", p["readyBytes"]) or_return,
			frozen = decode_request(s, "s.frozen", p["frozen"]) or_return,
			wire = decode_request(s, "s.wire", p["wire"]) or_return,
			claimed = decode_request(s, "s.claimed", p["claimed"]) or_return,
			pending = decode_request(s, "s.pending", p["pending"]) or_return,
			accepted = decode_request(s, "s.accepted", p["accepted"]) or_return,
			reply = decode_request(s, "s.reply", p["reply"]) or_return,
			host_attached = boolean(s, p, "hostAttached") or_return,
			submitted_at = natural(s, p, "submittedAt", 2) or_return,
			expired = boolean(s, p, "expired") or_return,
			accepting = boolean(s, p, "accepting") or_return,
			physical = boolean(s, p, "physical") or_return,
			ack = decode_request(s, "s.ack", p["ack"]) or_return,
			fault = boolean(s, p, "fault") or_return,
			retired = boolean(s, p, "retired") or_return,
			process_bytes = decode_request(s, "s.processBytes", p["processBytes"]) or_return,
			decoded = boolean(s, p, "decoded") or_return,
		},
	}, true
}

@(private)
measure :: proc(s: Site, first: ^string, path: string, expected, actual: $T) -> bool {
	if same(s, path, expected, actual) {return true}
	if first != nil {first^ = path}
	return false
}

@(private)
compare_stamp :: proc(s: Site, first: ^string, path: string, want, got: Stamp) -> bool {
	if want == got {return true}
	return measure(s, first, fmt.tprintf("%s.owner", path), want.owner, got.owner) &&
	       measure(s, first, fmt.tprintf("%s.epoch", path), want.epoch, got.epoch) &&
	       measure(s, first, fmt.tprintf("%s.lock", path), want.lock, got.lock) &&
	       measure(s, first, fmt.tprintf("%s.generation", path), want.generation, got.generation) &&
	       measure(s, first, fmt.tprintf("%s.profile", path), want.profile, got.profile) &&
	       measure(s, first, fmt.tprintf("%s.challenge", path), want.challenge, got.challenge)
}

@(private)
compare_request :: proc(s: Site, first: ^string, path: string, want, got: Request) -> bool {
	if want == got {return true}
	return compare_stamp(s, first, fmt.tprintf("%s.stamp", path), want.stamp, got.stamp) &&
	       measure(s, first, fmt.tprintf("%s.nonce", path), want.nonce, got.nonce) &&
	       measure(s, first, fmt.tprintf("%s.chain", path), want.chain, got.chain) &&
	       measure(s, first, fmt.tprintf("%s.materialized", path), want.materialized, got.materialized) &&
	       measure(s, first, fmt.tprintf("%s.live", path), want.live, got.live)
}

@(private)
compare_projection :: proc(s: Site, first: ^string, path: string, w, p: Projection) -> bool {
	if w == p {return true}
	return compare_stamp(s, first, fmt.tprintf("%s.stamp", path), w.stamp, p.stamp) &&
	       compare_stamp(s, first, fmt.tprintf("%s.ready", path), w.ready, p.ready) &&
	       compare_request(s, first, fmt.tprintf("%s.frozen", path), w.frozen, p.frozen) &&
	       compare_request(s, first, fmt.tprintf("%s.wire", path), w.wire, p.wire) &&
	       compare_request(s, first, fmt.tprintf("%s.claimed", path), w.claimed, p.claimed) &&
	       compare_request(s, first, fmt.tprintf("%s.pending", path), w.pending, p.pending) &&
	       compare_request(s, first, fmt.tprintf("%s.accepted", path), w.accepted, p.accepted) &&
	       compare_request(s, first, fmt.tprintf("%s.reply", path), w.reply, p.reply) &&
	       measure(s, first, fmt.tprintf("%s.hostAttached", path), w.host_attached, p.host_attached) &&
	       measure(s, first, fmt.tprintf("%s.submittedAt", path), w.submitted_at, p.submitted_at) &&
	       measure(s, first, fmt.tprintf("%s.expired", path), w.expired, p.expired) &&
	       measure(s, first, fmt.tprintf("%s.accepting", path), w.accepting, p.accepting) &&
	       measure(s, first, fmt.tprintf("%s.physical", path), w.physical, p.physical) &&
	       compare_stamp(s, first, fmt.tprintf("%s.readyBytes", path), w.ready_bytes, p.ready_bytes) &&
	       compare_request(s, first, fmt.tprintf("%s.ack", path), w.ack, p.ack) &&
	       measure(s, first, fmt.tprintf("%s.fault", path), w.fault, p.fault) &&
	       measure(s, first, fmt.tprintf("%s.retired", path), w.retired, p.retired) &&
	       compare_request(s, first, fmt.tprintf("%s.processBytes", path), w.process_bytes, p.process_bytes) &&
	       measure(s, first, fmt.tprintf("%s.decoded", path), w.decoded, p.decoded)
}

@(private)
compare :: proc(s: Site, row: State, effect: Effect, p: Projection, first: ^string = nil) -> bool {
	e := row.effect
	return compare_request(s, first, "last.input", e.input, effect.input) &&
	       measure(s, first, "last.result", e.result, effect.result) &&
	       compare_request(s, first, "last.echoed", e.echoed, effect.echoed) &&
	       measure(s, first, "last.called", e.called, effect.called) &&
	       compare_projection(s, first, "s", row.post, p)
}
