package main

// ITF replay for odin/webreads/reads.qnt through the public decisions. Every row
// decodes its inputs from `inp` and compares every field of `s`. `vectors` mode
// runs the Lean #guard rows against the production comparison.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "../../../odin/envlive"
import wr "../../../odin/webreads"

Slot :: struct {
	phase:      string,
	op:         wr.Operands,
	syntax:     wr.Syntax,
	profile_ok: bool,
	body:       u64,
	reads:      int,
	status:     int,
	code:       string,
	keys:       string,
}

World :: struct {
	configured: bool,
	row:        string,
	slots:      [2]Slot,
	grant:      wr.Grant,
}

fail :: proc(text: string, detail: string = "") -> ! {
	fmt.eprintln(text, detail)
	os.exit(1)
}

object :: proc(value: json.Value, what: string) -> json.Object {
	v, ok := value.(json.Object)
	if !ok {fail("DECODE object", what)}
	return v
}

integer :: proc(obj: json.Object, key: string) -> int {
	#partial switch v in obj[key] {
	case json.Object:
		digits, ok := v["#bigint"].(json.String)
		if ok {
			value, parsed := strconv.parse_int(digits)
			if parsed {return value}
		}
	case json.Integer:
		return int(v)
	}
	fail("DECODE integer", key)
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

identifier :: proc(s: string) -> wr.Id {
	id, ok := wr.id_make(s)
	if !ok {fail("DECODE identifier", s)}
	return id
}

pin_of :: proc(identity: string) -> wr.Row_Pin {
	revision: u64 = 1
	if identity == "alpha" {revision = 3}
	if identity == "beta" {revision = 5}
	return {revision = revision, workflow = identifier("report")}
}

launch :: proc(w: ^World, configured: bool) {
	w.configured = configured
	w.grant = {}
	if !configured {return}
	w.grant.instances = true
	ok := wr.grant_add_source(&w.grant, {workflow = identifier("report"), nodes = 1, steps = 1})
	ok = ok && wr.grant_add_run(&w.grant, {number = 7, identity = identifier("alpha"), session_revision = 2, status = .Succeeded, pin = pin_of("alpha")})
	ok = ok && wr.grant_add_run(&w.grant, {number = 9, identity = identifier("beta"), session_revision = 2, pin = pin_of("beta")})
	if !ok {fail("MISMATCH grant")}
}

code_name :: proc(code: wr.Code) -> string {
	switch code {
	case .Ok: return "ok"
	case .Invalid_Request: return "invalid_request"
	case .Conflict: return "profile_or_instance_conflict"
	case .Source_Missing: return "workflow_source_not_found"
	case .Instance_Missing: return "instance_not_found"
	case .Session_Missing: return "session_not_found"
	case .Unavailable: return "unavailable"
	}
	return "?"
}

route_name :: proc(route: wr.Route) -> string {
	switch route {
	case .None: return "none"
	case .Sources: return "sources"
	case .Definition: return "definition"
	case .Executions: return "executions"
	case .Execution_Detail: return "detail"
	case .Global_Detail: return "global"
	case .Environment: return "environment"
	}
	return "?"
}

syntax_name :: proc(syntax: wr.Syntax) -> string {
	switch syntax {
	case .Other: return "other"
	case .Read: return "read"
	case .Invalid: return "invalid"
	}
	return "?"
}

// The projected record keys of a successful answer.
keys_of :: proc(w: ^World, slot: ^Slot, a: ^wr.Answer) -> string {
	if a.code != .Ok {return ""}
	parts: [dynamic]string
	switch slot.op.route {
	case .None:
	case .Sources:
		for i in 0 ..< w.grant.source_count {append(&parts, wr.id_string(&w.grant.sources[i].workflow))}
	case .Definition:
		append(&parts, wr.id_string(&w.grant.sources[a.source].workflow))
	case .Executions, .Execution_Detail, .Global_Detail:
		for i in 0 ..< a.run_count {append(&parts, fmt.aprintf("%d", w.grant.runs[a.runs[i]].number))}
	case .Environment:
		for i in 0 ..< int(a.names.count) {append(&parts, envlive.name_string(&a.names.items[i]))}
	}
	joined := strings.join(parts[:], ",")
	return joined
}

settle :: proc(w: ^World, slot: ^Slot, seen: ^wr.Observed) {
	a := wr.answer(&w.grant, &slot.op, seen)
	buf: [wr.BODY_MAX]u8
	_, status := wr.encode(&w.grant, "default", &slot.op, &a, buf[:])
	slot.phase = "replied"
	slot.status, slot.code = status, code_name(a.code)
	slot.keys = keys_of(w, slot, &a)
}

refuse :: proc(slot: ^Slot, code: wr.Code) {
	slot.phase = "replied"
	slot.status, slot.code = wr.code_status(code), code_name(code)
}

finish :: proc(w: ^World, slot: ^Slot) {
	switch wr.gate(slot.syntax, slot.profile_ok, slot.body) {
	case .Pass:
		slot.phase, slot.status, slot.code = "replied", 404, "unknown"
	case .Invalid:
		refuse(slot, .Invalid_Request)
	case .Conflict:
		refuse(slot, .Conflict)
	case .Proceed:
		if _, read := wr.need(&w.grant, &slot.op); read {
			slot.phase = "lookup"
			return
		}
		seen: wr.Observed
		settle(w, slot, &seen)
	}
}

lookup :: proc(w: ^World, slot: ^Slot) {
	identity, read := wr.need(&w.grant, &slot.op)
	if !read {fail("MISMATCH lookup without a need")}
	slot.reads += 1
	name := wr.id_string(&identity)
	seen := wr.Observed{state = .Found, row = pin_of(name)}
	switch w.row {
	case "same":
	case "changed": seen.row.revision += 1
	case "removed": seen.state = .Missing
	case "failed": seen.state = .Failed
	case: fail("DECODE row", w.row)
	}
	if seen.state == .Found && name == "nope" {seen.state = .Missing}
	if seen.state == .Found && slot.op.route == .Environment && name == "alpha" {
		envlive.names_add(&seen.names, "A")
		envlive.names_add(&seen.names, "B")
	}
	settle(w, slot, &seen)
}

idle :: proc() -> Slot {
	return {phase = "idle", profile_ok = true}
}

step :: proc(w: ^World, inp: json.Object) {
	op := text(inp, "op")
	switch op {
	case "grant":
		launch(w, flag(inp, "configured"))
		return
	case "change":
		w.row = strings.clone(text(inp, "row"))
		return
	}
	slot := &w.slots[0 if text(inp, "slot") == "a" else 1]
	switch op {
	case "admit":
		slot^ = idle()
		slot.phase = "pending"
		scratch: [1024]u8
		slot.op, slot.syntax = wr.recognize(text(inp, "method"), text(inp, "target"), scratch[:])
		profile := text(inp, "profile")
		slot.profile_ok = profile == "" || profile == "default"
		slot.body = u64(integer(inp, "bytes"))
	case "fragment":
		slot.body += u64(integer(inp, "bytes"))
	case "finish":
		finish(w, slot)
	case "lookup":
		lookup(w, slot)
	case "deliver", "disconnect":
		slot^ = idle()
	case:
		fail("DECODE op", op)
	}
}

compare_slot :: proc(slot: ^Slot, want: json.Object, path: string, row: int) {
	same :=
		slot.phase == text(want, "phase") &&
		route_name(slot.op.route) == text(want, "route") &&
		wr.id_string(&slot.op.first) == text(want, "first") &&
		wr.id_string(&slot.op.session) == text(want, "second") &&
		syntax_name(slot.syntax) == text(want, "syntax") &&
		slot.profile_ok == flag(want, "profileOk") &&
		int(slot.body) == integer(want, "body") &&
		slot.reads == integer(want, "reads") &&
		slot.status == integer(want, "status") &&
		slot.code == text(want, "code") &&
		slot.keys == text(want, "shown")
	if !same {
		fmt.eprintfln("MISMATCH %s row %d: phase=%s route=%s reads=%d status=%d code=%s keys=%s", path, row, slot.phase, route_name(slot.op.route), slot.reads, slot.status, slot.code, slot.keys)
		os.exit(1)
	}
}

replay :: proc(path: string) {
	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil {fail("DECODE read", path)}
	value, parse_err := json.parse(data, json.DEFAULT_SPECIFICATION, true)
	if parse_err != .None {fail("DECODE json", path)}
	states, ok := object(value, "trace")["states"].(json.Array)
	if !ok || len(states) < 2 {fail("DECODE states", path)}
	w: World
	w.row = "same"
	w.slots = {idle(), idle()}
	launch(&w, true)
	for state, row in states {
		fields := object(state, "state")
		if row > 0 {step(&w, object(fields["inp"], "inp"))}
		want := object(fields["s"], "s")
		if w.configured != flag(want, "configured") || w.row != text(want, "row") {
			fail("MISMATCH world", path)
		}
		compare_slot(&w.slots[0], object(want["a"], "a"), path, row)
		compare_slot(&w.slots[1], object(want["b"], "b"), path, row)
	}
}

vector :: proc(row: string) {
	parts := strings.split(row, ",")
	if len(parts) != 5 {fail("DECODE vector", row)}
	numbers: [4]u64
	for i in 0 ..< 4 {
		value, ok := strconv.parse_u64_maybe_prefixed(parts[i])
		if !ok {fail("DECODE vector number", row)}
		numbers[i] = value
	}
	if wr.fits(numbers[0], numbers[1], numbers[2], numbers[3]) != (parts[4] == "true") {
		fail("MISMATCH vector", row)
	}
}

// Allocations live until exit: this is a one-shot process.
main :: proc() {
	if len(os.args) < 2 {fail("usage: replay TRACE... | replay vectors ROW...")}
	if os.args[1] == "vectors" {
		if len(os.args) < 3 {fail("no vectors")}
		for row in os.args[2:] {vector(row)}
		fmt.println("vectors", len(os.args) - 2)
		return
	}
	for path in os.args[1:] {replay(path)}
	fmt.println("replayed", len(os.args) - 1)
}
