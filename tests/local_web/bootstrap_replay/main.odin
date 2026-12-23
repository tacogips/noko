package main

// External ITF replay for odin/localweb/bootstrap.qnt. Every row decodes its
// inputs from `inp`, runs the public production admission, decision and encoder
// and compares every field of `s`. Actual values never come from `s`.
// `vectors` mode runs the Lean #guard rows against the production decision.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import ca "../../../odin/configadmin"
import lw "../../../odin/localweb"

// What one response showed. A refusal shows only its status.
Shown :: struct {
	status, configured, bound, revision, server_revision: int,
	enabled, restart:                                     bool,
	capabilities:                                         string, // joined labels
}

Runner :: struct {
	running, granted, stored_enabled, broken:                     bool,
	requested, bound, stored_port, revision, owner_reads: int,
	mounts:                                                       lw.Mounts,
	refused:                                                      string,
	shown:                                                        Shown,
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

joined :: proc(value: json.Value) -> string {
	list, ok := value.(json.Array)
	if !ok {fail("DECODE list", "capabilities")}
	parts := make([dynamic]string, context.temp_allocator)
	for entry in list {
		label, is_string := entry.(json.String)
		if !is_string {fail("DECODE label")}
		append(&parts, label)
	}
	return strings.join(parts[:], ",", context.temp_allocator)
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

decode_document :: proc(body: string) -> Shown {
	value, err := json.parse_string(body, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if err != .None {fail("MISMATCH document is not JSON", body)}
	root := object(value, "document")
	server := object(root["server"], "server")
	return {
		status = 200,
		configured = number(server, "configuredPort"),
		bound = number(server, "boundPort"),
		revision = number(root, "revision"),
		server_revision = number(server, "revision"),
		enabled = flag(server, "isEnabled"),
		restart = flag(server, "restartRequired"),
		capabilities = strings.clone(joined(root["capabilities"])),
	}
}

read_bootstrap :: proc(run: ^Runner, host_offset: int) {
	if !run.running {
		refuse(run, "no_listener", 0)
		return
	}
	token: [lw.TOKEN_BYTES]u8
	for &c in token {c = 'a'}
	host := [1]lw.Header{{"Host", fmt.tprintf("127.0.0.1:%d", run.bound + host_offset)}}
	scratch: [256]u8
	gate := lw.Gate{port = u16(run.bound), csrf = string(token[:]), peer_loopback = true}
	admitted, reject := lw.admit(gate, "GET", "/api/v1/bootstrap", host[:], 0, scratch[:])
	if reject != .None {
		status, _ := lw.reject_status(reject)
		refuse(run, "denied", status)
		return
	}
	if admitted.action != .Bootstrap {fail("MISMATCH bootstrap route")}
	desired: Maybe(lw.Desired)
	if run.granted {
		run.owner_reads += 1
		if run.broken {
			refuse(run, "unavailable", 503)
			return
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
		return
	}
	run.refused = ""
	run.shown = decode_document(body)
}

step :: proc(run: ^Runner, inp: json.Object) {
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
		read_bootstrap(run, number(inp, "hostOffset"))
	case "stop":
		run.running, run.granted = false, false
		run.requested, run.bound = 0, 0
		run.mounts = {}
		run.refused, run.shown = "", {}
	case:
		fail("DECODE op")
	}
}

check :: proc(same: bool, field, path: string, row: int) {
	if same {return}
	fmt.eprintfln("MISMATCH %s row %d field %s", path, row, field)
	os.exit(1)
}

compare :: proc(run: ^Runner, want: json.Object, path: string, row: int) {
	shown := object(want["shown"], "shown")
	check(run.shown.status == number(shown, "status"), "status", path, row)
	check(run.shown.configured == number(shown, "configuredPort"), "configuredPort", path, row)
	check(run.shown.bound == number(shown, "boundPort"), "boundPort", path, row)
	check(run.shown.enabled == flag(shown, "isEnabled"), "isEnabled", path, row)
	check(run.shown.restart == flag(shown, "restartRequired"), "restartRequired", path, row)
	check(run.shown.revision == number(shown, "revision"), "revision", path, row)
	check(run.shown.server_revision == number(shown, "serverRevision"), "serverRevision", path, row)
	check(run.shown.capabilities == joined(shown["capabilities"]), "capabilities", path, row)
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
}

replay :: proc(path: string) {
	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil {fail("DECODE read", path)}
	defer delete(data)
	value, parse_err := json.parse(data, json.DEFAULT_SPECIFICATION, true)
	if parse_err != .None {fail("DECODE json", path)}
	defer json.destroy_value(value)
	states, ok := object(value, "trace")["states"].(json.Array)
	if !ok || len(states) < 2 {fail("DECODE states", path)}
	// The model starts with an adopted owner at revision 2.
	run := Runner{revision = 2}
	for state, row in states {
		fields := object(state, "state")
		if row > 0 {step(&run, object(fields["inp"], "inp"))}
		compare(&run, object(fields["s"], "s"), path, row)
	}
}

// "requested,bound,granted,port,enabled,revision,mask=expected,..."
vector :: proc(row: string) {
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
}

main :: proc() {
	if len(os.args) < 2 {fail("usage: bootstrap_replay TRACE... | bootstrap_replay vectors ROW...")}
	if os.args[1] == "vectors" {
		if len(os.args) < 3 {fail("no vectors")}
		for row in os.args[2:] {vector(row)}
		fmt.println("vectors", len(os.args) - 2)
		return
	}
	for path in os.args[1:] {replay(path)}
	fmt.println("replayed", len(os.args) - 1)
}
