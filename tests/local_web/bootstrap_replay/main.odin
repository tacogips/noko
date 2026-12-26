package main

// External ITF replay for odin/localweb/bootstrap.qnt. Every row decodes its
// inputs from `inp`, runs the public production admission, decision and encoder
// and compares every field of `s`. Actual values never come from `s`.
// `vectors` mode runs the Lean #guard rows against the production decision.
// Success prints the number of traces or vectors that were compared completely.

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import ca "../../../odin/configadmin"
import lw "../../../odin/localweb"

LABELS_MAX :: 8
LABEL_BYTES :: 192

// Capability labels held by value: label i ends at ends[i] in `bytes` and every
// unused byte is zero, so `==` compares the count, the order and each label.
Labels :: struct {
	bytes: [LABEL_BYTES]u8,
	ends:  [LABELS_MAX]u8,
	count: u8,
}

// What one response showed. A refusal shows only its status.
Shown :: struct {
	status, configured, bound, revision, server_revision: int,
	enabled, restart:                                     bool,
	capabilities:                                         Labels,
}

Runner :: struct {
	running, granted, stored_enabled, broken:                     bool,
	requested, bound, stored_port, revision, owner_reads: int,
	mounts:                                                       lw.Mounts,
	refused:                                                      string,
	shown:                                                        Shown,
	// Where one document is decoded. Nothing from it outlives the step.
	// lifetime: owned by whoever built the Runner, which it outlives.
	scratch:                                                      mem.Allocator,
}

fail :: proc(text: string, detail: string = "") -> ! {
	fmt.eprintln(text, detail)
	os.exit(1)
}

integer :: proc(value: json.Value, what: string) -> int {
	#partial switch v in value {
	case json.Object:
		digits, ok := v["#bigint"].(json.String)
		if ok {
			decoded, parsed := strconv.parse_int(digits)
			if parsed {return decoded}
		}
	case json.Integer:
		return int(v)
	}
	fail("DECODE integer", what)
}

number :: proc(obj: json.Object, key: string) -> int {
	return integer(obj[key], key)
}

text :: proc(obj: json.Object, key: string) -> string {
	v, ok := obj[key].(json.String)
	if !ok {fail("DECODE string", key)}
	return v
}

flag :: proc(obj: json.Object, key: string) -> bool {
	v, ok := obj[key].(json.Boolean)
	if !ok {fail("DECODE boolean", key)}
	return v
}

object :: proc(value: json.Value, what: string) -> json.Object {
	v, ok := value.(json.Object)
	if !ok {fail("DECODE object", what)}
	return v
}

// False when the value is not a list of strings or does not fit.
labels_of :: proc(value: json.Value) -> (labels: Labels, ok: bool) {
	list := value.(json.Array) or_return
	if len(list) > LABELS_MAX {return}
	used := 0
	for entry, i in list {
		label := entry.(json.String) or_return
		if len(label) > LABEL_BYTES - used {return}
		used += copy(labels.bytes[used:], label)
		labels.ends[i] = u8(used)
	}
	labels.count = u8(len(list))
	return labels, true
}

mounts_of :: proc(obj: json.Object) -> lw.Mounts {
	return {
		instance_writes = flag(obj, "writes"),
		editor = flag(obj, "editor"),
		editor_writable = flag(obj, "editorWrite"),
		workers = flag(obj, "workers"),
		workers_writable = flag(obj, "workersWrite"),
	}
}

refuse :: proc(run: ^Runner, why: string, status: int) {
	run.refused = why
	run.shown = {status = status}
}

// False when the document could not be decoded, refused scratch included. The
// result holds no reference into `scratch`.
decode_document :: proc(body: string, scratch: mem.Allocator) -> (shown: Shown, ok: bool) {
	value, err := json.parse_string(body, json.DEFAULT_SPECIFICATION, true, scratch)
	if err != .None {return}
	defer json.destroy_value(value, scratch)
	root := object(value, "document")
	server := object(root["server"], "server")
	labels := labels_of(root["capabilities"]) or_return
	shown = {
		status = 200,
		configured = number(server, "configuredPort"),
		bound = number(server, "boundPort"),
		revision = number(root, "revision"),
		server_revision = number(server, "revision"),
		enabled = flag(server, "isEnabled"),
		restart = flag(server, "restartRequired"),
		capabilities = labels,
	}
	return shown, true
}

// False when production encoded a document that could not be observed.
read_bootstrap :: proc(run: ^Runner, host_offset: int) -> (observed: bool) {
	if !run.running {
		refuse(run, "no_listener", 0)
		return true
	}
	token: [lw.TOKEN_BYTES]u8
	for &c in token {c = 'a'}
	authority: [32]u8
	host := [1]lw.Header{{"Host", fmt.bprintf(authority[:], "127.0.0.1:%d", run.bound + host_offset)}}
	scratch: [256]u8
	gate := lw.Gate{port = u16(run.bound), csrf = string(token[:]), peer_loopback = true}
	admitted, reject := lw.admit(gate, "GET", "/api/v1/bootstrap", host[:], 0, scratch[:])
	if reject != .None {
		status, _ := lw.reject_status(reject)
		refuse(run, "denied", status)
		return true
	}
	if admitted.action != .Bootstrap {fail("MISMATCH bootstrap route")}
	desired: Maybe(lw.Desired)
	if run.granted {
		run.owner_reads += 1
		if run.broken {
			refuse(run, "unavailable", 503)
			return true
		}
		desired = lw.desired_facts(u16(run.stored_port), ca.DEFAULT_PORT, run.stored_enabled, u64(run.revision))
	}
	view, decided := lw.bootstrap_decide({
		requested_port = u16(run.requested),
		bound_port = u16(run.bound),
		desired = desired,
		capabilities = lw.capabilities_of(run.mounts),
	})
	document: [lw.BOOTSTRAP_BUF]u8
	body, encoded := lw.bootstrap_body(document[:], string(token[:]), "default", view)
	if !decided || !encoded {
		refuse(run, "unavailable", 503)
		return true
	}
	run.refused, run.shown = "", {}
	run.shown, observed = decode_document(body, run.scratch)
	return
}

// False when the step's document could not be observed, which earns no comparison.
step :: proc(run: ^Runner, inp: json.Object) -> (observed: bool) {
	observed = true
	switch text(inp, "op") {
	case "launch":
		wanted := number(inp, "requested")
		run.running = true
		run.requested = wanted
		run.bound = number(inp, "assigned") if wanted == 0 else wanted
		run.granted = flag(inp, "granted")
		run.mounts = mounts_of(object(inp["mounts"], "mounts"))
		run.refused, run.shown = "", {}
	case "commit":
		run.refused, run.shown = "stale", {}
		if number(inp, "expected") == run.revision {
			run.stored_port = number(inp, "port")
			run.stored_enabled = flag(inp, "enabled")
			run.revision += 1
			run.refused = ""
		}
	case "damage":
		run.broken, run.refused, run.shown = true, "", {}
	case "repair":
		run.broken, run.refused, run.shown = false, "", {}
	case "read":
		observed = read_bootstrap(run, number(inp, "hostOffset"))
	case "stop":
		run.running, run.granted = false, false
		run.requested, run.bound = 0, 0
		run.mounts = {}
		run.refused, run.shown = "", {}
	case:
		fail("DECODE op")
	}
	return
}

check :: proc(same: bool, field, path: string, row: int) {
	if same {return}
	fmt.eprintfln("MISMATCH %s row %d field %s", path, row, field)
	os.exit(1)
}

compare :: proc(run: ^Runner, want: json.Object, path: string, row: int) -> (compared: bool) {
	shown := object(want["shown"], "shown")
	check(run.shown.status == number(shown, "status"), "status", path, row)
	check(run.shown.configured == number(shown, "configuredPort"), "configuredPort", path, row)
	check(run.shown.bound == number(shown, "boundPort"), "boundPort", path, row)
	check(run.shown.enabled == flag(shown, "isEnabled"), "isEnabled", path, row)
	check(run.shown.restart == flag(shown, "restartRequired"), "restartRequired", path, row)
	check(run.shown.revision == number(shown, "revision"), "revision", path, row)
	check(run.shown.server_revision == number(shown, "serverRevision"), "serverRevision", path, row)
	labels, listed := labels_of(shown["capabilities"])
	if !listed {fail("DECODE list", "capabilities")}
	check(run.shown.capabilities == labels, "capabilities", path, row)
	check(run.running == flag(want, "running"), "running", path, row)
	check(run.granted == flag(want, "granted"), "granted", path, row)
	check(run.requested == number(want, "requested"), "requested", path, row)
	check(run.bound == number(want, "bound"), "bound", path, row)
	check(run.mounts == mounts_of(object(want["mounts"], "mounts")), "mounts", path, row)
	check(run.stored_port == number(want, "storedPort"), "storedPort", path, row)
	check(run.stored_enabled == flag(want, "storedEnabled"), "storedEnabled", path, row)
	check(run.revision == number(want, "revision"), "ownerRevision", path, row)
	check(run.broken == flag(want, "broken"), "broken", path, row)
	check(run.owner_reads == number(want, "ownerReads"), "ownerReads", path, row)
	check(run.refused == text(want, "refused"), "refused", path, row)
	return true
}

// omitted is the one row the gate's control leaves uncompared, or -1.
replay :: proc(path: string, omitted: int) -> (complete: bool) {
	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil {fail("DECODE read", path)}
	defer delete(data)
	value, parse_err := json.parse(data, json.DEFAULT_SPECIFICATION, true)
	if parse_err != .None {fail("DECODE json", path)}
	defer json.destroy_value(value)
	states, ok := object(value, "trace")["states"].(json.Array)
	if !ok || len(states) < 2 {fail("DECODE states", path)}
	// The model starts with an adopted owner at revision 2.
	run := Runner{revision = 2, scratch = context.allocator}
	compared := 0
	for state, row in states {
		fields := object(state, "state")
		if row > 0 && !step(&run, object(fields["inp"], "inp")) {
			fail("MISMATCH document cannot be decoded", path)
		}
		if row != omitted && compare(&run, object(fields["s"], "s"), path, row) {compared += 1}
	}
	return compared == len(states)
}

// "requested,bound,granted,port,enabled,revision,mask=expected,..."
vector :: proc(row: string) -> (compared: bool) {
	input, _, expected := strings.partition(row, "=")
	parts := strings.split(input, ",", context.temp_allocator)
	if len(parts) != 7 {fail("DECODE vector", row)}
	values: [7]u64
	for part, i in parts {
		value, ok := strconv.parse_u64_maybe_prefixed(part)
		if !ok {fail("DECODE vector number", row)}
		values[i] = value
	}
	desired: Maybe(lw.Desired)
	if values[2] == 1 {desired = lw.Desired{u16(values[3]), values[4] == 1, values[5]}}
	view, ok := lw.bootstrap_decide({
		requested_port = u16(values[0]),
		bound_port = u16(values[1]),
		desired = desired,
		capabilities = transmute(lw.Capabilities)u8(values[6]),
	})
	got := "0"
	if ok {
		revision, present := view.revision.?
		if !present {revision = 0}
		got = fmt.tprintf(
			"1,%d,%d,%d,%d,%d,%d",
			view.configured_port,
			view.bound_port,
			1 if view.enabled else 0,
			revision,
			1 if view.restart_required else 0,
			transmute(u8)view.capabilities,
		)
	}
	if got != expected {fail("MISMATCH vector", row)}
	return true
}

// `omit-one` is the gate's control of the counting: it leaves one comparison
// out of the same inputs.
main :: proc() {
	args := os.args[1:]
	omit := len(args) > 0 && args[0] == "omit-one"
	if omit {args = args[1:]}
	if len(args) == 0 {fail("usage: bootstrap_replay [omit-one] TRACE... | [omit-one] vectors ROW...")}
	if args[0] == "vectors" {
		if len(args) < 2 {fail("no vectors")}
		checked := 0
		for row, i in args[1:] {
			if omit && i == 0 {continue}
			if vector(row) {checked += 1}
		}
		fmt.println("vectors", checked)
		return
	}
	replayed := 0
	for path, i in args {
		if replay(path, 1 if omit && i == 0 else -1) {replayed += 1}
	}
	fmt.println("replayed", replayed)
}
