#+build darwin
package handoff

import "core:bytes"
import "core:encoding/json"
import "core:fmt"
import "core:path/filepath"
import "core:mem"
import "core:os"
import "core:reflect"
import "core:strconv"
import "core:sys/posix"
import link "../../transport/link"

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
decode_projection :: proc(s: Site, name: string, value: json.Value, schema: Schema) -> (decoded: Projection, success: bool) {
	o := object(s, name, value, 38 if schema == .Legacy else 54) or_return
	p := Projection{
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
		ticket = natural(s, o, "ticket", SERIAL_MAX if schema == .Legacy else max(u64)) or_return,
		lastTicket = natural(s, o, "lastTicket", SERIAL_MAX if schema == .Legacy else max(u64)) or_return,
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
	}
	if schema != .Legacy {
		p.physical = bool(member(s, o, "physical", json.Boolean) or_return)
		p.takenSerial = natural(s, o, "takenSerial", SERIAL_MAX) or_return
		p.takenKey = natural(s, o, "takenKey", 2) or_return
		p.offerKey = natural(s, o, "offerKey", 2) or_return
		p.hubCounter = natural(s, o, "hubCounter", max(u64)) or_return
		p.keyHeld = bool(member(s, o, "keyHeld", json.Boolean) or_return)
		p.sendCut = tag(s, o, "sendCut", Send_Cut) or_return
		p.fileSynced = bool(member(s, o, "fileSynced", json.Boolean) or_return)
		p.childFailure = tag(s, o, "childFailure", Failure) or_return
		p.childResult = tag(s, o, "childResult", Failure) or_return
		p.pid = natural(s, o, "pid", 1) or_return
		p.birth = natural(s, o, "birth", 1) or_return
		p.waited = tag(s, o, "waited", Wait) or_return
		p.elapsed = natural(s, o, "elapsed", 1900) or_return
		p.termSent = bool(member(s, o, "termSent", json.Boolean) or_return)
		p.killSent = bool(member(s, o, "killSent", json.Boolean) or_return)
	}
	return p, true
}

@(private)
decode_event :: proc(s: Site, v: json.Value, schema: Schema) -> (decoded: Event, success: bool) {
	o := object(s, "last", v, 5) or_return
	raw := member(s, o, "arg", json.String) or_return
	arg := ""
	if raw != "" {
		token, known := reflect.enum_from_name(Argument, raw)
		if !known {return {}, fail(s, "last.arg", "recognized handoff operand", raw)}
		arg, _ = reflect.enum_name_from_value(token)
	}
	return Event{
		op = tag(s, o, "op", Op) or_return,
		arg = arg,
		key = natural(s, o, "key", SERIAL_MAX + 1 if schema == .Legacy else max(u64)) or_return,
		input = decode_binding(s, "last.input", o["input"]) or_return,
		result = tag(s, o, "result", Result) or_return,
	}, true
}

@(private)
ordinary_binding :: proc(b: Binding) -> bool {
	without_consent := PLAN_A
	without_consent.consent = false
	return b == PLAN_A || b == PLAN_B || b == without_consent
}

@(private)
event_binding_valid :: proc(e: Event) -> bool {
	#partial switch e.op {
	case .offerTakeExact, .offerInvalidateExact:
		// These two exact operations encode the offer key in the stamp field.
		return true
	case .issue:
		base := e.input
		switch e.arg {
		case "rows":
			if base.access != 2 {return false}
			base.access = 1
		case "bytes":
			if base.bytes != 2 {return false}
			base.bytes = 1
		case "route":
			if base.route != 2 {return false}
			base.route = 1
		case "level":
			if base.level != 2 {return false}
			base.level = 1
		case "grant":
			if base.grant != 99 {return false}
			base.grant = 21 if base.plan == 1 else 22
		case "stamp":
			if base.stamp != 2 {return false}
			base.stamp = 1
		case "consent":
			if base.consent {return false}
			base.consent = true
		case "exact":
		case: return false
		}
		return ordinary_binding(base)
	}
	// Route/level mutants can retain the substituted issue binding in later
	// events. Keep that typed value decodable for their separate evidence.
	base := e.input
	base.route, base.level = 1, 1
	return e.input.route != 0 && e.input.level != 0 && ordinary_binding(base)
}

@(private)
operands_valid :: proc(e: Event, physical := false) -> bool {
	key := e.key
	ticket := (key == 1 || key == 7) if physical else (key == 1 || key == 2 || key == SERIAL_MAX)
	a := e.arg
	switch e.op {
	case .init:
		return e.input == PLAN_A && e.result == .Idle &&
			(a == "physical" && (key == 0 || key == SERIAL_MAX - 1) if physical else key == 0 && a == "")
	case .generationBoundary:
		return key == 0 && a == "" && e.input == PLAN_A
		case .offerSuccessor:
		return physical && (key == 1 || key == 2) && a == "" && e.input == PLAN_A &&
			(e.result == .Published || e.result == .Refused)
	case .allocateTicket:
		return physical && (key == 1 || key == 2) && a == "" && e.input == PLAN_A && e.result == .Allocated
	case .offerTakeExact, .offerInvalidateExact:
		base := e.input
		base.stamp = PLAN_A.stamp
		return physical && (key == 0 && e.op == .offerTakeExact || key == 1 || key == 2 || key == SERIAL_MAX) &&
			a == "" && (e.input.stamp == 1 || e.input.stamp == 2) && base == PLAN_A
	case .enterKey:
		return physical && ticket && a == "" && (e.result == .Locked || e.result == .Stale)
	case .childFailure:
		return physical && ticket && a == "" && (e.result == .AdmissionInterrupted || e.result == .Indeterminate)
	case .beforeQueue, .queueFailed:
		return physical && ticket && (a == "Prepared_Ack" || a == "Start_Ack") &&
			e.result == (.Observed if e.op == .beforeQueue else .Requested)
	case .sampleRunningWait:
		return physical && a == "" && (key == 999 || key == 1000 || key == 1899 || key == 1900) &&
			(e.result == .None || e.result == .TERM || e.result == .KILL)
	case .offerPublish:
		return !physical && (ticket || key == SERIAL_MAX + 1) && a == "" && e.input == PLAN_A
	case .offerInvalidate:
		return !physical && (key == 1 || key == 2) && a == "" && e.input == PLAN_A
	case .offerTake:
		return !physical && ticket && a == "" && e.input == PLAN_A
	case .review, .launch, .spawn:
		_, mode := reflect.enum_from_name(Mode, a)
		return mode && (ticket || (e.op == .launch && key == 0)) && ordinary_binding(e.input)
	case .peer:
		peer, ok := reflect.enum_from_name(Peer, a)
		return key == 2 && ok && peer != .None && peer != .Won && e.input == PLAN_B
	case .frame:
		return (ticket || key == 0) && (a == "Prepare" || a == "Reserved" || a == "Admitted")
	case .persist:
		return ticket && (a == "rename" || a == "directorySync" || a == "broken" || a == "wrongPredecessor" || physical && a == "fileSync")
	case .queue:
		return ticket && (a == "Prepared_Ack" || a == "Start_Ack")
	case .flush:
		return ticket && (a == "PreparedQueued" || a == "StartQueued")
	case .receive:
		return (ticket || key == 0 || physical && key == 2) && (a == "PreparedFlushed" || a == "StartFlushed")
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
decode_history :: proc(s: Site, v: json.Value) -> (decoded: History, success: bool) {
	o := object(s, "history", v, 4) or_return
	return {
		prevFailure = tag(s, o, "prevFailure", Failure) or_return,
		prevResult = tag(s, o, "prevResult", Failure) or_return,
		exchange = tag(s, o, "exchange", Exchange) or_return,
		expected = tag(s, o, "expected", Failure) or_return,
	}, true
}

@(private)
decode_row :: proc(s: Site, v: json.Value, schema: Schema) -> (decoded: Row, success: bool) {
	count := 3 + int(schema != .Legacy) + int(schema == .Current)
	o := object(s, "state", v, count) or_return
	meta := object(s, "state.#meta", o["#meta"], 1) or_return
	index := member(s, meta, "index", json.Integer) or_return
	if !same(s, "state.#meta.index", json.Integer(s.step), index) {return {}, false}
	row := Row{dispatched = true}
	row.event = decode_event(s, o["last"], schema) or_return
	if !same(s, "state.init", s.step == 0, row.event.op == .init) {return {}, false}
	row.after = decode_projection(s, "s", o["s"], schema) or_return
	if schema != .Legacy {
		row.dispatched = bool(member(s, o, "dispatched", json.Boolean) or_return)
	}
	if schema == .Current {row.history = decode_history(s, o["history"]) or_return}
	return row, true
}

@(private)
decode_trace :: proc(s: Site, data: []byte, allocator: mem.Allocator, historical_source := "", historical_status := "", start_out: ^Start = nil, bound: link.Start = {}, bound_schema: link.Schema = {}) -> (decoded: []Row, success: bool) {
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
	// A historical inventory must be supplied by the coordinator with its
	// exact source and verdict. The normal runner accepts positive traces only.
	historical := historical_source != ""
	if !same(s, "#meta.format", "ITF", string(format)) ||
	   !same(s, "#meta.source", historical_source if historical else MODEL, string(source)) ||
	   !same(s, "#meta.status", historical_status if historical else "ok", string(status)) {return nil, false}
	vars := member(s, o, "vars", json.Array) or_return
	schema := trace_schema(s, vars, historical) or_return
	if bound_schema != {} && !same(s, "vars.schema", bound_schema, link.Schema(int(schema)+1)) {
		return nil, false
	}
	items := member(s, o, "states", json.Array) or_return
	if len(items) == 0 {return nil, fail(s, "states.length", "at least one state", 0)}
	rows, allocation := make([]Row, len(items), allocator)
	if allocation != nil {return nil, fail(s, "states.allocate", nil, allocation)}
	owned := false
	defer if !owned {delete(rows, allocator)}
	rows[0] = decode_row(s, items[0], schema) or_return
	start := trace_start(s, rows[0].event, schema, bound) or_return
	for item, i in items {
		at := Site{s.path, i}
		if i != 0 {rows[i] = decode_row(at, item, schema) or_return}
		if !event_binding_valid(rows[i].event) || !operands_valid(rows[i].event, start.physical) {
			return nil, fail(at, "last.operands", "handoff action operands", rows[i].event)
		}
		if !same(at, "s.physical", start.physical, rows[i].after.physical) ||
		   !validate_edge(at, rows[:i+1], schema, start) {return nil, false}
	}
	if start_out != nil {start_out^ = start}
	owned = true
	// Argument strings refer to enum metadata and survive JSON cleanup.
	return rows, true
}

@(private)
trace_schema :: proc(s: Site, vars: json.Array, historical: bool) -> (Schema, bool) {
	seen: bit_set[enum {State, Event, Dispatch, History}]
	for value in vars {
		name, string_ := value.(json.String)
		if !string_ {return {}, fail(s, "vars", "ITF variable name", value)}
		switch name {
		case "s": seen += {.State}
		case "last": seen += {.Event}
		case "dispatched": seen += {.Dispatch}
		case "history": seen += {.History}
		case: return {}, fail(s, "vars", "handoff ITF variable name", name)
		}
	}
	schema: Schema
	switch {
	case len(vars) == 2 && seen == {.State, .Event} && !historical: schema = .Legacy
	case len(vars) == 3 && seen == {.State, .Event, .Dispatch} && historical: schema = .Frozen
	case len(vars) == 4 && seen == {.State, .Event, .Dispatch, .History} && !historical: schema = .Current
	case: return {}, fail(s, "vars", "exact schema for the selected trace source", vars)
	}
	return schema, true
}

@(private)
trace_start :: proc(s: Site, event: Event, schema: Schema, bound: link.Start = {}) -> (Start, bool) {
	if schema == .Legacy || event.arg == "" {
		return {}, same(s, "init.start", true, bound == {} || bound == .Init)
	}
	if event.arg != "physical" || (event.key != 0 && event.key != SERIAL_MAX - 1) {
		return {}, fail(s, "init.operands", "physical start with a legal serial preimage", event)
	}
	start := Start{physical = true, serial_before = event.key}
	if bound != {} {
		valid := bound == .Serial && event.key == SERIAL_MAX-1 ||
			(bound == .Physical || bound == .Independent) && event.key == 0
		if !valid {return {}, fail(s, "init.start", bound, event)}
	}
	if bound == .Independent || bound == {} && filepath.base(s.path) == "physical_independent_ticket_run.itf.json" {
		if event.key != 0 {return {}, fail(s, "init.serial", u64(0), event.key)}
		start.hub_before = 6
	}
	return start, true
}

@(private)
validate_edge :: proc(s: Site, prefix: []Row, schema: Schema, start: Start) -> bool {
	row := prefix[len(prefix)-1]
	if len(prefix) == 1 {
		return same(s, "init.dispatched", true, row.dispatched) &&
			same(s, "init.history", History{}, row.history) &&
			same(s, "init.serial", start.serial_before, row.after.serial) &&
			same(s, "init.hubCounter", start.hub_before, row.after.hubCounter) &&
			same(s, "init.childFailure", Failure.None, row.after.childFailure) &&
			same(s, "init.childResult", Failure.None, row.after.childResult)
	}
	prior := prefix[len(prefix)-2]
	if !row.dispatched {
		if prior.after.phase != .Retired && prior.after.phase != .Blocked && prior.after.phase != .Rejected {
			return fail(s, "dispatched", "terminal stutter", prior.after.phase)
		}
		if !compare_event(s, "stutter.last", prior.event, row.event) ||
		   !compare_projection(s, "stutter.s", prior.after, row.after) {return false}
	}
	if schema != .Current {return true}
	h: History
	if start.physical {
		h = prior.history
		h.prevFailure, h.prevResult = prior.after.childFailure, prior.after.childResult
		if row.dispatched {
			e := row.event
			if h.expected == .None && (e.op == .loss || e.op == .queueFailed || e.op == .persist && e.arg == "broken") {
				h.expected = .AdmissionInterrupted if h.exchange == .Prepare else .Indeterminate
			}
			#partial switch e.op {
			case .frame:
				if e.arg == "Prepare" && e.result == .Prepared {h.exchange = .Prepare}
				if e.arg == "Reserved" && e.result == .Confirmed {h.exchange = .Reserved}
			case .receive:
				if e.result == .Received && (e.arg == "PreparedFlushed" && h.exchange == .Prepare ||
				   e.arg == "StartFlushed" && h.exchange == .Reserved) {h.exchange = .None}
			case:
			}
		}
	}
	return same(s, "history.prevFailure", h.prevFailure, row.history.prevFailure) &&
		same(s, "history.prevResult", h.prevResult, row.history.prevResult) &&
		same(s, "history.exchange", h.exchange, row.history.exchange) &&
		same(s, "history.expected", h.expected, row.history.expected) &&
		same(s, "model.childFailure", h.expected, row.after.childFailure) &&
		same(s, "model.childResult", h.expected if row.dispatched && row.event.op == .childFailure else h.prevResult,
			row.after.childResult)
}

// Read-only admission for the frozen evidence lane. Historical status and
// source come from its verified inventory, never from the trace body.
validate_frozen_trace :: proc(path: string, data: []byte, allocator: mem.Allocator, source, status: string) -> bool {
	if source == "" || status == "" {return false}
	rows := decode_trace(Site{path, 0}, data, allocator, source, status) or_return
	delete(rows, allocator)
	return true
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

@(private)
FROZEN_PHYSICAL :: #load("../../regressions/handoff/physicalInit/prefix.itf.json.baseline")
@(private)
FROZEN_SERIAL :: #load("../../regressions/handoff/physicalSerialInit/prefix.itf.json.baseline")

@(private)
validate_frozen_bound :: proc(path: string, data: []byte, allocator: mem.Allocator, source, status: string) -> bool {
	s := Site{path, 0}
	id, err := link.launch_identity()
	if err != .None || id.schema != .Frozen_Handoff || status != "violation" ||
	   !(id.start == .Physical || id.start == .Serial) {
		return fail(s, "historical.identity", "frozen physical violation", id)
	}
	rows := decode_trace(s, data, allocator, source, status, bound = id.start, bound_schema = id.schema) or_return
	defer delete(rows, allocator)
	baseline := FROZEN_PHYSICAL if id.start == .Physical else FROZEN_SERIAL
	return compare_frozen_word(s, rows, baseline, id.start, allocator)
}

@(private)
compare_frozen_word :: proc(s: Site, rows: []Row, baseline: []byte, start: link.Start, allocator: mem.Allocator) -> bool {
	value, err := json.parse(baseline, .JSON, true, allocator)
	if err != nil {return fail(s, "historical.baseline", json.Error(nil), err)}
	defer json.destroy_value(value, allocator)
	obj := object(s, "historical.baseline", value, 3) or_return
	meta := object(s, "historical.baseline.#meta", obj["#meta"], 6) or_return
	source := member(s, meta, "source", json.String) or_return
	status := member(s, meta, "status", json.String) or_return
	frozen := decode_trace(s, baseline, allocator, source, status, bound = start, bound_schema = .Frozen_Handoff) or_return
	defer delete(frozen, allocator)
	if !same(s, "historical.rows", len(frozen), len(rows)) {return false}
	for row, i in rows {
		at := Site{s.path, i}
		if !compare_event(at, "historical.last", frozen[i].event, row.event) ||
		   !compare_projection(at, "historical.s", frozen[i].after, row.after) ||
		   !same(at, "historical.dispatched", frozen[i].dispatched, row.dispatched) {return false}
		agrees := row.after.childResult == .None ||
			(row.after.physical && row.after.childResult == row.after.childFailure)
		if !same(at, "historical.child_result_agreement", i < 11, agrees) {return false}
	}
	fmt.printfln("handoff historical negative start=%v step=11 field=s.childResult expected=AdmissionInterrupted actual=Indeterminate",
		start)
	return true
}

@(private)
read_bound_trace :: proc(s: Site, allocator: mem.Allocator) -> ([]byte, bool) {
	path: [posix.PATH_MAX]u8
	if len(s.path) < 2 || len(s.path) >= len(path) || s.path[0] != '/' ||
	   bytes.index_byte(transmute([]u8)s.path, 0) >= 0 {
		return nil, fail(s, "trace.path", "absolute bounded path", s.path)
	}
	copy(path[:], s.path)
	fd := posix.open(cstring(raw_data(path[:])), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {})
	if fd < 0 {return nil, fail(s, "trace.open", "private pinned ITF", posix.errno())}
	before: posix.stat_t
	checked := posix.fstat(fd, &before) == .OK &&
		posix.S_ISREG(before.st_mode) && transmute(u16)before.st_mode & 0o7777 == 0o400 &&
		before.st_nlink == 1 && before.st_uid == posix.geteuid() &&
		before.st_size > 0 && before.st_size < posix.off_t(max(int))
	data: []byte
	if checked {
		data, checked = read_pinned_trace(s, fd, before, allocator)
	}
	named: posix.stat_t
	bound := posix.lstat(cstring(raw_data(path[:])), &named) == .OK && named.st_dev == before.st_dev &&
		named.st_ino == before.st_ino && named.st_mode == before.st_mode &&
		named.st_size == before.st_size && named.st_uid == before.st_uid && named.st_nlink == before.st_nlink &&
		named.st_mtim == before.st_mtim && named.st_ctim == before.st_ctim
	closed := posix.close(fd)
	if !checked || !bound || closed != .OK {
		delete(data, allocator)
		return nil, fail(s, "trace.pin", "complete read from stable private file", closed)
	}
	return data, true
}

@(private)
read_pinned_trace :: proc(s: Site, fd: posix.FD, before: posix.stat_t, allocator: mem.Allocator) -> ([]byte, bool) {
	now, clock_err := link.now_ms()
	if clock_err != .None {return nil, fail(s, "trace.clock", link.Error.None, clock_err)}
	end, end_err := link.ordinary_end(now, max(u64))
	if end_err != .None {return nil, fail(s, "trace.deadline", link.Error.None, end_err)}
	data, err := make([]byte, int(before.st_size), allocator)
	if err != nil {return nil, fail(s, "trace.allocate", nil, err)}
	published := false
	defer if !published {delete(data, allocator)}
	at := 0
	for at < len(data) {
		now, clock_err = link.now_ms()
		if clock_err != .None || now >= end {return nil, fail(s, "trace.deadline", end, now)}
		n := posix.read(fd, raw_data(data[at:]), uint(len(data))-uint(at))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return nil, fail(s, "trace.read", len(data), at)}
		at += int(n)
	}
	extra: u8
	for {
		now, clock_err = link.now_ms()
		if clock_err != .None || now >= end {return nil, fail(s, "trace.end.deadline", end, now)}
		n := posix.read(fd, &extra, 1)
		if n < 0 && posix.errno() == .EINTR {continue}
		if n != 0 {return nil, fail(s, "trace.end", "EOF", n)}
		break
	}
	published = true
	return data, true
}
