#+test
#+build darwin
package webhost

import "core:strings"
import "core:testing"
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
		err:     Probe_Error,
		status:  int,
		read:    Workers_Fault,
		command: Workers_Fault,
		stale:   bool,
	}
	cases := [?]Case {
		{.None, 200, .None, .None, false},
		{.Invalid_Response, 202, .Invalid_Reply, .None, false},
		{.Invalid_Response, 200, .Invalid_Reply, .Invalid_Reply, false},
		{.Refused, 0, .Not_Running, .Not_Running, false},
		{.Timeout, 0, .Timeout, .Timeout, false},
		{.Status, 401, .Refused, .Refused, true},
		{.Status, 403, .Refused, .Refused, true},
		{.Status, 404, .Refused, .Refused, true},
		{.Status, 409, .Conflict, .Conflict, false},
		{.Status, 503, .Unavailable, .Unavailable, false},
		{.Status, 500, .Invalid_Reply, .Invalid_Reply, false},
		{.State, 0, .Invalid_Reply, .Invalid_Reply, false},
		{.Out_Of_Memory, 0, .Invalid_Reply, .Invalid_Reply, false},
	}
	for c in cases {
		fault, stale := workers_fault_of(c.err, c.status, false)
		testing.expectf(t, fault == c.read && stale == c.stale, "read %v %v: %v", c.err, c.status, fault)
		fault, stale = workers_fault_of(c.err, c.status, true)
		testing.expectf(t, fault == c.command && stale == c.stale, "command %v %v: %v", c.err, c.status, fault)
	}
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
}
