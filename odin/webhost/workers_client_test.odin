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
