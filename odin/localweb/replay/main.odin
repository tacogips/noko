package main

// ITF replay for odin/localweb/web.qnt. Every row decodes its inputs from
// `inp`, runs the public production decisions and compares every field of `s`.
// `vectors` mode runs the Lean #guard rows against the production comparisons.
// A success code is an abstract name of the route; an error code is the one
// production put in the reply body.
// A mismatch names the first differing field as `expected -> actual`. Success
// prints the number of traces or vectors that were compared completely.

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import lw ".."

SUCCESSOR :: 99
CODE_BYTES :: 64

Record :: struct {
	buf: [lw.RECORD_BUF]u8,
	n:   int,
}

Runner :: struct {
	phase:                       string,
	requested, port, generation: int,
	record, published:           Record,
	inventory:                   lw.Inventory,
	status:                      int,
	code:                        string,
	// lifetime: `code` may view these bytes, which live as long as the Runner.
	code_buf:                    [CODE_BYTES]u8,
}

fail :: proc(text: string, detail: string = "") -> ! {
	fmt.eprintln(text, detail)
	os.exit(1)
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

object :: proc(value: json.Value, what: string) -> json.Object {
	v, ok := value.(json.Object)
	if !ok {fail("DECODE object", what)}
	return v
}

token :: proc(generation: int, out: ^[lw.TOKEN_BYTES]u8) -> string {
	digits := "0123456789abcdef"
	for &c in out {c = digits[generation % 16]}
	return string(out[:])
}

bytes_of :: proc(r: ^Record) -> []u8 {
	return r.buf[:r.n]
}

make_record :: proc(r: ^Record, pid, port, generation: int) {
	live: [lw.TOKEN_BYTES]u8
	r.n = len(lw.render_record(r.buf[:], pid, u16(port), token(generation, &live)))
}

// The error code of a refused reply, flat {"error":CODE} or nested
// {"error":{"code":CODE}}, copied into `out`. False when the body has neither,
// does not fit or could not be decoded.
error_code :: proc(body: string, out: []u8, scratch: mem.Allocator) -> (code: string, ok: bool) {
	value, err := json.parse_string(body, json.DEFAULT_SPECIFICATION, true, scratch)
	if err != .None {return}
	defer json.destroy_value(value, scratch)
	root := value.(json.Object) or_return
	found: json.String
	#partial switch v in root["error"] {
	case json.String: found = v
	case json.Object: found = v["code"].(json.String) or_return
	case: return
	}
	if len(found) > len(out) {return}
	n := copy(out, found)
	return string(out[:n]), true
}

// Each buffer holds its prefix and any signed int.
Authority :: struct {
	host:     [32]u8,
	origin:   [40]u8,
	supplied: [lw.TOKEN_BYTES]u8,
}

host_header :: proc(a: ^Authority, port: int) -> lw.Header {
	return {"Host", fmt.bprintf(a.host[:], "127.0.0.1:%d", port)}
}

// A negative `presented` omits the write admission headers. Navigation adds
// the model's canonical Fetch Metadata tuple. The returned strings may view
// `a`, which outlives admission and selection.
request_headers :: proc(a: ^Authority, port, presented: int, navigation: bool) -> (headers: [7]lw.Header, count: int) {
	headers[0] = host_header(a, port)
	count = 1
	if presented >= 0 {
		headers[1] = {"Origin", fmt.bprintf(a.origin[:], "http://127.0.0.1:%d", port)}
		headers[2] = {"X-Noko-CSRF", token(presented, &a.supplied)}
		headers[3] = {"Content-Type", "application/json"}
		count = 4
	}
	if navigation {
		headers[count] = {"Sec-Fetch-Mode", "navigate"}
		headers[count + 1] = {"Sec-Fetch-Dest", "document"}
		headers[count + 2] = {"Sec-Fetch-Site", "none"}
		count += 3
	}
	return
}

request :: proc(run: ^Runner, inp: json.Object) {
	live: [lw.TOKEN_BYTES]u8
	// lifetime: the header strings view `authority` through document selection.
	authority: Authority
	headers, count := request_headers(&authority, integer(inp, "hostPort"), integer(inp, "token"), flag(inp, "navigation"))
	gate := lw.Gate{port = u16(run.port), csrf = token(run.generation, &live), peer_loopback = true}
	method, path := text(inp, "method"), text(inp, "path")
	mounted := flag(inp, "mounted")
	scratch: [256]u8
	admitted, reject := lw.admit(gate, method, path, headers[:count], u64(integer(inp, "announced")), scratch[:])
	if reject != .None {
		run.status, run.code = lw.reject_status(reject)
		return
	}
	if lw.select_document(gate, admitted, method, path, headers[:count], mounted) {
		run.status, run.code = 200, "console_html"
		return
	}
	reply := lw.reply_for(admitted.action, run.inventory)
	run.status = reply.status
	if reply.status != 200 {
		// An unreadable body leaves the code empty, which no expected row has.
		run.code, _ = error_code(reply.body, run.code_buf[:], context.allocator)
		return
	}
	#partial switch admitted.action {
	case .Health: run.code = "health"
	case .Overview: run.code = "empty"
	case .Bootstrap: run.code = "bootstrap"
	}
}

step :: proc(run: ^Runner, inp: json.Object) {
	run.status, run.code = 0, ""
	switch text(inp, "op") {
	case "bind":
		ok := flag(inp, "ok")
		wanted := integer(inp, "requested")
		run.requested = wanted
		run.phase = "bound" if ok else "stopped"
		run.port = 0
		if ok {run.port = integer(inp, "assigned") if wanted == 0 else wanted}
		if !ok {run.code = "bind_failed"}
	case "publish":
		if flag(inp, "ok") {
			make_record(&run.published, 1000, run.port, run.generation)
			run.record = run.published
			run.phase = "published"
		} else {
			run.phase, run.port, run.code = "stopped", 0, "publish_failed"
		}
	case "request":
		request(run, inp)
	case "stream":
		path, method := text(inp, "path"), text(inp, "method")
		port := integer(inp, "hostPort")
		// The original auth stream leaves method and Host at noInput defaults.
		// Reconstruct its admitted POST at the current port.
		if path == "/api/v1/auth/status" {method, port = "POST", run.port}
		scratch: [256]u8
		// lifetime: the header string views `authority` until `admit` has returned.
		authority: Authority
		host := [1]lw.Header{host_header(&authority, port)}
		admitted, reject := lw.admit(lw.Gate{port = u16(run.port), peer_loopback = true}, method, path, host[:], 0, scratch[:])
		if reject != .None {fail("DECODE stream admission")}
		if !lw.append_fits(u64(integer(inp, "accumulated")), u64(integer(inp, "announced")), admitted.cap) {
			run.status, run.code = lw.reject_status(.Body_Too_Large)
		}
	case "expire":
		if lw.read_expired(i64(integer(inp, "elapsed"))) {run.status, run.code = 408, "read_timeout"}
	case "inventory":
		switch text(inp, "inventory") {
		case "empty": run.inventory = .Proven_Empty
		case "present": run.inventory = .Present
		case "unreadable": run.inventory = .Unreadable
		case: fail("DECODE inventory")
		}
	case "probe":
		if run.record.n == 0 {
			run.code = "no_state"
			return
		}
		port, ok := lw.parse_record(bytes_of(&run.record))
		same := string(bytes_of(&run.record)) == string(bytes_of(&run.published))
		if ok && int(port) == run.port && run.phase == "published" && same {
			run.status, run.code = 200, "health"
		} else {
			run.code = "refused"
		}
	case "replace":
		make_record(&run.record, 2000, run.port + 1, run.generation)
		run.phase = "replaced"
	case "stop":
		if lw.cleanup_decision(run.record.n > 0, true, bytes_of(&run.record), bytes_of(&run.published)) == .Remove {
			run.record.n = 0
		}
		run.phase = "stopping"
	case "exit":
		run.phase, run.port = "stopped", 0
		run.generation += 1
	case:
		fail("DECODE op")
	}
}

agree :: proc(field: string, want, got: $T, path: string, row: int) {
	if want == got {return}
	fmt.eprintfln("MISMATCH %s row %d field %s %v -> %v", path, row, field, want, got)
	os.exit(1)
}

compare :: proc(run: ^Runner, want: json.Object, path: string, row: int) -> (compared: bool) {
	observed_record := 0
	if run.record.n > 0 {
		mine := string(bytes_of(&run.record)) == string(bytes_of(&run.published))
		observed_record = run.generation if mine else SUCCESSOR
	}
	inventory := "empty"
	switch run.inventory {
	case .Proven_Empty:
	case .Present: inventory = "present"
	case .Unreadable: inventory = "unreadable"
	}
	agree("phase", text(want, "phase"), run.phase, path, row)
	agree("requested", integer(want, "requested"), run.requested, path, row)
	agree("port", integer(want, "port"), run.port, path, row)
	agree("generation", integer(want, "generation"), run.generation, path, row)
	agree("record", integer(want, "record"), observed_record, path, row)
	agree("inventory", text(want, "inventory"), inventory, path, row)
	agree("profile", text(want, "profile"), "default", path, row)
	agree("status", integer(want, "status"), run.status, path, row)
	agree("code", text(want, "code"), run.code, path, row)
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
	run := Runner{phase = "stopped", generation = 1}
	compared := 0
	for state, row in states {
		fields := object(state, "state")
		if row > 0 {step(&run, object(fields["inp"], "inp"))}
		if row != omitted && compare(&run, object(fields["s"], "s"), path, row) {compared += 1}
	}
	return compared == len(states)
}

vector :: proc(row: string) -> (compared: bool) {
	parts := strings.split(row, ",")
	defer delete(parts)
	if len(parts) != 5 {fail("DECODE vector", row)}
	numbers: [3]u64
	for i in 0 ..< 3 {
		value, ok := strconv.parse_u64_maybe_prefixed(parts[i + 1])
		if !ok {fail("DECODE vector number", row)}
		numbers[i] = value
	}
	got := false
	switch parts[0] {
	case "sizeAdmit": got = lw.size_admit(numbers[0], numbers[1], numbers[2])
	case "appendFits": got = lw.append_fits(numbers[0], numbers[1], numbers[2])
	case: fail("DECODE vector name", row)
	}
	if got != (parts[4] == "true") {fail("MISMATCH vector", row)}
	return true
}

// `omit-one` is the gate's control of the counting: it leaves one comparison
// out of the same inputs.
main :: proc() {
	args := os.args[1:]
	omit := len(args) > 0 && args[0] == "omit-one"
	if omit {args = args[1:]}
	if len(args) == 0 {fail("usage: replay [omit-one] TRACE... | [omit-one] vectors ROW...")}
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
