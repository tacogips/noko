package loopback_host

// TEST-ONLY host of the offline loopback transport check
// (tests/provider_transport/loopback_tls/adapter-design.md). check.py stages
// this file as host/main.odin inside a disposable copy of
// odin/providertransport and builds it with -define:NOKO_LAUNCH_ACCEPTANCE=true.
// It runs exactly one case per process from key=value arguments, uses the real
// http.new_request, pt.dialer and http.perform_with, and prints bounded
// key=value records and SYNC lines. It never decides a verdict: check.py judges
// every record against the frozen case table. It reads no environment, opens no
// file of its own, sends nothing but to the literal loopback listener that the
// staged map points at, and holds no secret or token.
//
// The same executable is the private trust helper: pt.host_entry is the first
// statement of main, as in tests/provider_transport/launch/host/main.odin.

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:sync"
import "core:time"
import pt ".."
import "nkhttp:http" // the collection check.py passes for the pinned vendor/odin-http-client/odin

foreign import hlc "system:c"

@(default_calling_convention = "c")
foreign hlc {
	@(link_name = "fcntl")
	c_fcntl :: proc(fd: c.int, cmd: c.int, #c_vararg args: ..c.int) -> c.int ---
	@(link_name = "read")
	c_read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(link_name = "poll")
	c_poll :: proc(fds: ^Pollfd, nfds: c.uint, timeout: c.int) -> c.int ---
}

Pollfd :: struct {
	fd:      c.int,
	events:  c.short,
	revents: c.short,
}

FD_SCAN_LIMIT :: 256
F_GETFD :: 1
POLLIN :: 1
SYNC_WAIT_MS :: 20_000 // the driver answers every SYNC line within this bound
SYNC_LINE_MAX :: 16
STREAM_KEEP :: 16 * 1024 // bytes of the streamed body kept for the exact comparison
RESPONSE_LIMIT :: 1 << 20
SUPERVISE_TRIES :: 3000
MAX_BODY_BYTES :: 4 * 1024 * 1024
MAX_SNDBUF_BYTES :: MAX_BODY_BYTES
EXIT_USAGE :: 2
EXIT_RESERVE :: 3
EXIT_SYNC :: 4

Trigger :: enum u8 {
	None,
	Cancel,
	Revoke,
}

Ctl :: struct {
	cancel:       u32,
	revoke:       u32,
	cancel_polls: u32,
	revoke_polls: u32,
}

Host_State :: struct {
	trigger:      Trigger,
	stop_first:   bool,
	ctl:          ^Ctl,
	decided:      int,
	head_status:  int,
	calls:        int,
	total:        int,
	kept:         int,
	overflow:     bool,
	buf:          [STREAM_KEEP]u8,
}

ctl: Ctl

cancelled :: proc(ctx: rawptr) -> bool {
	c := (^Ctl)(ctx)
	_ = sync.atomic_add(&c.cancel_polls, 1)
	return sync.atomic_load(&c.cancel) != 0
}

revoked :: proc(ctx: rawptr) -> bool {
	c := (^Ctl)(ctx)
	_ = sync.atomic_add(&c.revoke_polls, 1)
	return sync.atomic_load(&c.revoke) != 0
}

now_ms :: proc(ctx: rawptr) -> i64 { return 0 } // end_ms is then the turn span

say :: proc(key: string, value: any) {
	fmt.printfln("%s=%v", key, value)
}

die :: proc(code: int, what: string) -> ! {
	fmt.printfln("FAIL %s", what)
	os.exit(code)
}

arg :: proc(key: string) -> (value: string, ok: bool) {
	prefix := fmt.tprintf("%s=", key)
	for a in os.args[1:] {
		if len(a) >= len(prefix) && a[:len(prefix)] == prefix { return a[len(prefix):], true }
	}
	return "", false
}

need :: proc(key: string) -> string {
	v, ok := arg(key)
	if !ok { die(EXIT_USAGE, fmt.tprintf("missing %s", key)) }
	return v
}

need_int :: proc(key: string, lo, hi: int) -> int {
	v, ok := strconv.parse_int(need(key), 10)
	if !ok || v < lo || v > hi { die(EXIT_USAGE, fmt.tprintf("bad %s", key)) }
	return v
}

hexval :: proc(c: u8) -> (v: u8, ok: bool) {
	switch {
	case c >= '0' && c <= '9': return c - '0', true
	case c >= 'a' && c <= 'f': return c - 'a' + 10, true
	}
	return 0, false
}

// 8 hex digits for an A record, 32 for an AAAA record.
addr_arg :: proc(key: string, v6: bool) -> pt.Addr {
	s := need(key)
	want := 32 if v6 else 8
	if len(s) != want { die(EXIT_USAGE, fmt.tprintf("bad %s", key)) }
	a := pt.Addr{family = .V6 if v6 else .V4}
	for i in 0 ..< want / 2 {
		hi, ok1 := hexval(s[2 * i])
		lo, ok2 := hexval(s[2 * i + 1])
		if !ok1 || !ok2 { die(EXIT_USAGE, fmt.tprintf("bad %s", key)) }
		a.b[i] = hi << 4 | lo
	}
	return a
}

dest_arg :: proc() -> pt.Destination {
	switch need("dest") {
	case "openai":     return .OpenAi
	case "anthropic":  return .Anthropic
	case "gemini":     return .Gemini
	case "openrouter": return .OpenRouter
	case "cursor":     return .Cursor_Api
	case "openrouter-decisions":   return .OpenRouter_Decisions
	case "openrouter-extractions": return .OpenRouter_Extractions
	case "typesafe-systemone":     return .TypeSafe_SystemOne
	}
	die(EXIT_USAGE, "bad dest")
}

count_fds :: proc() -> int {
	n := 0
	for fd in 0 ..< FD_SCAN_LIMIT {
		if c_fcntl(c.int(fd), F_GETFD, 0) >= 0 { n += 1 }
	}
	return n
}

// Prints SYNC <label>, then waits for the line `go` on stdin within a bound.
wait_go :: proc(label: string) {
	fmt.printfln("SYNC %s", label)
	line: [SYNC_LINE_MAX]u8
	n := 0
	for {
		pfd := Pollfd{fd = 0, events = POLLIN}
		if c_poll(&pfd, 1, SYNC_WAIT_MS) <= 0 { die(EXIT_SYNC, fmt.tprintf("sync timeout %s", label)) }
		b: u8
		if c_read(0, &b, 1) <= 0 { die(EXIT_SYNC, fmt.tprintf("sync closed %s", label)) }
		if b == '\n' { break }
		if n < len(line) {
			line[n] = b
			n += 1
		}
	}
	if string(line[:n]) != "go" { die(EXIT_SYNC, fmt.tprintf("sync reply %s", label)) }
}

decide :: proc(user: rawptr, head: ^http.Head) -> http.Decision {
	hs := (^Host_State)(user)
	hs.decided += 1
	hs.head_status = head.status
	return http.Decision{action = .Stream, limit = RESPONSE_LIMIT, stream = stream_cb}
}

stream_cb :: proc(user: rawptr, data: []u8) -> http.Stream_Action {
	hs := (^Host_State)(user)
	hs.calls += 1
	hs.total += len(data)
	room := STREAM_KEEP - hs.kept
	take := min(room, len(data))
	copy(hs.buf[hs.kept:], data[:take])
	hs.kept += take
	if take < len(data) { hs.overflow = true }
	if hs.calls == 1 && (hs.trigger != .None || hs.stop_first) {
		wait_go("streamed")
		switch hs.trigger {
		case .Cancel: sync.atomic_store(&hs.ctl.cancel, 1)
		case .Revoke: sync.atomic_store(&hs.ctl.revoke, 1)
		case .None:
		}
		if hs.stop_first { return .Stop }
	}
	return .Continue
}

print_result :: proc(prefix: string, r: pt.Result) {
	say(fmt.tprintf("%s.stage", prefix), r.stage)
	say(fmt.tprintf("%s.fault", prefix), r.fault)
	say(fmt.tprintf("%s.dials", prefix), r.dials)
	say(fmt.tprintf("%s.connects", prefix), r.connects)
	say(fmt.tprintf("%s.resolver_starts", prefix), r.resolver_starts)
	say(fmt.tprintf("%s.writes", prefix), r.writes)
	say(fmt.tprintf("%s.possible_write", prefix), r.possible_write)
	say(fmt.tprintf("%s.pin_set", prefix), r.pin_set)
	say(fmt.tprintf("%s.alloc_failed", prefix), r.facts.alloc_failed)
	say(fmt.tprintf("%s.cleanup_failed", prefix), r.facts.cleanup_failed)
	say(fmt.tprintf("%s.reentry", prefix), r.facts.reentry)
	say(fmt.tprintf("%s.io_failed", prefix), r.facts.io_failed)
	say(fmt.tprintf("%s.fired", prefix), r.facts.fired)
	say(fmt.tprintf("%s.clock", prefix), r.facts.clock)
}

print_addr :: proc(key: string, a: pt.Addr) {
	n := 4 if a.family == .V4 else 16
	s := make([]u8, 2 * n, context.temp_allocator)
	digits := "0123456789abcdef"
	for i in 0 ..< n {
		s[2 * i] = digits[a.b[i] >> 4]
		s[2 * i + 1] = digits[a.b[i] & 15]
	}
	say(key, string(s))
}

print_telemetry :: proc(t: pt.Harness_Tel) {
	say("T.map_calls", t.map_calls)
	say("T.map_refused", t.map_refused)
	print_addr("T.map_pin", t.map_pin)
	say("T.map_target_port", t.map_target_port)
	say("T.peer_calls", t.peer_calls)
	say("T.physical_ok", t.physical_ok)
	print_addr("T.physical_addr", t.physical_addr)
	say("T.physical_port", t.physical_port)
	say("T.physical_mismatch", t.physical_mismatch)
	say("T.returned_ok", t.returned_ok)
	print_addr("T.returned_addr", t.returned_addr)
	say("T.returned_port", t.returned_port)
	say("T.resolve_calls", t.resolve_calls)
	say("T.events_total", t.events_total)
	say("T.events_consumed", t.events_consumed)
	say("T.resolve_refused", t.resolve_refused)
	say("T.query_mismatch", t.query_mismatch)
	say("T.records_delivered", t.records_delivered)
	say("T.sndbuf_bytes", t.sndbuf_bytes)
}

hex_string :: proc(b: []u8) -> string {
	digits := "0123456789abcdef"
	s := make([]u8, 2 * len(b), context.temp_allocator)
	for v, i in b {
		s[2 * i] = digits[v >> 4]
		s[2 * i + 1] = digits[v & 15]
	}
	return string(s)
}

run_case :: proc() {
	dest := dest_arg()
	model, _ := arg("model")
	origin := need("origin")
	authority := pt.host_of(dest)
	uri := fmt.tprintf("https://%s%s", authority, origin)
	#partial switch dest {
	case .OpenRouter_Decisions, .OpenRouter_Extractions, .TypeSafe_SystemOne:
		if !pt.typed_uri_allowed(dest, uri) { die(EXIT_USAGE, "bad typed target") }
	}
	body_text := need("body")
	body_repeat := need_int("body_repeat", 1, MAX_BODY_BYTES)
	if len(body_text) * body_repeat > MAX_BODY_BYTES { die(EXIT_USAGE, "body too large") }

	trig := Trigger.None
	switch need("trigger") {
	case "none":
	case "cancel": trig = .Cancel
	case "revoke": trig = .Revoke
	case: die(EXIT_USAGE, "bad trigger")
	}
	stop_first := need("stream") == "stop_first"

	mode := pt.Harness_Peer_Mode.Normal
	switch need("peer") {
	case "normal":
	case "wrong_address": mode = .Wrong_Address
	case "wrong_port":    mode = .Wrong_Port
	case "decoy":         mode = .Decoy
	case: die(EXIT_USAGE, "bad peer")
	}

	cfg := pt.Harness_Cfg{
		listen_port  = u16(need_int("listen", 1, 65535)),
		decoy_port   = u16(need_int("decoy", 0, 65535)),
		expect_pin   = addr_arg("pin", false),
		peer_mode    = mode,
		logical_addr = addr_arg("logical", false),
		logical_port = u16(need_int("logical_port", 1, 65535)),
		sndbuf_bytes = c.int(need_int("sndbuf_bytes", 0, MAX_SNDBUF_BYTES)),
	}
	if !pt.harness_configure(cfg) { die(EXIT_USAGE, "configure") }

	// The scripted resolver events: A first, then AAAA, each asserting the query.
	query := fmt.tprintf("%s.", authority)
	a4 := addr_arg("a", false)
	a6 := addr_arg("aaaa", true)
	if !pt.harness_script_add(query, 0, {a4}) || !pt.harness_script_add(query, 1, {a6}) { die(EXIT_USAGE, "script") }

	say("authority", authority)
	fds_before := count_fds()

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	alloc := mem.tracking_allocator(&track)

	turn_ms := need_int("end_ms", 1, 600_000)
	h, ost := pt.open(dest, model, pt.Control{ctx = &ctl, cancelled = cancelled, revoked = revoked, now_ms = now_ms, end_ms = i64(turn_ms)}, alloc)
	say("open", ost)
	if ost != .Ok { os.exit(EXIT_RESERVE) }

	lim := http.default_limits()
	lim.connect = time.Duration(need_int("connect_ms", 1, 10_000)) * time.Millisecond
	lim.request = time.Duration(need_int("request_ms", 1, 60_000)) * time.Millisecond
	lim.idle = time.Duration(need_int("idle_ms", 1, 60_000)) * time.Millisecond

	rst := pt.reserve(h, lim)
	say("reserve", rst)
	if rst != .Ok {
		pt.release(&h)
		os.exit(EXIT_RESERVE)
	}

	body := make([]u8, len(body_text) * body_repeat)
	for i in 0 ..< body_repeat {
		copy(body[i * len(body_text):], body_text)
	}
	headers := [?]http.Field{{"Content-Type", "application/json"}}
	req := http.new_request(.POST, uri, headers[:], body)
	req.limits = lim
	hs := Host_State{trigger = trig, stop_first = stop_first, ctl = &ctl}
	req.decide = decide
	req.user = &hs

	resp, fail := http.perform_with(req, pt.dialer(h), alloc)

	say("R.err", fail.err)
	say("R.phase", fail.phase)
	say("R.status", fail.status)
	say("R.committed", fail.committed)
	say("R.resp_status", resp.head.status)
	say("R.resp_count", resp.count)
	say("R.decided", hs.decided)
	say("R.head_status", hs.head_status)
	say("S.calls", hs.calls)
	say("S.total", hs.total)
	say("S.overflow", hs.overflow)
	say("S.hex", hex_string(hs.buf[:hs.kept]))
	say("C.cancel_polls", sync.atomic_load(&ctl.cancel_polls))
	say("C.revoke_polls", sync.atomic_load(&ctl.revoke_polls))
	say("C.cancel", sync.atomic_load(&ctl.cancel))
	say("C.revoke", sync.atomic_load(&ctl.revoke))
	if fail.err == .None { http.response_destroy(&resp) }

	pre, pre_ok := pt.inspect(h)
	say("PRE.ok", pre_ok)
	print_result("PRE", pre)
	print_telemetry(pt.harness_telemetry())

	pt.release(&h)
	_, post_ok := pt.inspect(h)
	say("POST.handle_nil", h == nil)
	say("POST.inspect_ok", post_ok)
	supervised := false
	for _ in 0 ..< SUPERVISE_TRIES {
		if pt.supervise() {
			supervised = true
			break
		}
		time.sleep(time.Millisecond)
	}
	say("POST.supervised", supervised)
	say("FD.before", fds_before)
	say("FD.after", count_fds())
	say("ALLOC.live", len(track.allocation_map))
	say("ALLOC.bad_free", len(track.bad_free_array))
	say("ALLOC.total", track.total_allocation_count)
	mem.tracking_allocator_destroy(&track)

	wait_go("final") // the driver counts the helper children while this process lives
	fmt.println("RESULT done")
}

// No-launch preflight: the production answer_select and addr_public judge the
// synthetic tuples of the case table. Nothing is opened, resolved or connected.
preflight :: proc() {
	a4 := addr_arg("a", false)
	a6 := addr_arg("aaaa", true)
	pin, denial := pt.answer_select({a4, a6})
	say("PREFLIGHT.denial", denial)
	print_addr("PREFLIGHT.pin", pin)
	say("PREFLIGHT.logical_public", pt.addr_public(addr_arg("logical", false)))
	say("PREFLIGHT.pin_public", pt.addr_public(addr_arg("pin", false)))
	fmt.println("RESULT done")
}

main :: proc() {
	if handled, code := pt.host_entry(); handled {
		os.exit(int(code))
	}
	if mode, ok := arg("mode"); ok && mode == "preflight" {
		preflight()
		os.exit(0)
	}
	run_case()
	os.exit(0)
}
