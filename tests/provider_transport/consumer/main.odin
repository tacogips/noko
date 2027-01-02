package main

// Production decision replay consumer for tests/provider_transport/Session.qnt.
//
// Reads one JSON request per line on stdin, drives the production decisions of
// odin/providertransport through its compile-time guarded trace adapter and
// writes one JSON observation per line on stdout. Build with
// -define:PROVIDER_TRANSPORT_TRACE=true. See README.md for the contract.
//
// The driver never reads the model's expected result or state. A request is the
// operation name and its input record. Everything reported is read back from
// production (Result, Facts, the session clocks, the probes, descriptors and
// the allocator) or accumulated here from the inputs alone: resolver records,
// cancel and revoke signals, ownership counts, clock ticks and callback
// effects. Nothing in a reply is derived from an expected value.

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:time"
import http "../../../vendor/odin-http-client/odin/http"
import pt "../../../odin/providertransport"

// The adapter exists only under the trace define, so the whole program does. A
// build without it is a stub that says so, and the package still type checks.
TRACED :: #config(PROVIDER_TRANSPORT_TRACE, false)

when TRACED {

TICK_NS :: i64(1_000_000_000)
MAX_LINE :: 1 << 16
READ_CHUNK :: 4096
PUBLIC_PORT :: u16(443)
HEAD_CAP_TICKS :: i64(60)
IDLE_CAP_TICKS :: i64(60)
DEFAULT_CONNECT_TICKS :: i64(10)
DEFAULT_REQUEST_TICKS :: i64(60)
GEMINI_MODEL :: "synthetic-segment"
EXIT_PROTOCOL :: 2

// Destination id r uses Destination(r). Session.qnt uses rows 0 through 5.
Row :: struct {
	host:   string,
	origin: string,
}

ROWS := [?]Row{
	{},
	{"api.openai.com", "/v1/responses"},
	{"api.anthropic.com", "/v1/messages"},
	{"generativelanguage.googleapis.com", "/v1beta/models/" + GEMINI_MODEL + ":streamGenerateContent?alt=sse"},
	{"openrouter.ai", "/api/v1/chat/completions"},
	{"api.cursor.com", "/v0/agents"},
	{"openrouter.ai", "/api/alpha/decisions"},
	{"openrouter.ai", "/api/alpha/extractions"},
	{"api.typesafe.ai", "/v1/systemone"},
}

// Address ids of Session.vectors.md and whether the model calls them public.
ID_COUNT :: 8
ID_PUBLIC := [ID_COUNT]bool{true, true, true, false, false, false, false, false}
ids: [ID_COUNT]pt.Addr

addr4 :: proc(a, b, c, d: u8) -> pt.Addr {
	r := pt.Addr{family = .V4}
	r.b[0], r.b[1], r.b[2], r.b[3] = a, b, c, d
	return r
}

addr6 :: proc(head: []u8, tail: u8) -> pt.Addr {
	r := pt.Addr{family = .V6}
	copy(r.b[:], head)
	r.b[15] = tail
	return r
}

init_ids :: proc() {
	ids[0] = addr4(8, 8, 8, 8)
	ids[1] = addr4(1, 1, 1, 1)
	ids[2] = addr6([]u8{0x26, 0x06, 0x47, 0x00, 0x47, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0x11}, 0x11) // 2606:4700:4700::1111
	ids[3] = addr4(10, 0, 0, 1)
	ids[4] = addr4(127, 0, 0, 1)
	ids[5] = addr6([]u8{0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 8, 8, 8}, 8) // ::ffff:8.8.8.8
	ids[6] = addr4(169, 254, 169, 254)
	ids[7] = addr6([]u8{0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}, 1) // 2001:db8::1
}

// The vector table and the production prefix table must agree before any replay.
ids_agree :: proc() -> bool {
	for i in 0 ..< ID_COUNT {
		if pt.addr_public(ids[i]) != ID_PUBLIC[i] { return false }
	}
	return true
}

id_of :: proc(a: pt.Addr) -> int {
	for i in 0 ..< ID_COUNT {
		if pt.addr_equal(a, ids[i], PUBLIC_PORT, PUBLIC_PORT) { return i + 1 }
	}
	return 0
}

Last_Write :: struct {
	now, end: i64,
	dest:     int,
	pin:      int,
	peer:     int,
}

Driver :: struct {
	t:                 pt.Trace,
	opened:            bool,
	tracking:          mem.Tracking_Allocator,
	seq:               int,
	dest:              int,
	acc:               [2][dynamic]pt.Addr, // per family, delivered only on the last record or an error
	late:              int,
	bytes:             i64,
	rx:                i64,
	head_seen:         bool,
	handed_phase:      bool,
	body_phase:        bool, // the client entered the body phase through set_deadline
	peer_id:           int,
	stalled:           bool,
	dial_limit:        i64,
	limit_split:       bool,
	last_write:        Last_Write,
	writes_at_fault:   i64,
	writes_at_release: i64,
	released_frees:    int,
}

// Format strings below write `<` and `>` for the JSON braces so that no brace
// depends on fmt escaping. `braces` turns them into the real characters.
braces :: proc(s: string) -> string {
	a, _ := strings.replace_all(s, "<", "{", context.temp_allocator)
	b, _ := strings.replace_all(a, ">", "}", context.temp_allocator)
	return b
}

fail :: proc(msg: string) -> ! {
	fmt.println(braces(fmt.tprintf(`<"error":"%s">`, msg)))
	os.exit(EXIT_PROTOCOL)
}

// ----------------------------------------------------------------- inputs

get_int :: proc(o: json.Object, key: string, def: i64) -> i64 {
	v, ok := o[key]
	if !ok { return def }
	#partial switch x in v {
	case json.Integer: return i64(x)
	case json.Float:   return i64(x)
	}
	fail("field is not an integer")
}

get_bool :: proc(o: json.Object, key: string, def: bool) -> bool {
	v, ok := o[key]
	if !ok { return def }
	if b, is_b := v.(json.Boolean); is_b { return bool(b) }
	fail("field is not a boolean")
}

get_str :: proc(o: json.Object, key: string, def: string) -> string {
	v, ok := o[key]
	if !ok { return def }
	if s, is_s := v.(json.String); is_s { return string(s) }
	fail("field is not a string")
}

get_ids :: proc(o: json.Object, key: string) -> []int {
	v, ok := o[key]
	if !ok { return nil }
	arr, is_arr := v.(json.Array)
	if !is_arr { fail("field is not an array") }
	out := make([]int, len(arr), context.temp_allocator)
	for e, i in arr {
		n, is_n := e.(json.Integer)
		if !is_n || n < 1 || n > ID_COUNT { fail("unknown address id") }
		out[i] = int(n)
	}
	return out
}

// ----------------------------------------------------------------- targets

concat :: proc(parts: ..string) -> string {
	return strings.concatenate(parts, context.temp_allocator)
}

// Each shape is a separate real target. Only "exact" may pass target_check.
// Row 0 is the empty row of the table: a real target with empty host and origin
// that target_check must deny for every destination, and for .None above all.
make_target :: proc(row: int, shape: string) -> (t: http.Target, ok: bool) {
	if row < 0 || row >= len(ROWS) { return {}, false }
	r := ROWS[row]
	t = http.Target{tls = true, kind = .Dns, port = 443, host = r.host, authority = r.host, origin = r.origin}
	switch shape {
	case "exact":
	case "explicit_port":   t.authority = concat(r.host, ":443")
	case "case":
		t.host = strings.to_upper(r.host, context.temp_allocator)
		t.authority = t.host
	case "trailing_dot":
		t.host = concat(r.host, ".")
		t.authority = t.host
	case "userinfo":        t.authority = concat("u@", r.host)
	case "empty_userinfo":  t.authority = concat("@", r.host)
	case "alias":
		other := ROWS[row % 5 + 1]
		t.host = other.host
		t.authority = other.host
	case "literal":
		t.kind = .Ip4
		t.ip4 = {8, 8, 8, 8}
		t.host = "8.8.8.8"
		t.authority = t.host
	case "nul":
		t.host = concat(r.host, "\x00")
		t.authority = t.host
	case "port_8443":
		t.port = 8443
		t.authority = concat(r.host, ":8443")
	case "plain":           t.tls = false
	case "loopback":        t.loopback = true
	case "origin_query":    t.origin = concat(r.origin, "?x=1")
	case "origin_slash":    t.origin = concat(r.origin, "/")
	case "origin_other":    t.origin = "/other"
	case:
		return {}, false
	}
	return t, true
}

ticks :: proc(n: i64) -> time.Duration {
	return time.Duration(n * TICK_NS)
}

// A tick limit of zero stands for the client default. Negative stays negative.
dial_limits :: proc(limit: i64) -> http.Limits {
	l := http.default_limits()
	l.connect = ticks(limit if limit != 0 else DEFAULT_CONNECT_TICKS)
	l.request = ticks(DEFAULT_REQUEST_TICKS)
	l.idle = ticks(IDLE_CAP_TICKS)
	return l
}

head_limits :: proc(limit: i64) -> http.Limits {
	l := http.default_limits()
	l.connect = ticks(DEFAULT_CONNECT_TICKS)
	l.request = ticks(limit if limit != 0 else DEFAULT_REQUEST_TICKS)
	l.idle = ticks(IDLE_CAP_TICKS)
	return l
}

min_i64 :: proc(a, b: i64) -> i64 {
	return a if a < b else b
}

max_i64 :: proc(a, b: i64) -> i64 {
	return a if a > b else b
}

// ----------------------------------------------------------------- steps

dest_of :: proc(n: i64) -> pt.Destination {
	if n < 0 || n >= len(ROWS) { fail("destination out of range") }
	return pt.Destination(n)
}

// Delivers the accumulated records of a family as one native callback.
deliver :: proc(d: ^Driver, fam: int, recs: []int, n: i64, last, err: bool) -> pt.Trace_Out {
	idx := 0 if fam == 4 else 1
	if fam != 4 && fam != 6 { fail("family must be 4 or 6") }
	if n < 0 || n > 1 << 12 { fail("record count out of range") }
	if n > 0 && len(recs) == 0 { fail("records without ids") }
	if !pt.trace_family_live(&d.t, fam) {
		d.late += 1
		return pt.Trace_Out{res = "Ignored"}
	}
	for k in 0 ..< int(n) {
		append(&d.acc[idx], ids[recs[k % len(recs)] - 1])
	}
	if last || err {
		pt.trace_deliver(&d.t, fam, d.acc[idx][:], err)
		clear(&d.acc[idx])
	}
	return pt.Trace_Out{res = "Ok"}
}

// The pinned client's absolute end for the active guard, from the inputs and
// the session clocks that production reports. Not a production decision.
client_end :: proc(d: ^Driver, deadline, now: i64) -> i64 {
	o := pt.trace_obs(&d.t)
	head_end := min_i64(o.start / TICK_NS + HEAD_CAP_TICKS, o.turn_end / TICK_NS)
	idle := min_i64(now + IDLE_CAP_TICKS, o.turn_end / TICK_NS)
	return min_i64(deadline, max_i64(head_end, idle))
}

run_op :: proc(d: ^Driver, op: string, inp: json.Object) -> pt.Trace_Out {
	now := get_int(inp, "now", 0)
	if op == "init" {
		if d.opened { fail("init twice") }
		dest := get_int(inp, "dest", 0)
		turn := get_int(inp, "deadline", 0)
		if turn <= 0 { fail("turn end must be positive") }
		d.dest = int(dest_of(dest))
		st := pt.trace_open(&d.t, dest_of(dest), GEMINI_MODEL, turn, mem.tracking_allocator(&d.tracking))
		d.opened = true
		return pt.Trace_Out{res = "Ok" if st == .Ok else fmt.tprintf("%v", st)}
	}
	if !d.opened { fail("operation before init") }
	switch op {
	case "signal_cancel":
		pt.trace_signal(&d.t, true)
		return pt.Trace_Out{res = "Ok"}
	case "signal_revoke":
		pt.trace_signal(&d.t, false)
		return pt.Trace_Out{res = "Ok"}
	case "dial":
		row := int(get_int(inp, "row", 0))
		tg, ok := make_target(row, get_str(inp, "shape", "exact"))
		if !ok { fail("unknown row or shape") }
		d.dial_limit = get_int(inp, "limit", 0)
		return pt.trace_dial(&d.t, &tg, dial_limits(d.dial_limit), now)
	case "answer":
		return deliver(d, int(get_int(inp, "fam", 0)), get_ids(inp, "ids"), get_int(inp, "n", 0),
			get_bool(inp, "last", false), get_bool(inp, "err", false))
	case "seal":
		return pt.trace_seal(&d.t, now)
	case "connect":
		return pt.trace_connect(&d.t, get_bool(inp, "ok", true), now)
	case "peer":
		who := int(get_int(inp, "peer", 0))
		if who < 1 || who > ID_COUNT { fail("unknown peer id") }
		out := pt.trace_peer(&d.t, ids[who - 1], u16(get_int(inp, "port", i64(PUBLIC_PORT))), now)
		if out.res == "Ok" { d.peer_id = who }
		return out
	case "tls":
		v: pt.Trace_Tls
		switch get_str(inp, "tls", "ok") {
		case "ok":         v = .Ok
		case "validation": v = .Validation
		case "protocol":   v = .Protocol
		case "stall":      v = .Stall
		case:              fail("unknown tls verdict")
		}
		out := pt.trace_tls(&d.t, v, now)
		d.stalled = out.res == "Pending"
		return out
	case "handout":
		who := int(get_int(inp, "peer", 0))
		if who < 1 || who > ID_COUNT { fail("unknown peer id") }
		limit := get_int(inp, "limit", 0)
		d.limit_split = limit != d.dial_limit
		out := pt.trace_handout(&d.t, ids[who - 1], u16(get_int(inp, "port", i64(PUBLIC_PORT))), head_limits(limit), now)
		if out.res == "Ok" { d.handed_phase = true }
		return out
	case "tick":
		return pt.trace_tick(&d.t, now)
	case "write":
		before := pt.trace_obs(&d.t).r.writes
		out := pt.trace_write(&d.t, int(get_int(inp, "sent", 0)), now)
		if pt.trace_obs(&d.t).r.writes != before {
			d.bytes += i64(get_int(inp, "sent", 0))
			d.last_write = Last_Write{now = now, end = out.end / TICK_NS, dest = d.dest,
				pin = id_of(pt.trace_obs(&d.t).pin), peer = d.peer_id}
		}
		return out
	case "read":
		kind: pt.Trace_Read
		switch get_str(inp, "rkind", "payload") {
		case "head":      kind = .Head
		case "metadata":  kind = .Metadata
		case "payload":   kind = .Payload
		case "eof":       kind = .Eof
		case "truncated": kind = .Truncated
		case:             fail("unknown read kind")
		}
		out := pt.trace_read(&d.t, kind, int(get_int(inp, "amount", 0)), now)
		if out.res == "Ok" {
			d.rx += i64(out.n)
			if kind == .Head { d.head_seen = true }
		}
		return out
	case "set_deadline":
		// The pinned client moves to the body phase only when it supplies the idle
		// deadline after the decoded head, never at the head read itself.
		out := pt.trace_set_deadline(&d.t, client_end(d, get_int(inp, "deadline", 0), now), now)
		if out.res == "Ok" && d.head_seen { d.body_phase = true }
		return out
	case "set_timeout":
		return pt.trace_set_timeout(&d.t, get_int(inp, "dur", 0), now)
	case "close":
		return pt.trace_close(&d.t)
	case "release":
		before := pt.trace_obs(&d.t).r.writes
		out := pt.trace_release(&d.t)
		if out.res == "Ok" {
			d.writes_at_release = i64(before)
			d.released_frees = int(d.tracking.total_free_count)
		}
		return out
	case "reenter":
		return pt.trace_reenter(&d.t, get_str(inp, "kind", ""))
	case "late":
		// A native callback after drain cannot arrive: its port was cancelled or
		// consumed and the handles are gone. Only the effect count is recorded.
		d.late += 1
		return pt.Trace_Out{res = "Ignored"}
	}
	fail("unknown operation")
}

// ----------------------------------------------------------------- output

phase_of :: proc(d: ^Driver) -> string {
	if !d.handed_phase { return "Setup" }
	return "Body" if d.body_phase else "Head"
}

emit :: proc(d: ^Driver, op: string, out: pt.Trace_Out) {
	o := pt.trace_obs(&d.t)
	r := o.r
	stage := fmt.tprintf("%v", r.stage)
	if o.released { stage = "Released" }
	if r.fault != .None && d.writes_at_fault < 0 { d.writes_at_fault = i64(r.writes) }
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `<"seq":%d,"op":"%s","res":"%s","phase_of_failure":"%s","prod_op":"%s","n":%d,"unmapped":"%s","write_end":%d,`,
		d.seq, op, out.res, out.phase, out.op, out.n, out.unmapped, out.end / TICK_NS)
	fmt.sbprintf(&b, `"obs":<"stage":"%s","fault":"%v","dest":%d,"dials":%d,"connects":%d,"resolver_starts":%d,"writes":%d,"possible_write":%v,"pin_set":%v,"pin":%d,`,
		stage, r.fault, int(r.dest), r.dials, r.connects, r.resolver_starts, r.writes, r.possible_write, r.pin_set, id_of(o.pin) if r.pin_set else 0)
	fmt.sbprintf(&b, `"alloc_failed":%v,"cleanup_failed":%v,"reentry":%v,"io_failed":%v,"fired":%v,"clock":"%v",`,
		r.facts.alloc_failed, r.facts.cleanup_failed, r.facts.reentry, r.facts.io_failed, r.facts.fired, r.facts.clock)
	fmt.sbprintf(&b, `"start":%d,"prev":%d,"turn_end":%d,"phase_end":%d,"op_end":%d,"busy":%v,"closed":%v,"handed":%v,"released":%v,"inspect_ok":%v,`,
		o.start / TICK_NS, o.prev / TICK_NS, o.turn_end / TICK_NS, o.phase_end / TICK_NS, o.op_end / TICK_NS, o.busy, o.closed, o.handed, o.released, o.inspect_ok)
	fmt.sbprintf(&b, `"fd_open":%v,"fd_closes":%d,"stray_close":%v,"sentinel_same":%v,"resolver_live":%v,"ports_live":%d,"port_cancels":%d,"cancel_mask":%d,"double_cancel":%v,"cancel_polls":%d,"revoke_polls":%d,"skew":%v,`,
		o.fd_open, o.fd_closes, o.stray_close, o.sentinel_same, o.resolver_live, o.ports_live, o.port_cancels, o.cancel_mask, o.double_cancel, o.cancel_polls, o.revoke_polls, o.skew)
	fmt.sbprintf(&b, `"late":%d,"bytes":%d,"rx":%d,"head_seen":%v,"phase":"%s","peer_id":%d,"trust_pending":%v,"limit_split":%v,`,
		d.late, d.bytes, d.rx, d.head_seen, phase_of(d), d.peer_id, d.stalled && r.stage == .Peer_Verified, d.limit_split)
	fmt.sbprintf(&b, `"last_write":<"now":%d,"end":%d,"dest":%d,"pin":%d,"peer":%d>,"writes_at_fault":%d,"writes_at_release":%d,"frees":%d,"bad_frees":%d>>`,
		d.last_write.now, d.last_write.end, d.last_write.dest, d.last_write.pin, d.last_write.peer,
		d.writes_at_fault, d.writes_at_release, int(d.tracking.total_free_count), len(d.tracking.bad_free_array))
	fmt.println(braces(strings.to_string(b)))
	d.seq += 1
}

// Reads one line without its newline. Returns false at end of input.
read_line :: proc(buf: ^[dynamic]u8, eof: ^bool) -> (line: string, ok: bool) {
	chunk: [READ_CHUNK]u8
	for {
		if i := strings.index_byte(string(buf[:]), '\n'); i >= 0 {
			line = strings.clone(string(buf[:i]), context.temp_allocator)
			remove_range(buf, 0, i + 1)
			return line, true
		}
		if eof^ {
			if len(buf) == 0 { return "", false }
			line = strings.clone(string(buf[:]), context.temp_allocator)
			clear(buf)
			return line, true
		}
		if len(buf) > MAX_LINE { fail("line too long") }
		n, err := os.read(os.stdin, chunk[:])
		if n > 0 { append(buf, ..chunk[:n]) }
		if err != nil || n <= 0 { eof^ = true }
	}
}

main :: proc() {
	init_ids()
	if !ids_agree() { fail("address table disagrees with addr_public") }
	d: Driver
	mem.tracking_allocator_init(&d.tracking, context.allocator)
	d.writes_at_fault = -1
	d.writes_at_release = -1
	d.last_write.end = -1
	for i in 0 ..< 2 { d.acc[i] = make([dynamic]pt.Addr) }

	in_buf: [dynamic]u8
	eof := false
	ended := false
	for !ended {
		line, ok := read_line(&in_buf, &eof)
		if !ok { break }
		if len(strings.trim_space(line)) == 0 { continue }
		val, jerr := json.parse(transmute([]u8)line, parse_integers = true, allocator = context.temp_allocator)
		if jerr != nil { fail("invalid json") }
		req, is_obj := val.(json.Object)
		if !is_obj { fail("request is not an object") }
		op := get_str(req, "op", "")
		inp: json.Object
		if iv, has := req["inp"]; has {
			io, is_io := iv.(json.Object)
			if !is_io { fail("inp is not an object") }
			inp = io
		}
		if op == "end" {
			ended = true
			break
		}
		out := run_op(&d, op, inp)
		emit(&d, op, out)
		free_all(context.temp_allocator)
	}

	// The end record: leaks, bad frees and owned descriptors after cleanup.
	if d.opened { pt.trace_destroy(&d.t) }
	leaks := len(d.tracking.allocation_map)
	bad := len(d.tracking.bad_free_array)
	final := pt.trace_obs(&d.t)
	fmt.println(braces(fmt.tprintf(`<"op":"end","leaks":%d,"bad_frees":%d,"fd_closes":%d,"stray_close":%v>`, leaks, bad, final.fd_closes, final.stray_close)))
	if leaks != 0 || bad != 0 || final.stray_close { os.exit(1) }
}

} else {

// Keeps every import used when the program is compiled out.
Unused_Imports :: struct {
	object:      json.Object,
	allocator:   mem.Allocator,
	builder:     strings.Builder,
	duration:    time.Duration,
	error:       http.Error,
	destination: pt.Destination,
}

main :: proc() {
	fmt.eprintln("build the replay consumer with -define:PROVIDER_TRANSPORT_TRACE=true")
	os.exit(2)
}

}
