#+test
#+build darwin
package webhost

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import lw "../localweb"
import wg "../webgraphql"

@(private = "file")
DOC :: Browser_Document{
	"<!doctype html>\n<title>Console fixture · local</title>\n<style>body{color:green}</style><script></script>\n",
	"sha256-47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=",
	"sha256-N0UkUL/Sf88/FQj7pihopUaI2rfuaJAoRYFutBQygRk=",
}
@(private = "file")
NAV :: "Sec-Fetch-Mode: navigate\r\nSec-Fetch-Dest: document\r\nSec-Fetch-Site: none\r\n"
@(private = "file")
ROOT :: "GET / HTTP/1.1\r\nHost: 127.0.0.1:4100\r\n"
@(private = "file")
CONTINUE :: "HTTP/1.1 100 Continue\r\n\r\n"
@(private = "file")
EMPTY_CHUNK :: "0\r\n\r\n"

@(private)
Private_Scratch_Dir :: struct {
	path: [posix.PATH_MAX]u8,
	root: string, // borrows path until cleanup
	created: bool,
}

@(private)
private_scratch_open :: proc(t: ^testing.T, dir: ^Private_Scratch_Dir) -> bool {
	base := posix.getenv("TMPDIR")
	if base == nil || string(base) == "" {base = "/tmp"}
	template: [posix.PATH_MAX]u8
	pattern := fmt.bprintf(template[:len(template) - 1], "%s/noko-auth-status.XXXXXXXX", string(base))
	if !testing.expect(t, len(pattern) < len(template) - 1, "scratch directory template too long") {return false}
	if !testing.expect(t, posix.mkdtemp(&template[0]) != nil, "create private scratch directory") {return false}
	raw_path := cstring(&template[0])
	defer if !dir.created {testing.expect(t, os.remove_all(string(raw_path)) == nil)}

	// The account store walks from / without following symlinks.
	if !testing.expect(t, posix.realpath(raw_path, raw_data(dir.path[:])) != nil, "resolve private scratch directory") {return false}
	root := string(cstring(&dir.path[0]))
	if !testing.expect(t, len(root) <= 1000, "scratch directory exceeds account store path limit") {return false}
	dir.root = root
	dir.created = true
	return true
}

@(private)
private_scratch_close :: proc(t: ^testing.T, dir: ^Private_Scratch_Dir) {
	if dir.created {
		testing.expect(t, os.remove_all(dir.root) == nil)
		dir.created = false
	}
}

@(private = "file")
expected_document :: proc(doc: Browser_Document) -> string {
	return fmt.tprintf(
		"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\n" +
		"Connection: close\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\nCache-Control: no-store\r\n" +
		"Content-Security-Policy: default-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'; object-src 'none'; connect-src 'self'; script-src '%s'; style-src '%s'\r\n\r\n%s",
		len(doc.body), doc.script_csp, doc.style_csp, doc.body,
	)
}

@(private = "file")
expect_browser_json :: proc(t: ^testing.T, raw: string, status: int, body: string, loc := #caller_location) {
	head := head_end(transmute([]u8)raw)
	if !testing.expectf(t, head >= 0, "missing response for %d: %q", status, raw, loc = loc) {return}
	testing.expect(t, strings.has_prefix(raw, fmt.tprintf("HTTP/1.1 %d ", status)), raw, loc = loc)
	testing.expect(t, strings.contains(raw[:head], "\r\nContent-Type: application/json\r\n"), raw, loc = loc)
	testing.expect(t, !strings.contains(raw[:head], "Content-Security-Policy:"), raw, loc = loc)
	testing.expect_value(t, raw[head:], body, loc = loc)
}

// A real nonblocking socket pair drives the serving connection's reader and
// writer with reproducible read boundaries. The caller releases both ends.
@(private = "file")
browser_pair :: proc(t: ^testing.T, allocator := context.allocator, loopback := true) -> (^Connection, net.TCP_Socket) {
	fds: [2]posix.FD
	if !testing.expect(t, posix.socketpair(.UNIX, .STREAM, posix.Protocol(0), &fds) == .OK) {return nil, {}}
	server, peer := net.TCP_Socket(fds[0]), net.TCP_Socket(fds[1])
	conn, err := new(Connection, allocator)
	if !testing.expect(t, err == nil && conn != nil) {
		net.close(server)
		net.close(peer)
		return nil, {}
	}
	conn.socket, conn.loopback, conn.started = server, loopback, deadline_now()
	if !testing.expect(t, net.set_blocking(server, false) == nil && net.set_blocking(peer, false) == nil) {
		release(conn, allocator)
		net.close(peer)
		return nil, {}
	}
	return conn, peer
}

@(private = "file")
browser_send_all :: proc(socket: net.TCP_Socket, request: string) -> bool {
	left := transmute([]u8)request
	for len(left) > 0 {
		n := posix.send(posix.FD(socket), raw_data(left), uint(len(left)), {.NOSIGNAL})
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return false}
		left = left[int(n):]
	}
	return true
}

// For nonblocking pairs a would-block read delimits the available fragment.
// The public TCP test separately requires orderly EOF with the complete frame.
@(private = "file")
browser_receive :: proc(socket: net.TCP_Socket, into: []u8) -> (used: int, eof: bool) {
	for used < len(into) {
		n, err := net.recv_tcp(socket, into[used:])
		if err == .Interrupted {continue}
		if err != nil {return used, false}
		if n == 0 {return used, true}
		used += n
	}
	return used, false
}

@(test)
browser_transport_preserves_admission_and_route_priority :: proc(t: ^testing.T) {
	Case :: struct {
		line, headers: string,
		status: int,
		body: string,
	}
	NOT_FOUND :: `{"error":"not_found"}`
	WRONG_HOST :: `{"error":"invalid_host"}`
	BAD_PATH :: `{"error":"invalid_path"}`
	LARGE :: `{"error":"body_too_large"}`
	METHOD :: `{"error":"method_not_allowed"}`
	host := Host{port = 4100, browser = DOC, allocator = context.allocator}
	for row in ([]Case{
		{ROOT, "", 404, NOT_FOUND},
		{ROOT, NAV + "Sec-Fetch-Mode: navigate\r\n", 404, NOT_FOUND},
		{ROOT, "Sec-Fetch-Mode: cors\r\nSec-Fetch-Dest: iframe\r\nSec-Fetch-Site: cross-site\r\n", 404, NOT_FOUND},
		{ROOT, NAV + "Origin: http://localhost:4100\r\n", 404, NOT_FOUND},
		{ROOT, NAV + "Origin: http://127.0.0.1:4100\r\nOrigin: null\r\n", 403, `{"error":"invalid_origin"}`},
		{ROOT, NAV + "Host: 127.0.0.1:4100\r\nContent-Length: 1\r\n", 403, WRONG_HOST},
		{"GET / HTTP/1.1\r\nHost: 127.0.0.1:4101\r\n", NAV, 403, WRONG_HOST},
		{"GET / HTTP/1.1\r\nHost: localhost:4100\r\n", NAV, 404, NOT_FOUND},
		{"HEAD / HTTP/1.1\r\nHost: 127.0.0.1:4100\r\n", NAV, 404, ""},
		{"POST / HTTP/1.1\r\nHost: 127.0.0.1:4100\r\n", NAV + "Content-Length: 1\r\nExpect: 100-continue\r\n", 405, METHOD},
		{"GET /? HTTP/1.1\r\nHost: 127.0.0.1:4100\r\n", NAV, 404, NOT_FOUND},
		{"GET /favicon.ico HTTP/1.1\r\nHost: 127.0.0.1:4100\r\n", NAV, 404, NOT_FOUND},
		{"GET /%2f HTTP/1.1\r\nHost: 127.0.0.1:4100\r\n", NAV, 400, BAD_PATH},
		{"GET /../ HTTP/1.1\r\nHost: 127.0.0.1:4100\r\n", NAV, 400, BAD_PATH},
		{"GET /graphql HTTP/1.1\r\nHost: 127.0.0.1:4100\r\n", NAV, 405, METHOD},
		{"GET /api/v1/auth/status HTTP/1.1\r\nHost: 127.0.0.1:4100\r\n", NAV, 503, `{"error":{"code":"service_unavailable","message":"service_unavailable"}}`},
		{"GET /api/v1/not-a-route HTTP/1.1\r\nHost: 127.0.0.1:4100\r\n", NAV, 404, `{"error":{"code":"not_found","message":"Unknown API route"},"revision":2}`},
		{"GET /healthz HTTP/1.1\r\nHost: 127.0.0.1:4100\r\n", NAV, 200, `{"serviceName":"noko"}`},
		{ROOT, NAV + "X-Noko-Profile: default\r\nX-Riela-Profile: default\r\n", 403, `{"error":"invalid_profile"}`},
		{ROOT, NAV + "Authorization: Basic YQ==\r\n", 401, `{"error":"invalid_bearer"}`},
		{ROOT, NAV + "Authorization: Basic YQ==\r\nContent-Length: 1\r\nExpect: 100-continue\r\n", 413, LARGE},
		{ROOT, NAV + "Content-Length: 0\r\nContent-Length: 1\r\n", 400, `{"error":"invalid_request"}`},
		{ROOT, NAV + "Content-Length: 0\r\nTransfer-Encoding: chunked\r\n", 400, `{"error":"invalid_request"}`},
	}) {
		conn, peer := browser_pair(t)
		if conn == nil {return}
		defer net.close(peer)
		defer release(conn, context.allocator)
		if !testing.expect(t, browser_send_all(peer, fmt.tprintf("%s%s\r\n", row.line, row.headers))) {return}
		testing.expect(t, advance(&host, conn))
		testing.expect(t, conn.out == nil)
		raw: [BROWSER_FRAME_MAX]u8
		n, _ := browser_receive(peer, raw[:])
		expect_browser_json(t, string(raw[:n]), row.status, row.body)
	}

	conn, peer := browser_pair(t, loopback = false)
	if conn == nil {return}
	defer net.close(peer)
	defer release(conn, context.allocator)
	if !testing.expect(t, browser_send_all(peer, ROOT + NAV + "\r\n")) {return}
	testing.expect(t, advance(&host, conn))
	raw: [1024]u8
	n, _ := browser_receive(peer, raw[:])
	expect_browser_json(t, string(raw[:n]), 403, WRONG_HOST)
}

@(test)
browser_transport_waits_for_terminal_zero_body :: proc(t: ^testing.T) {
	host := Host{port = 4100, browser = DOC, allocator = context.allocator}
	CHUNK :: "Transfer-Encoding: chunked\r\n"
	Case :: struct {
		after_nav, buffered, later: string,
		wait, interim, close_write: bool,
		status: int,
		body: string,
	}
	BAD :: `{"error":"invalid_request_body"}`
	for row in ([]Case{
		{"Content-Length: 0\r\nExpect: 100-continue\r\n", "", "", false, false, false, 200, ""},
		{"Origin: http://127.0.0.1:4100\r\n", "", "", false, false, false, 200, ""},
		{CHUNK, EMPTY_CHUNK, "", false, false, false, 200, ""},
		{CHUNK + "Expect: 100-continue\r\n", "", EMPTY_CHUNK, true, true, false, 200, ""},
		{CHUNK + "Expect: 100-continue\r\n", "0\r\n\r", "\n", true, false, false, 200, ""},
		{CHUNK, "0\r\nX-Fixture: yes\r\n", "\r\n", true, false, false, 200, ""},
		{CHUNK, "", "1\r\nx\r\n0\r\n\r\n", true, false, false, 413, `{"error":"body_too_large"}`},
		{CHUNK, "", "no\r\n\r\n", true, false, false, 400, BAD},
		{CHUNK, "0\r\n\r", "", true, false, true, 400, BAD},
		{CHUNK, "", EMPTY_CHUNK + ROOT + "\r\n", true, false, false, 400, BAD},
		{"Content-Length: 0\r\n", ROOT + "\r\n", "", false, false, false, 400, BAD},
		{"", "x", "", false, false, false, 400, BAD},
	}) {
		conn, peer := browser_pair(t)
		if conn == nil {return}
		defer net.close(peer)
		defer release(conn, context.allocator)
		req := fmt.tprintf("%s%s%s\r\n%s", ROOT, NAV, row.after_nav, row.buffered)
		if !testing.expect(t, browser_send_all(peer, req)) {return}
		done := advance(&host, conn)
		raw: [BROWSER_FRAME_MAX]u8
		if row.wait {
			testing.expect(t, !done && conn.phase == .Body && conn.out == nil)
			n, _ := browser_receive(peer, raw[:])
			testing.expect_value(t, string(raw[:n]), CONTINUE if row.interim else "")
			if row.close_write {
				if !testing.expect(t, net.shutdown(peer, .Send) == nil) {return}
			} else if !testing.expect(t, browser_send_all(peer, row.later)) {return}
			done = advance(&host, conn)
		}
		testing.expect(t, done)
		testing.expect(t, conn.body == nil)
		n, _ := browser_receive(peer, raw[:])
		reply := string(raw[:n])
		if row.status == 200 {
			testing.expect(t, reply == expected_document(DOC))
		} else {
			testing.expect(t, conn.out == nil)
			expect_browser_json(t, reply, row.status, row.body)
		}
	}
}

@(test)
browser_transport_checks_encoding_capacity :: proc(t: ^testing.T) {
	payload: [BROWSER_BODY_MAX + 1]u8
	for &b in payload {b = 'x'}
	doc := Browser_Document{string(payload[:BROWSER_BODY_MAX]), DOC.script_csp, DOC.style_csp}
	expected := expected_document(doc)
	raw: [BROWSER_FRAME_MAX]u8
	if !testing.expect(t, len(expected) <= len(raw)) {return}
	testing.expect(t, head_end(transmute([]u8)expected) <= BROWSER_HEAD_MAX)
	n, ok := encode_browser(raw[:len(expected)], doc)
	testing.expect(t, ok && n == len(expected) && string(raw[:n]) == expected)
	n, ok = encode_browser(raw[:len(expected) - 1], doc)
	testing.expect(t, !ok && n == 0)
	doc.body = string(payload[:])
	n, ok = encode_browser(raw[:], doc)
	testing.expect(t, !ok && n == 0)
}

@(private = "file")
Frame_Audit :: struct {
	backing: mem.Allocator,
	fail: bool,
	frame: rawptr,
	allocations, frees: int,
	wiped: bool,
}

@(private = "file")
frame_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	audit := (^Frame_Audit)(data)
	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && size == BROWSER_FRAME_MAX {
		audit.allocations += 1
		if audit.fail {return nil, .Out_Of_Memory}
		frame, err := audit.backing.procedure(audit.backing.data, mode, size, alignment, old_memory, old_size, loc)
		audit.frame = raw_data(frame)
		return frame, err
	}
	if mode == .Free && old_memory != nil && old_memory == audit.frame {
		audit.frees += 1
		audit.wiped = true
		for b in (^[BROWSER_FRAME_MAX]u8)(old_memory)^ {
			if b != 0 {audit.wiped = false; break}
		}
		audit.frame = nil
	}
	return audit.backing.procedure(audit.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
browser_transport_fails_before_publication_and_recovers :: proc(t: ^testing.T) {
	for fail_alloc in ([?]bool{true, false}) {
		audit := Frame_Audit{backing = context.allocator, fail = fail_alloc}
		a := mem.Allocator{frame_allocator, &audit}
		host := Host{port = 4100, browser = DOC, allocator = a}
		if !fail_alloc {host.browser.script_csp = "sha256-'\r\nX-Injected: yes"}
		conn, peer := browser_pair(t, a)
		if conn == nil {return}
		defer net.close(peer)
		defer release(conn, a)
		if !testing.expect(t, browser_send_all(peer, ROOT + NAV + "\r\n")) {return}
		testing.expect(t, advance(&host, conn))
		raw: [BROWSER_FRAME_MAX + 1]u8
		n, eof := browser_receive(peer, raw[:])
		expect_browser_json(t, string(raw[:n]), 503, `{"error":"unavailable"}`)
		testing.expect(t, eof && strings.contains(string(raw[:n]), "\r\nCache-Control: no-store\r\n"))
		testing.expect(t, conn.out == nil && conn.phase != .Reply)
		testing.expect_value(t, audit.allocations, 1)
		testing.expect_value(t, audit.frees, 0 if fail_alloc else 1)
		if !fail_alloc {testing.expect(t, audit.wiped)}

		host.browser, audit.fail = DOC, false
		next, client := browser_pair(t, a)
		if next == nil {return}
		defer net.close(client)
		if !testing.expect(t, browser_send_all(client, ROOT + NAV + "\r\n")) {
			release(next, a)
			return
		}
		testing.expect(t, advance(&host, next))
		n, eof = browser_receive(client, raw[:])
		testing.expect(t, eof && string(raw[:n]) == expected_document(DOC))
		release(next, a)
		testing.expect_value(t, audit.allocations, 2)
		testing.expect_value(t, audit.frees, 1 if fail_alloc else 2)
		testing.expect(t, audit.frame == nil && audit.wiped)
	}
}

@(private = "file", thread_local)
browser_tick: time.Tick
@(private = "file", thread_local)
browser_send_attempts: int
@(private = "file", thread_local)
browser_send_blocked: bool

@(private = "file")
browser_test_tick :: proc() -> time.Tick {return browser_tick}

@(private = "file")
browser_scheduled_send :: proc(socket: net.TCP_Socket, remaining: []u8) -> int {
	browser_send_attempts += 1
	if browser_send_attempts == 2 {
		posix.set_errno(.EINTR)
		return -1
	}
	// SO_SNDBUF does not guarantee where an AF_UNIX write will stall. Schedule
	// the would-block result after a real prefix, then resume real writes.
	if browser_send_attempts > 2 && browser_send_blocked {
		posix.set_errno(.EAGAIN)
		return -1
	}
	piece := remaining[:min(len(remaining), 1024)]
	return int(posix.send(posix.FD(socket), raw_data(piece), uint(len(piece)), {.NOSIGNAL}))
}

@(test)
browser_transport_resumes_partial_send_and_bounds_stalls :: proc(t: ^testing.T) {
	payload: [BROWSER_BODY_MAX]u8
	for &b in payload {b = 'v'}
	test_clock = browser_test_tick
	defer test_clock = nil
	saved_stop := intrinsics.atomic_load(&stop_requested)
	intrinsics.atomic_store(&stop_requested, 0)
	defer intrinsics.atomic_store(&stop_requested, saved_stop)
	Outcome :: enum { Drain, Expire, Peer_Closed }
	for outcome in ([?]Outcome{.Drain, .Expire, .Peer_Closed}) {
		browser_tick = time.tick_now()
		audit := Frame_Audit{backing = context.allocator}
		a := mem.Allocator{frame_allocator, &audit}
		host := Host{port = 4100, browser = {string(payload[:]), DOC.script_csp, DOC.style_csp}, allocator = a}
		conn, peer := browser_pair(t, a)
		if conn == nil {return}
		open := true
		defer if open {net.close(peer)}
		defer if conn != nil {release(conn, a)}
		if !testing.expect(t, net.set_option(conn.socket, .Send_Buffer_Size, 2048) == nil) {return}
		if !testing.expect(t, browser_send_all(peer, ROOT + NAV + "\r\n")) {return}
		// A request completing near its read deadline gets an independent send
		// budget. A real prefix, EINTR and backpressure leave the frame owned here.
		browser_tick = time.tick_add(conn.started, (lw.READ_LIMIT_MS - 1) * time.Millisecond)
		browser_send_attempts = 0
		browser_send_blocked = true
		test_reply_send = browser_scheduled_send
		defer test_reply_send = nil
		if !testing.expect(t, !advance(&host, conn)) {return}
		testing.expect_value(t, browser_send_attempts, 3)
		if !testing.expect(t, conn.phase == .Reply && conn.sent > 0 && conn.sent < conn.out_len) {return}
		written := conn.sent
		testing.expect_value(t, audit.allocations, 1)
		testing.expect_value(t, audit.frees, 0)
		WRITE_BUDGET :: 5 * time.Second
		browser_tick = time.tick_add(conn.staged, WRITE_BUDGET - time.Nanosecond)
		testing.expect(t, !connection_expired(conn))
		testing.expect(t, !advance(&host, conn))
		testing.expect_value(t, conn.sent, written)
		browser_send_blocked = false
		switch outcome {
		case .Drain:
			raw: [BROWSER_FRAME_MAX + 1]u8
			used := 0
			for _ in 0 ..< 32 {
				n, _ := browser_receive(peer, raw[used:])
				used += n
				if advance(&host, conn) {break}
				if !testing.expect(t, n > 0) {return}
			}
			n, eof := browser_receive(peer, raw[used:])
			testing.expect(t, eof && string(raw[:used + n]) == expected_document(host.browser))
		case .Expire:
			browser_tick = time.tick_add(conn.staged, WRITE_BUDGET)
			testing.expect(t, connection_expired(conn))
			// Make the peer writable again before the expiry check. A stale
			// readiness event may not deliver the rest of an expired response.
			raw: [BROWSER_FRAME_MAX + 1]u8
			n, _ := browser_receive(peer, raw[:])
			testing.expect_value(t, n, written)
			testing.expect(t, advance(&host, conn))
			testing.expect_value(t, conn.sent, written)
			release(conn, a)
			conn = nil
			extra, eof := browser_receive(peer, raw[n:])
			testing.expect(t, eof && extra == 0)
			expect := expected_document(host.browser)
			testing.expect(t, n <= len(expect) && string(raw[:n]) == expect[:n])
		case .Peer_Closed:
			net.close(peer)
			open = false
			testing.expect(t, advance(&host, conn))
			testing.expect_value(t, conn.sent, written)
		}
		if conn != nil {
			release(conn, a)
			conn = nil
		}
		testing.expect_value(t, audit.allocations, 1)
		testing.expect_value(t, audit.frees, 1)
		testing.expect(t, audit.wiped)
	}
}

@(test)
browser_transport_refuses_a_late_terminal_chunk :: proc(t: ^testing.T) {
	browser_tick = time.tick_now()
	test_clock = browser_test_tick
	defer test_clock = nil
	conn, peer := browser_pair(t)
	if conn == nil {return}
	defer net.close(peer)
	defer release(conn, context.allocator)
	host := Host{port = 4100, browser = DOC, allocator = context.allocator}
	if !testing.expect(t, browser_send_all(peer, ROOT + NAV + "Transfer-Encoding: chunked\r\n\r\n0\r\n\r")) {return}
	testing.expect(t, !advance(&host, conn))
	if !testing.expect(t, browser_send_all(peer, "\n")) {return}
	browser_tick = time.tick_add(conn.started, lw.READ_LIMIT_MS * time.Millisecond)
	testing.expect(t, advance(&host, conn))
	raw: [1024]u8
	n, _ := browser_receive(peer, raw[:])
	expect_browser_json(t, string(raw[:n]), 408, `{"error":"read_timeout"}`)
	testing.expect(t, conn.out == nil)
}

@(private = "file")
Browser_Journey :: struct {
	home: string,
	port: u16,
	interrupt: bool,
	client: ^thread.Thread,
	reply: [BROWSER_FRAME_MAX + 1]u8,
	used: int,
	eof: bool,
	graph_error: Probe_Error,
	graph_status: int,
	graph_body_matches: bool,
}

@(private = "file", thread_local)
browser_journey: ^Browser_Journey

@(private = "file")
browser_journey_client :: proc(job: ^Browser_Journey) {
	defer on_stop(.SIGTERM)
	socket, err := dial_loopback(job.port, time.tick_now())
	if err != .None {return}
	defer net.close(socket)
	if net.set_blocking(socket, true) != nil ||
	   net.set_option(socket, .Receive_Timeout, 3 * time.Second) != nil ||
	   net.set_option(socket, .Send_Timeout, 3 * time.Second) != nil {return}
	req_buf: [256]u8
	req := fmt.bprintf(req_buf[:], "GET / HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n%s\r\n", job.port, NAV)
	if !browser_send_all(socket, req) {return}
	job.used, job.eof = browser_receive(socket, job.reply[:])
	if !job.interrupt && job.eof {
		body, status, probe_err := probe(job.home, .Graphql)
		defer delete(body)
		job.graph_error, job.graph_status = probe_err, status
		expected_body: [BROWSER_GRAPH_BODY_MAX]u8
		job.graph_body_matches = string(body) == browser_graph_body(expected_body[:], job.port)
	}
}

@(private = "file")
browser_announce :: proc(line: string) -> bool {
	job := browser_journey
	address := strings.trim_suffix(strings.trim_prefix(line, "http://127.0.0.1:"), "\n")
	port, valid := strconv.parse_int(address)
	if !valid || port <= 0 || port > 65535 {return false}
	job.port = u16(port)
	// lifetime: the fixture joins the client before reading or releasing job.
	job.client = thread.create_and_start_with_poly_data(job, browser_journey_client)
	return job.client != nil
}

@(private = "file")
browser_graph_limit :: proc() -> int {return 1024}

@(private = "file")
BROWSER_GRAPH_PREFIX :: `{"data":{"webProbe":{"port":`
@(private = "file")
BROWSER_GRAPH_SUFFIX :: `,"instanceStore":false,"instances":null}}}`
@(private = "file")
BROWSER_GRAPH_BODY_MAX :: len(BROWSER_GRAPH_PREFIX) + 5 + len(BROWSER_GRAPH_SUFFIX)

// The result borrows buf. Pass JSON braces as data because fmt interprets
// braces in the format string as formatting directives.
@(private = "file")
browser_graph_body :: proc(buf: []u8, port: u16) -> string {
	return fmt.bprintf(buf, "%s%d%s", BROWSER_GRAPH_PREFIX, port, BROWSER_GRAPH_SUFFIX)
}

@(test)
browser_graph_fixture_matches_probe_contract :: proc(t: ^testing.T) {
	buf: [BROWSER_GRAPH_BODY_MAX]u8
	port :: max(u16)
	body := browser_graph_body(buf[:], port)
	testing.expect_value(t, body, `{"data":{"webProbe":{"port":65535,"instanceStore":false,"instances":null}}}`)
	testing.expect(t, wg.probe_valid(body, port))
}

@(private = "file")
browser_graph_answer :: proc(req: ^Graphql_Request, allocator: mem.Allocator) -> ([]u8, bool) {
	(^int)(req.ctx)^ += 1
	if req.profile != "default" || string(req.body) != wg.PROBE_REQUEST ||
	   req.attempt.phase != .Dispatched || req.attempt.received != u64(len(wg.PROBE_REQUEST)) {return nil, false}
	buf: [BROWSER_GRAPH_BODY_MAX]u8
	json := browser_graph_body(buf[:], req.port)
	body, err := make([]u8, len(json), allocator)
	if err != nil {return nil, false}
	copy(body, json)
	return body, true
}

@(private = "file")
browser_stop_after_prefix :: proc(socket: net.TCP_Socket, remaining: []u8) -> int {
	prefix := remaining[:min(128, len(remaining))]
	n := posix.send(posix.FD(socket), raw_data(prefix), uint(len(prefix)), {.NOSIGNAL})
	if n > 0 {on_stop(.SIGTERM)}
	return int(n)
}

@(test)
browser_public_serve_mount_and_shutdown :: proc(t: ^testing.T) {
	base := posix.getenv("TMPDIR")
	if base == nil {base = "/tmp"}
	path: [posix.PATH_MAX]u8
	pattern := fmt.bprintf(path[:len(path) - 1], "%s/noko-browser.XXXXXXXX", string(base))
	if !testing.expect(t, len(pattern) < len(path) - 1 && posix.mkdtemp(&path[0]) != nil) {return}
	home := string(cstring(&path[0]))
	defer testing.expect(t, os.remove_all(home) == nil)
	signals := [?]posix.Signal{.SIGPIPE, .SIGINT, .SIGTERM}
	before: [len(signals)]posix.sigaction_t
	for sig, i in signals {
		if !testing.expect(t, posix.sigaction(sig, nil, &before[i]) == .OK) {return}
	}
	defer for sig, i in signals {_ = posix.sigaction(sig, &before[i], nil)}
	saved_stop := intrinsics.atomic_load(&stop_requested)
	defer intrinsics.atomic_store(&stop_requested, saved_stop)

	for mode in 0 ..< 3 {
		job := Browser_Journey{home = home, interrupt = mode == 2}
		browser_journey = &job
		defer browser_journey = nil
		calls := 0
		graph := Graphql{handle = browser_graph_answer, limit = browser_graph_limit, ctx = &calls}
		if job.interrupt {test_reply_send = browser_stop_after_prefix}
		defer test_reply_send = nil
		doc := DOC if mode != 0 else Browser_Document{}
		result := serve(home, "default", 0, browser_announce, graphql = graph, browser = doc)
		if job.client != nil {thread.destroy(job.client)}
		if !testing.expect_value(t, result, Serve_Error.None) {return}
		if !testing.expect(t, job.client != nil && job.eof) {return}
		raw := string(job.reply[:job.used])
		switch mode {
		case 0: expect_browser_json(t, raw, 404, `{"error":"not_found"}`)
		case 1: testing.expect(t, raw == expected_document(DOC))
		case 2:
			expect := expected_document(DOC)
			testing.expect(t, len(raw) > 0 && len(raw) < len(expect) && strings.has_prefix(expect, raw))
		}
		if !job.interrupt {
			testing.expectf(t, job.graph_error == .None && job.graph_status == 200,
				"mode %d: GraphQL probe %v, status %d, %d callbacks", mode, job.graph_error, job.graph_status, calls)
			testing.expect_value(t, calls, 1)
			testing.expect(t, job.graph_body_matches)
		}
		_, published := read_port(home)
		testing.expect(t, !published)
		socket, dial_err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = int(job.port)})
		if dial_err == nil {net.close(socket)}
		testing.expect(t, dial_err != nil)
	}
}
