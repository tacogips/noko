#+build darwin
package handoff

import "core:bytes"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import "core:strconv"

@(private)
object :: proc(s: Site, name: string, v: json.Value, keys: int) -> (json.Object, bool) {
	o, ok := v.(json.Object)
	if !ok {return nil, fail(s, name, "JSON object", v)}
	if !same(s, name, keys, len(o)) {return nil, false}
	return o, true
}

@(private)
member :: proc(s: Site, o: json.Object, name: string, $T: typeid) -> (T, bool) {
	v, ok := o[name].(T)
	if !ok {return {}, fail(s, name, type_info_of(T), o[name])}
	return v, true
}

@(private)
tag :: proc(s: Site, o: json.Object, name: string, $T: typeid) -> (decoded: T, success: bool) {
	t := member(s, o, name, json.String) or_return
	v, ok := reflect.enum_from_name(T, t)
	if !ok {return {}, fail(s, name, type_info_of(T), t)}
	return v, true
}

@(private)
natural :: proc(s: Site, o: json.Object, name: string, limit: u64) -> (decoded: u64, success: bool) {
	w := object(s, name, o[name], 1) or_return
	t, present := w["#bigint"].(json.String)
	if !present {return 0, fail(s, name, "ITF #bigint decimal string", o[name])}
	n, ok := strconv.parse_u64(t, 10)
	buf: [24]byte
	if !ok || n > limit || t != fmt.bprintf(buf[:], "%d", n) {
		return 0, fail(s, name, fmt.tprintf("canonical decimal in 0..%d", limit), t)
	}
	return n, true
}

@(private)
decode_binding :: proc(s: Site, name: string, value: json.Value) -> (decoded: Binding, success: bool) {
	o := object(s, name, value, 10) or_return
	return {
		session = natural(s, o, "session", 1) or_return,
		plan = natural(s, o, "plan", 2) or_return,
		instance = natural(s, o, "instance", 12) or_return,
		grant = natural(s, o, "grant", 99) or_return,
		stamp = natural(s, o, "stamp", 2) or_return,
		access = natural(s, o, "access", 2) or_return,
		bytes = natural(s, o, "bytes", 2) or_return,
		route = natural(s, o, "route", 2) or_return,
		level = natural(s, o, "level", 2) or_return,
		consent = bool(member(s, o, "consent", json.Boolean) or_return),
	}, true
}

@(private)
decode_projection :: proc(s: Site, name: string, value: json.Value) -> (decoded: Projection, success: bool) {
	o := object(s, name, value, 38) or_return
	return {
		phase = tag(s, o, "phase", Phase) or_return,
		child = tag(s, o, "child", Child) or_return,
		disk = tag(s, o, "disk", Disk) or_return,
		durable = tag(s, o, "durable", Disk) or_return,
		pending = tag(s, o, "pending", Pending) or_return,
		ack = tag(s, o, "ack", Ack) or_return,
		visible = bool(member(s, o, "visible", json.Boolean) or_return),
		premature = bool(member(s, o, "premature", json.Boolean) or_return),
		committed = bool(member(s, o, "committed", json.Boolean) or_return),
		offer = natural(s, o, "offer", SERIAL_MAX) or_return,
		serial = natural(s, o, "serial", SERIAL_MAX) or_return,
		ticket = natural(s, o, "ticket", SERIAL_MAX) or_return,
		lastTicket = natural(s, o, "lastTicket", SERIAL_MAX) or_return,
		generation = natural(s, o, "generation", max(u64)) or_return,
		nextSession = natural(s, o, "nextSession", 2) or_return,
		mode = tag(s, o, "mode", Mode) or_return,
		frozen = decode_binding(s, "frozen", o["frozen"]) or_return,
		actual = decode_binding(s, "actual", o["actual"]) or_return,
		reviewed = bool(member(s, o, "reviewed", json.Boolean) or_return),
		owner = bool(member(s, o, "owner", json.Boolean) or_return),
		live = bool(member(s, o, "live", json.Boolean) or_return),
		stop = bool(member(s, o, "stop", json.Boolean) or_return),
		exited = bool(member(s, o, "exited", json.Boolean) or_return),
		locked = bool(member(s, o, "locked", json.Boolean) or_return),
		uncertain = bool(member(s, o, "uncertain", json.Boolean) or_return),
		blocked = bool(member(s, o, "blocked", json.Boolean) or_return),
		retryable = bool(member(s, o, "retryable", json.Boolean) or_return),
		reaped = bool(member(s, o, "reaped", json.Boolean) or_return),
		orphan = bool(member(s, o, "orphan", json.Boolean) or_return),
		peer = tag(s, o, "peer", Peer) or_return,
		reserved = bool(member(s, o, "reserved", json.Boolean) or_return),
		abandoned = bool(member(s, o, "abandoned", json.Boolean) or_return),
		mkdir = bool(member(s, o, "mkdir", json.Boolean) or_return),
		started = bool(member(s, o, "started", json.Boolean) or_return),
		issued = natural(s, o, "issued", 1) or_return,
		winner = tag(s, o, "winner", Winner) or_return,
		loss = tag(s, o, "loss", Loss) or_return,
		status = tag(s, o, "status", Status) or_return,
	}, true
}

@(private)
decode_event :: proc(s: Site, v: json.Value) -> (decoded: Event, success: bool) {
	o := object(s, "last", v, 5) or_return
	raw := member(s, o, "arg", json.String) or_return
	arg := ""
	if raw != "" {
		token, known := reflect.enum_from_name(Argument, raw)
		if !known {return {}, fail(s, "last.arg", "recognized handoff operand", raw)}
		arg, _ = reflect.enum_name_from_value(token)
	}
	e := Event{
		op = tag(s, o, "op", Op) or_return,
		arg = arg,
		key = natural(s, o, "key", SERIAL_MAX + 1) or_return,
		input = decode_binding(s, "last.input", o["input"]) or_return,
		result = tag(s, o, "result", Result) or_return,
	}
	if !operands_valid(e) {return {}, fail(s, "last.operands", "handoff action operands", e)}
	return e, true
}

@(private)
operands_valid :: proc(e: Event) -> bool {
	key := e.key
	ticket := key == 1 || key == 2 || key == SERIAL_MAX
	a := e.arg
	switch e.op {
	case .init, .generationBoundary:
		return key == 0 && a == ""
	case .offerPublish:
		return (ticket || key == SERIAL_MAX + 1) && a == ""
	case .offerInvalidate:
		return (key == 1 || key == 2) && a == ""
	case .offerTake:
		return ticket && a == ""
	case .review, .launch, .spawn:
		_, mode := reflect.enum_from_name(Mode, a)
		valid_binding := e.input == PLAN_A || e.input == PLAN_B ||
			e.input == (Binding{session = 1, plan = 1, instance = 11, grant = 21, stamp = 1,
				access = 1, bytes = 1, route = 1, level = 1})
		return mode && (ticket || (e.op == .launch && key == 0)) && (e.op != .review || valid_binding)
	case .peer:
		peer, ok := reflect.enum_from_name(Peer, a)
		return key == 2 && ok && peer != .None && peer != .Won
	case .frame:
		return (ticket || key == 0) && (a == "Prepare" || a == "Reserved" || a == "Admitted")
	case .persist:
		return ticket && (a == "rename" || a == "directorySync" || a == "broken" || a == "wrongPredecessor")
	case .queue:
		return ticket && (a == "Prepared_Ack" || a == "Start_Ack")
	case .flush:
		return ticket && (a == "PreparedQueued" || a == "StartQueued")
	case .receive:
		return (ticket || key == 0) && (a == "PreparedFlushed" || a == "StartFlushed")
	case .reserve, .mkdir, .start, .retire, .signal:
		return ticket && a == ""
	case .competingReserve:
		return (key == 1 || key == 2) && a == ""
	case .issue:
		return ticket && (a == "exact" || a == "rows" || a == "bytes" || a == "route" ||
			a == "level" || a == "grant" || a == "stamp" || a == "consent")
	case .finish:
		return (ticket || key == 0) && (a == "Completed" || a == "Cancelled" || a == "Failed")
	case .stop:
		return (ticket || key == 0) && a == ""
	case .loss:
		return ticket && (a == "socket" || a == "owner" || a == "expiry")
	case .exit:
		return ticket && (a == "wait" || a == "orphan" || a == "uncertain")
	case .reconcile:
		return ticket && (a == "exact" || a == "absent" || a == "settled" ||
			a == "damaged" || a == "busy" || a == "wrongBirth" || a == "wrongPin")
	}
	return false
}

@(private)
decode_row :: proc(s: Site, v: json.Value) -> (decoded: Row, success: bool) {
	o := object(s, "state", v, 3) or_return
	meta := object(s, "state.#meta", o["#meta"], 1) or_return
	index := member(s, meta, "index", json.Integer) or_return
	if !same(s, "state.#meta.index", json.Integer(s.step), index) {return {}, false}
	e := decode_event(s, o["last"]) or_return
	if !same(s, "state.init", s.step == 0, e.op == .init) {return {}, false}
	p := decode_projection(s, "s", o["s"]) or_return
	return {e, p}, true
}

@(private)
decode_trace :: proc(s: Site, data: []byte, allocator: mem.Allocator) -> (decoded: []Row, success: bool) {
	if bytes.index_byte(data, 0) >= 0 {return nil, fail(s, "JSON", "no NUL bytes", "NUL byte")}
	value, err := json.parse(data, .JSON, true, allocator)
	if err != .None {return nil, fail(s, "JSON", json.Error.None, err)}
	defer json.destroy_value(value, allocator)
	o := object(s, "trace", value, 3) or_return
	meta := object(s, "#meta", o["#meta"], 6) or_return
	format := member(s, meta, "format", json.String) or_return
	source := member(s, meta, "source", json.String) or_return
	status := member(s, meta, "status", json.String) or_return
	_ = member(s, meta, "format-description", json.String) or_return
	_ = member(s, meta, "description", json.String) or_return
	_ = member(s, meta, "timestamp", json.Integer) or_return
	if !same(s, "#meta.format", "ITF", string(format)) ||
	   !same(s, "#meta.source", MODEL, string(source)) ||
	   !same(s, "#meta.status", "ok", string(status)) {return nil, false}
	vars := member(s, o, "vars", json.Array) or_return
	if len(vars) != 2 {return nil, fail(s, "vars", "last and s", vars)}
	first, first_ok := vars[0].(json.String)
	second, second_ok := vars[1].(json.String)
	if !first_ok || !second_ok || !((first == "s" && second == "last") || (first == "last" && second == "s")) {
		return nil, fail(s, "vars", "last and s", vars)
	}
	items := member(s, o, "states", json.Array) or_return
	if len(items) == 0 {return nil, fail(s, "states.length", "at least one state", 0)}
	rows, allocation := make([]Row, len(items), allocator)
	if allocation != nil {return nil, fail(s, "states.allocate", nil, allocation)}
	owned := false
	defer if !owned {delete(rows, allocator)}
	for item, i in items {
		at := Site{s.path, i}
		rows[i] = decode_row(at, item) or_return
	}
	owned = true
	// Argument strings refer to enum metadata and survive JSON cleanup.
	return rows, true
}

@(private)
read_trace :: proc(s: Site, f: ^os.File, allocator: mem.Allocator) -> ([]byte, bool) {
	size, stat := os.file_size(f)
	if stat != nil || size <= 0 || size > i64(max(int)) {
		return nil, fail(s, "trace.size", "readable nonempty file", size)
	}
	data, allocation := make([]byte, int(size), allocator)
	if allocation != nil {return nil, fail(s, "trace.allocate", size, allocation)}
	owned := false
	defer if !owned {delete(data, allocator)}
	n, err := os.read_full(f, data)
	if err != nil || n != len(data) {return nil, fail(s, "trace.read", size, n)}
	extra: [1]byte
	n, err = os.read(f, extra[:])
	if n != 0 || err != .EOF {return nil, fail(s, "trace.end", "end of file", err)}
	owned = true
	return data, true
}
