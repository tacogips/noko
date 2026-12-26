#+test
#+build darwin
package webhost

import "core:fmt"
import "core:net"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import lw "../localweb"
import ww "../webworkers"

@(private = "file")
TOKEN :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

@(test)
workers_client_requests :: proc(t: ^testing.T) {
	buf: [WORKERS_REQUEST_MAX]u8
	read := workers_request(buf[:], .Read, 4100, "team", TOKEN, {})
	testing.expect_value(
		t,
		read,
		"GET /api/v1/settings/workers HTTP/1.1\r\nHost: 127.0.0.1:4100\r\nX-Noko-Profile: team\r\nOrigin: http://127.0.0.1:4100\r\nX-Noko-CSRF: " +
		TOKEN + "\r\nConnection: close\r\n\r\n",
	)
	head :: " HTTP/1.1\r\nHost: 127.0.0.1:4100\r\nX-Noko-Profile: team\r\nOrigin: http://127.0.0.1:4100\r\nX-Noko-CSRF: " +
		TOKEN + "\r\nX-Noko-Workers-Write: 1\r\nContent-Type: application/json\r\nContent-Length: "
	write := workers_request(buf[:], .Write, 4100, "team", TOKEN, {enabled = true, count = 3})
	testing.expect_value(t, write, "PUT /api/v1/settings/workers" + head + "26\r\nConnection: close\r\n\r\n" + `{"enabled":true,"count":3}`)
	start := workers_request(buf[:], .Start, 4100, "team", TOKEN, {})
	testing.expect_value(t, start, "POST /api/v1/settings/workers/start" + head + "2\r\nConnection: close\r\n\r\n{}")
	stop := workers_request(buf[:], .Stop, 4100, "team", TOKEN, {})
	testing.expect_value(t, stop, "POST /api/v1/settings/workers/stop" + head + "2\r\nConnection: close\r\n\r\n{}")
}

@(private = "file")
document :: proc(buf: []u8, capabilities: lw.Capabilities) -> (string, bool) {
	view, decided := lw.bootstrap_decide({bound_port = 4100, capabilities = capabilities})
	if !decided {return "", false}
	return lw.bootstrap_body(buf, TOKEN, "team", view)
}

@(test)
workers_client_bootstrap :: proc(t: ^testing.T) {
	buf: [lw.BOOTSTRAP_BUF]u8
	both, ok := document(buf[:], {.Workflows, .Workers, .Workers_Write})
	testing.expect(t, ok)
	s: Workers_Session
	testing.expect(t, workers_bootstrap_decode(transmute([]u8)both, 4100, &s))
	testing.expect(t, s.ready && s.enabled && s.writable)
	testing.expect_value(t, s.port, u16(4100))
	testing.expect_value(t, string(s.token[:]), TOKEN)
	testing.expect_value(t, string(s.profile[:s.profile_n]), "team")

	// Another port, and the session is unchanged by a refusal.
	before := s
	testing.expect(t, !workers_bootstrap_decode(transmute([]u8)both, 4101, &s))
	testing.expect(t, s == before)

	capital, made := strings.replace(both, TOKEN, "A" + TOKEN[1:], 1, context.temp_allocator)
	testing.expect(t, made)
	testing.expect(t, !workers_bootstrap_decode(transmute([]u8)capital, 4100, &s))
	testing.expect(t, !workers_bootstrap_decode(transmute([]u8)both[:len(both) / 2], 4100, &s))
	outside, replaced := strings.replace(both, `"team"`, `"../x"`, 1, context.temp_allocator)
	testing.expect(t, replaced)
	testing.expect(t, !workers_bootstrap_decode(transmute([]u8)outside, 4100, &s))

	buf2: [lw.BOOTSTRAP_BUF]u8
	one, fine := document(buf2[:], {.Workflows, .Workers})
	testing.expect(t, fine)
	testing.expect(t, workers_bootstrap_decode(transmute([]u8)one, 4100, &s))
	testing.expect(t, s.enabled && !s.writable)
	workers_session_clear(&s)
	testing.expect(t, s == Workers_Session{})
}

@(test)
workers_client_snapshot :: proc(t: ^testing.T) {
	good :: `{"enabled":true,"count":3,"phase":"running","generation":1,"live":3,"queued":0,"busy":0,"completed":1,"result":6,"failure":null}`
	text := good
	view, ok := workers_snapshot_decode(transmute([]u8)text)
	testing.expect(t, ok)
	testing.expect_value(
		t,
		view,
		ww.Snapshot{enabled = true, count = 3, phase = .Running, generation = 1, live = 3, completed = 1, result = 6},
	)
	Change :: struct {
		from, to: string,
	}
	changes := [?]Change {
		{`"count":3`, `"count":5`},
		{`"live":3`, `"live":4`},
		{`"running"`, `"paused"`},
		{`"busy":0`, `"busy":0,"busy":0`},
		{`,"live"`, `, "live"`},
		{`"queued":0,"busy":0`, `"busy":0,"queued":0`},
	}
	for c in changes {
		bad, made := strings.replace(text, c.from, c.to, 1, context.temp_allocator)
		testing.expect(t, made && bad != text)
		_, accepted := workers_snapshot_decode(transmute([]u8)bad)
		testing.expectf(t, !accepted, "accepted %q", bad)
	}
}

@(test)
workers_client_faults :: proc(t: ^testing.T) {
	Case :: struct {
		err:    Probe_Error,
		status: int,
		want:   Workers_Fault,
		stale:  bool,
	}
	cases := [?]Case {
		{.None, 200, .None, false},
		{.Invalid_Response, 202, .Invalid_Reply, false},
		{.Invalid_Response, 200, .Invalid_Reply, false},
		{.Refused, 0, .Not_Running, false},
		{.Timeout, 0, .Timeout, false},
		{.Status, 401, .Refused, true},
		{.Status, 403, .Refused, true},
		{.Status, 404, .Refused, true},
		{.Status, 409, .Conflict, false},
		{.Status, 503, .Unavailable, false},
		{.Status, 500, .Invalid_Reply, false},
		{.State, 0, .Invalid_Reply, false},
		{.Out_Of_Memory, 0, .Invalid_Reply, false},
	}
	for c in cases {
		fault, stale := workers_fault_of(c.err, c.status)
		testing.expectf(t, fault == c.want && stale == c.stale, "%v %v: %v", c.err, c.status, fault)
	}
	// The documents themselves, through the real exchange.
	pending_documents(t)
}

// A running host for workers_client_bound_send: the published port and token.
@(private = "file")
Fake_Host :: struct {
	port:    u16,
	token:   u8, // the token is this byte repeated
	fetches: int,
	applied: [2]int, // commands applied by a host on port 4100 and on another
}

@(private = "file", thread_local)
fake: Fake_Host

@(private = "file")
fake_port :: proc() -> (u16, bool) {return fake.port, true}

@(private = "file")
fake_exchange :: proc(port: u16, request: string, body: []u8) -> (size: int, status: int, err: Probe_Error) {
	if port != fake.port {return 0, 0, .Refused}
	raw: [lw.TOKEN_BYTES]u8
	for &b in raw {b = fake.token}
	token := string(raw[:])
	read := strings.has_prefix(request, "GET /api/v1/settings/workers ")
	command := strings.has_prefix(request, "PUT ") || strings.has_prefix(request, "POST ")
	if !read && !command {
		fake.fetches += 1
		view, decided := lw.bootstrap_decide({bound_port = port, capabilities = {.Workflows, .Workers, .Workers_Write}})
		if !decided {return 0, 0, .Invalid_Response}
		document, rendered := lw.bootstrap_body(body, token, "team", view)
		if !rendered {return 0, 0, .Invalid_Response}
		return len(document), 200, .None
	}
	if !strings.contains(request, token) {return 0, 403, .Status}
	if command {
		fake.applied[0 if port == 4100 else 1] += 1
		return 0, 200, .None
	}
	snapshot :: `{"enabled":true,"count":3,"phase":"running","generation":1,"live":3,"queued":0,"busy":0,"completed":1,"result":6,"failure":null}`
	return copy(body, snapshot), 200, .None
}

@(private = "file")
observe :: proc(t: ^testing.T, s: ^Workers_Session) -> Workers_Observation {
	_, fault := workers_read("unused", s)
	testing.expect_value(t, fault, Workers_Fault.None)
	seen := workers_observation(s)
	testing.expect(t, seen != 0)
	return seen
}

@(test)
workers_client_bound_send :: proc(t: ^testing.T) {
	test_workers_port, test_workers_exchange = fake_port, fake_exchange
	defer {
		test_workers_port, test_workers_exchange = nil, nil
		fake = {}
	}
	fake = {port = 4100, token = 'a'}
	start := Workers_Command{verb = .Start}
	s: Workers_Session
	defer workers_session_clear(&s)

	// Absent: nothing is fetched or sent.
	testing.expect_value(t, workers_observation(&s), Workers_Observation(0))
	testing.expect_value(t, workers_send_bound("unused", &s, start, 0), Workers_Fault.Refused)
	testing.expect_value(t, fake.fetches, 0)

	seen := observe(t, &s)
	testing.expect_value(t, workers_send_bound("unused", &s, start, seen), Workers_Fault.None)
	testing.expect_value(t, fake.applied, [2]int{1, 0})

	// Another host on another port: the click for the first changes nothing.
	fake.port, fake.token = 4200, 'b'
	fetches := fake.fetches
	testing.expect_value(t, workers_send_bound("unused", &s, start, seen), Workers_Fault.Refused)
	testing.expect_value(t, fake.fetches, fetches)
	testing.expect_value(t, fake.applied, [2]int{1, 0})
	second := observe(t, &s)
	testing.expect(t, second != seen)

	// A restart on the same port is refused once and never retried.
	fake.token = 'c'
	fetches = fake.fetches
	testing.expect_value(t, workers_send_bound("unused", &s, start, second), Workers_Fault.Refused)
	testing.expect_value(t, fake.fetches, fetches)
	testing.expect_value(t, fake.applied, [2]int{1, 0})
	testing.expect_value(t, workers_observation(&s), Workers_Observation(0))

	// A read that fetches again, with the same profile and grants, ends the
	// earlier observation.
	third := observe(t, &s)
	testing.expect(t, third != second && third != seen)
	fake.token = 'd'
	fourth := observe(t, &s)
	testing.expect(t, fourth != third)
	testing.expect_value(t, workers_send_bound("unused", &s, start, third), Workers_Fault.Refused)
	testing.expect_value(t, fake.applied, [2]int{1, 0})
	// The newer session was not discarded by the old click.
	testing.expect_value(t, workers_send_bound("unused", &s, start, fourth), Workers_Fault.None)
	testing.expect_value(t, fake.applied, [2]int{1, 1})

	// Below the exchange, without the stub.
	test_workers_exchange = nil
	one_budget(t)
}

// Below the exchange: every dial gets one end of a socket pair, and the test
// holds the other with that dial's scripted reply already written to it.
@(private = "file")
Late :: enum u8 {
	None,
	// The poll before this call reports ready at wire.after.
	Before_Write,
	Before_Suffix, // after five bytes have gone
	Readable,
	// The read itself ends at the limit, with bytes or with the end of stream.
	Data,
	End,
	Just_In_Time, // every read ends just inside the limit
}

// What goes wrong on the test's side of a captured connection.
@(private = "file")
Capture_Fault :: enum u8 {
	None,
	Interrupted, // the first read only
	Error, // the read after the first bytes, in place of the end of stream
}

@(private = "file")
Wire :: struct {
	start:        time.Tick,
	offset:       time.Duration, // the clock is frozen at start plus this
	replies:      [2]string,
	peers:        [2]posix.FD,
	attempts:     int, // every dial, also one with no reply left
	dials:        int,
	command:      int, // the dial of the command: 2 after a bootstrap, 1 bound
	expire:       bool, // the budget ends as the command connects
	short:        bool, // the command write is short, then interrupted
	stall:        bool, // the command write takes what is left of the budget
	hold:         bool, // the peer keeps the command stream open
	boundary:     int, // no command read crosses this offset, 0 for none
	late:         Late,
	after:        time.Duration, // of the late readiness
	writes:       int, // of the command connection
	reads, taken: int, // calls and bytes of the command connection
	extra:        bool, // one more byte follows the complete command
	capture:      Capture_Fault,
	captures:     int, // reads of the captures
	refuse:       int, // the attempt whose setup is refused, 0 for none
	refused:      bool, // that refusal happened
}

@(private = "file", thread_local)
wire: Wire

@(private = "file")
JUST :: WORKERS_CLIENT_LIMIT - time.Nanosecond

@(private = "file")
wire_clock :: proc() -> time.Tick {return time.tick_add(wire.start, wire.offset)}

@(private = "file")
wire_dial :: proc(port: u16) -> (net.TCP_Socket, Probe_Error) {
	wire.attempts += 1
	if wire.attempts == wire.refuse {
		wire.refused = true
		return {}, .Refused
	}
	fds: [2]posix.FD
	if wire.dials >= len(wire.peers) || posix.socketpair(.UNIX, .STREAM, posix.Protocol(0), &fds) != .OK {
		return {}, .Refused
	}
	reply := wire.replies[wire.dials]
	wire.peers[wire.dials] = fds[1]
	wire.dials += 1
	command := wire.dials == wire.command
	if reply != "" {
		sent := posix.send(fds[1], raw_data(reply), uint(len(reply)), {.NOSIGNAL})
		if int(sent) != len(reply) {
			posix.close(fds[0])
			return {}, .Refused
		}
		if !(command && wire.hold) {_ = posix.shutdown(fds[1], .WR)}
	}
	if command {
		if wire.expire {wire.offset = WORKERS_CLIENT_LIMIT}
		// The bootstrap used most of the one budget.
		if wire.stall {wire.offset = WORKERS_CLIENT_LIMIT - 100 * time.Millisecond}
		if wire.late != .None {wire.offset = JUST}
	}
	return net.TCP_Socket(fds[0]), .None
}

@(private = "file")
wire_write :: proc(fd: i32, data: []u8) -> int {
	n := len(data)
	if wire.dials == wire.command {
		wire.writes += 1
		if wire.short && wire.writes == 2 {
			posix.errno(.EINTR)
			return -1
		}
		if (wire.short || wire.stall || wire.late == .Before_Suffix) && wire.writes == 1 {n = 5}
		if wire.stall {wire.offset += 200 * time.Millisecond}
	}
	sent := int(posix.send(posix.FD(fd), raw_data(data), uint(n), {.NOSIGNAL}))
	if wire.extra && wire.dials == wire.command && sent == len(data) {
		more := "x"
		// The capture then differs from the request; a failed send leaves them equal.
		_ = posix.send(posix.FD(fd), raw_data(more), uint(len(more)), {.NOSIGNAL})
	}
	return sent
}

@(private = "file")
wire_ready :: proc(events: posix.Poll_Event) {
	if wire.dials != wire.command {return}
	now := false
	#partial switch wire.late {
	case .Before_Write: now = .OUT in events && wire.writes == 0
	case .Before_Suffix: now = .OUT in events && wire.writes == 1
	case .Readable: now = .IN in events
	}
	if now {wire.offset = wire.after}
}

@(private = "file")
wire_read :: proc(fd: i32, buf: []u8) -> int {
	command := wire.dials == wire.command
	room := len(buf)
	if command && wire.taken < wire.boundary {room = min(room, wire.boundary - wire.taken)}
	got := int(posix.recv(posix.FD(fd), raw_data(buf), uint(room), {}))
	if !command {return got}
	wire.reads += 1
	if got > 0 {
		wire.taken += got
		// The whole reply is here and the end never comes: spend the budget.
		if wire.hold && wire.taken >= len(wire.replies[wire.dials - 1]) {
			wire.offset = WORKERS_CLIENT_LIMIT - 5 * time.Millisecond
		}
	}
	if (wire.late == .Data && got > 0) || (wire.late == .End && got == 0) {
		wire.offset = WORKERS_CLIENT_LIMIT
	}
	if wire.late == .Just_In_Time && got >= 0 {wire.offset = JUST}
	return got
}

// With a bootstrap reply the command is the second dial, else the only one.
@(private = "file")
wire_reset :: proc(command_reply: string, bootstrap := "") {
	wire_close()
	wire = {start = time.tick_now(), replies = {command_reply, ""}, command = 1}
	if bootstrap != "" {wire.replies, wire.command = {bootstrap, command_reply}, 2}
}

@(private = "file")
wire_close :: proc() {
	for i in 0 ..< wire.dials {posix.close(wire.peers[i])}
	wire = {}
}

@(private = "file")
wire_hooks :: proc(on: bool) {
	test_workers_port = fake_port if on else nil
	test_workers_dial = wire_dial if on else nil
	test_probe_write = wire_write if on else nil
	test_probe_read = wire_read if on else nil
	test_probe_ready = wire_ready if on else nil
	test_clock = wire_clock if on else nil
}

@(private = "file")
wire_capture_read :: proc(fd: posix.FD, buf: []u8) -> int {
	wire.captures += 1
	if wire.capture == .Interrupted && wire.captures == 1 {
		posix.errno(.EINTR)
		return -1
	}
	if wire.capture == .Error && wire.captures > 1 {
		posix.errno(.EIO)
		return -1
	}
	return int(posix.recv(fd, raw_data(buf), uint(len(buf)), {}))
}

// What the client wrote on a connection that it has closed, in the temporary
// allocator. complete is false for a connection never dialed, a failed read or
// more bytes than any request, and the text is then empty.
@(private = "file")
wire_received :: proc(index: int) -> (text: string, complete: bool) {
	if index < 0 || index >= wire.dials {return "", false}
	// One byte beyond the longest request shows an overflow.
	buf, failed := make([]u8, WORKERS_REQUEST_MAX + 1, context.temp_allocator)
	if failed != nil {return "", false}
	total := 0
	for {
		got := wire_capture_read(wire.peers[index], buf[total:])
		if got < 0 {
			if posix.errno() == .EINTR {continue}
			return "", false
		}
		if got == 0 {return string(buf[:total]), true}
		if got >= len(buf) - total {return "", false}
		total += got
	}
}

@(private = "file")
expect_received :: proc(t: ^testing.T, index: int, want: string, loc := #caller_location) {
	text, complete := wire_received(index)
	testing.expectf(t, complete && text == want, "complete %v: %q, want %q", complete, text, want, loc = loc)
}

// The reply bytes of the real renderer, in the temporary allocator. A short
// buffer cuts the body off the end, which is not ok.
@(private = "file")
rendered :: proc(status: int, body: string) -> (string, bool) {
	out, failed := make([]u8, 4096, context.temp_allocator)
	if failed != nil || !strings.has_suffix(body, "}") {return "", false}
	reply := render_response(out, gate_reply(status, body), false)
	if !strings.has_suffix(reply, body) {return "", false}
	return reply, true
}

// A worker document in phase, framed by length or as one chunk.
@(private = "file")
reply_of :: proc(status: int, phase: ww.Phase, chunked := false) -> (string, bool) {
	text, failed := make([]u8, WORKERS_SNAPSHOT_MAX, context.temp_allocator)
	if failed != nil {return "", false}
	body := workers_document(text, {enabled = true, count = 3, phase = phase, generation = 1})
	if !strings.has_suffix(body, "}") {return "", false}
	if !chunked {return rendered(status, body)}
	reply := fmt.tprintf(
		"HTTP/1.1 %d Accepted\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n%x\r\n%s\r\n0\r\n\r\n",
		status, len(body), body,
	)
	if !strings.contains(reply, body) || !strings.has_suffix(reply, "\r\n0\r\n\r\n") {return "", false}
	return reply, true
}

@(private = "file")
bootstrap_reply :: proc() -> (string, bool) {
	buf, failed := make([]u8, lw.BOOTSTRAP_BUF, context.temp_allocator)
	if failed != nil {return "", false}
	body, ok := document(buf, {.Workflows, .Workers, .Workers_Write})
	if !ok {return "", false}
	return rendered(200, body)
}

@(private = "file")
Sent :: struct {
	command: Workers_Command,
	target:  Workers_Target,
	line:    string,
}

@(private = "file")
WRITE :: Sent{{verb = .Write, setting = {enabled = true, count = 3}}, .Write, "PUT /api/v1/settings/workers "}
@(private = "file")
START :: Sent{{verb = .Start}, .Start, "POST /api/v1/settings/workers/start "}
@(private = "file")
STOP :: Sent{{verb = .Stop}, .Stop, "POST /api/v1/settings/workers/stop "}

@(private = "file")
Shape :: struct {
	hold:     bool,
	boundary: int,
}

// One reply to one command, on a cold call and then bound to the session of
// that call. Each sends the command bytes exactly once. taken is what the
// client must have read of the reply, unless negative.
@(private = "file")
both_paths :: proc(t: ^testing.T, s: ^Workers_Session, bootstrap, reply: string, c: Sent, want: Workers_Fault, shape := Shape{}, taken := -1, loc := #caller_location) {
	expected: [WORKERS_REQUEST_MAX]u8
	request := workers_request(expected[:], c.target, 4100, "team", TOKEN, c.command.setting)
	if !testing.expect(t, strings.has_prefix(request, c.line), loc = loc) {return}
	for bound in ([2]bool{false, true}) {
		seen := workers_observation(s)
		if bound {
			testing.expect(t, seen != 0, loc = loc)
			wire_reset(reply)
		} else {
			workers_session_clear(s)
			wire_reset(reply, bootstrap)
		}
		wire.hold, wire.boundary = shape.hold, shape.boundary
		fault := workers_send_bound("unused", s, c.command, seen) if bound else workers_send("unused", s, c.command)
		testing.expectf(t, fault == want, "%v bound %v: %v, want %v", c.target, bound, fault, want, loc = loc)
		testing.expect_value(t, wire.attempts, 1 if bound else 2, loc = loc)
		if taken >= 0 {testing.expect_value(t, wire.taken, taken, loc = loc)}
		expect_received(t, wire.command - 1, request, loc = loc)
	}
}

@(private = "file")
pending_documents :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	wire_hooks(true)
	defer {
		wire_hooks(false)
		wire_close()
		fake = {}
	}
	fake = {port = 4100}
	bootstrap, booted := bootstrap_reply()
	if !testing.expect(t, booted) {return}
	s: Workers_Session
	defer workers_session_clear(&s)

	// Only Start leaves Starting behind and only Stop leaves Stopping.
	for c in ([3]Sent{WRITE, START, STOP}) {
		for phase in ([4]ww.Phase{.Starting, .Stopping, .Running, .Stopped}) {
			pending := (c.target == .Start && phase == .Starting) || (c.target == .Stop && phase == .Stopping)
			want := Workers_Fault.None if pending else Workers_Fault.Invalid_Reply
			accepted, made := reply_of(202, phase)
			if !testing.expect(t, made) {return}
			both_paths(t, &s, bootstrap, accepted, c, want)
		}
		completed, made := reply_of(200, .Stopped)
		if !testing.expect(t, made) {return}
		both_paths(t, &s, bootstrap, completed, c, .None)
	}

	// The framing of a matching pending reply, up to the end of the stream.
	Framed :: struct {
		command: Sent,
		phase:   ww.Phase,
	}
	for row in ([2]Framed{{START, .Starting}, {STOP, .Stopping}}) {
		for chunked in ([2]bool{false, true}) {
			reply, made := reply_of(202, row.phase, chunked)
			if !testing.expect(t, made) {return}
			surplus, join_failed := strings.concatenate({reply, "x"}, context.temp_allocator)
			if !testing.expect(t, join_failed == nil) {return}
			c := row.command
			both_paths(t, &s, bootstrap, reply, c, .None, taken = len(reply))
			both_paths(t, &s, bootstrap, surplus, c, .Invalid_Reply, taken = len(surplus))
			// The extra byte comes in the read after the one that ends the frame.
			both_paths(t, &s, bootstrap, surplus, c, .Invalid_Reply, {boundary = len(reply)}, len(surplus))
			// The peer keeps the stream open until the deadline.
			both_paths(t, &s, bootstrap, reply, c, .Timeout, {hold = true}, len(reply))
		}
	}

	pending, made := reply_of(202, .Starting)
	if !testing.expect(t, made && len(pending) > 4) {return}
	long, replaced := strings.replace(pending, "Content-Length: ", "Content-Length: 4", 1, context.temp_allocator)
	if !testing.expect(t, replaced && len(long) == len(pending) + 1) {return}
	partial, partial_made := rendered(202, `{"enabled":true}`)
	if !testing.expect(t, partial_made) {return}
	both_paths(t, &s, bootstrap, pending[:len(pending) - 4], START, .Invalid_Reply)
	both_paths(t, &s, bootstrap, long, START, .Invalid_Reply)
	both_paths(t, &s, bootstrap, partial, START, .Invalid_Reply)

	// A read is never pending.
	wire_reset(pending, bootstrap)
	workers_session_clear(&s)
	_, fault := workers_read("unused", &s)
	testing.expect_value(t, fault, Workers_Fault.Invalid_Reply)
	testing.expect_value(t, wire.attempts, 2)
}

@(private = "file")
one_budget :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	wire_hooks(true)
	defer {
		wire_hooks(false)
		wire_close()
		fake = {}
	}
	fake = {port = 4100}
	bootstrap, booted := bootstrap_reply()
	pending, pending_made := reply_of(202, .Starting)
	done, done_made := reply_of(200, .Running)
	if !testing.expect(t, booted && pending_made && done_made) {return}
	expected: [WORKERS_REQUEST_MAX]u8
	request := workers_request(expected[:], .Start, 4100, "team", TOKEN, {})
	if !testing.expect(t, len(request) > 5) {return}
	s: Workers_Session
	defer workers_session_clear(&s)

	// The budget ends after the bootstrap and an immediate connect.
	wire_reset(pending, bootstrap)
	wire.expire = true
	testing.expect_value(t, workers_send("unused", &s, {verb = .Start}), Workers_Fault.Timeout)
	testing.expect_value(t, wire.attempts, 2)
	testing.expect_value(t, wire.writes, 0)
	expect_received(t, 1, "")

	// A short and then interrupted write resumes at its suffix.
	wire_reset(pending, bootstrap)
	workers_session_clear(&s)
	wire.short = true
	testing.expect_value(t, workers_send("unused", &s, {verb = .Start}), Workers_Fault.None)
	expect_received(t, 1, request)
	testing.expect_value(t, wire.writes, 3)

	// A stalled write gets no fresh budget and nothing is replayed.
	wire_reset(pending, bootstrap)
	workers_session_clear(&s)
	wire.stall = true
	testing.expect_value(t, workers_send("unused", &s, {verb = .Start}), Workers_Fault.Timeout)
	testing.expect_value(t, wire.attempts, 2)
	testing.expect_value(t, wire.writes, 1)
	expect_received(t, 1, request[:5])

	Row :: struct {
		late:          Late,
		after:         time.Duration,
		reply:         string,
		want:          Workers_Fault,
		writes, reads: int,
		received:      string,
	}
	LIMIT :: WORKERS_CLIENT_LIMIT
	PAST :: WORKERS_CLIENT_LIMIT + time.Second
	rows := [?]Row {
		// Readiness at or past the limit starts no write and no read.
		{.Before_Write, LIMIT, pending, .Timeout, 0, 0, ""},
		{.Before_Write, PAST, pending, .Timeout, 0, 0, ""},
		{.Before_Suffix, LIMIT, pending, .Timeout, 1, 0, request[:5]},
		{.Before_Suffix, PAST, pending, .Timeout, 1, 0, request[:5]},
		{.Readable, LIMIT, pending, .Timeout, 1, 0, request},
		{.Readable, PAST, pending, .Timeout, 1, 0, request},
		// A last read that ends at the limit does not count.
		{.Data, 0, done, .Timeout, 1, 1, request},
		{.Data, 0, pending, .Timeout, 1, 1, request},
		{.End, 0, pending, .Timeout, 1, 2, request},
		{.Just_In_Time, 0, done, .None, 1, 1, request},
		{.Just_In_Time, 0, pending, .None, 1, 2, request},
	}
	for row in rows {
		wire_reset(row.reply, bootstrap)
		workers_session_clear(&s)
		wire.late, wire.after = row.late, row.after
		fault := workers_send("unused", &s, {verb = .Start})
		testing.expectf(t, fault == row.want, "%v at %v: %v", row.late, row.after, fault)
		testing.expectf(t, wire.writes == row.writes && wire.reads == row.reads, "%v: %v writes, %v reads", row.late, wire.writes, wire.reads)
		testing.expect_value(t, wire.attempts, 2)
		expect_received(t, 1, row.received)
	}
	captures_keep_their_status(t, &s, bootstrap, pending, request)
}

// A capture with a further byte or a failed read is never a clean request.
@(private = "file")
captures_keep_their_status :: proc(t: ^testing.T, s: ^Workers_Session, bootstrap, reply, request: string) {
	Row :: struct {
		extra:    bool,
		capture:  Capture_Fault,
		complete: bool,
		suffix:   string, // after the request, when complete
	}
	for row in ([4]Row {
		{false, .None, true, ""},
		{false, .Interrupted, true, ""},
		{true, .None, true, "x"},
		{false, .Error, false, ""},
	}) {
		wire_reset(reply, bootstrap)
		workers_session_clear(s)
		wire.extra, wire.capture = row.extra, row.capture
		testing.expect_value(t, workers_send("unused", s, {verb = .Start}), Workers_Fault.None)
		text, complete := wire_received(1)
		testing.expect_value(t, complete, row.complete)
		if row.complete {
			testing.expect_value(t, len(text), len(request) + len(row.suffix))
			testing.expect(t, strings.has_prefix(text, request) && strings.has_suffix(text, row.suffix))
			testing.expect_value(t, text == request, !row.extra)
		} else {
			testing.expect_value(t, text, "")
		}
	}

	// An empty capture is complete only when its end was read.
	wire_reset(reply, bootstrap)
	workers_session_clear(s)
	wire.expire = true
	testing.expect_value(t, workers_send("unused", s, {verb = .Start}), Workers_Fault.Timeout)
	wire.capture, wire.captures = .Error, 1
	_, ended := wire_received(1)
	testing.expect(t, !ended)

	// The reset closes both peers that were dialed.
	peers := wire.peers
	testing.expect_value(t, wire.dials, 2)
	wire_reset("")
	for peer in peers {
		closed: posix.stat_t
		testing.expect_value(t, posix.fstat(peer, &closed), posix.result.FAIL)
	}
	_, dialed := wire_received(0)
	testing.expect(t, !dialed)

	// The setup of the command is refused: nothing is written or captured.
	wire_reset(reply, bootstrap)
	workers_session_clear(s)
	wire.refuse = 2
	testing.expect_value(t, workers_send("unused", s, {verb = .Start}), Workers_Fault.Not_Running)
	testing.expect(t, wire.refused)
	testing.expect_value(t, wire.attempts, 2)
	testing.expect_value(t, wire.writes, 0)
	if !testing.expect_value(t, wire.dials, 1) {return}
	text, complete := wire_received(1)
	testing.expect(t, text == "" && !complete)
	acquired := wire.peers[0]
	wire_reset("")
	closed: posix.stat_t
	testing.expect_value(t, posix.fstat(acquired, &closed), posix.result.FAIL)
}
