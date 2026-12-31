#+build darwin
// Package webhost owns private state, profile reads, clock, entropy, signals,
// the loopback listener and the probe client. One thread polls every socket, so
// cancellation reaches all outstanding work at once.
package webhost

import "base:intrinsics"
import "core:mem"
import "core:net"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "../../vendor/odin-graphql/graphql/transport"
import lw "../localweb"
import "../envlive"
import ins "../instances"
import wr "../webreads"
import wa "../webactions"
import we "../webeditor"
import ww "../webworkers"
import wc "../webconfig"
import wl "../webauth/local"

Serve_Error :: enum u8 {
	None,
	State, // private state or profile scope is unusable
	Entropy,
	Bind,
	Publish,
	Announce,
	Listener,
	Cleanup,
	Control, // the private control socket cannot be owned
	Console, // a console grant cannot be validated
	Workers, // the local worker pool cannot be allocated
	Configuration, // the configuration grant cannot be validated
	Auth, // the passkey store or session database cannot be opened
	Settings, // the private settings store cannot be opened
	Device, // the device authorization store cannot be opened
}

// Receives the readiness line once, after publication.
Announce_Proc :: #type proc(line: string) -> bool

// An optional static document and its SHA-256 CSP tokens. The strings
// are borrowed for the duration of serve. The zero value leaves it unmounted.
Browser_Document :: struct {
	body, script_csp, style_csp: string,
}

@(private)
MAX_CONNECTIONS :: 128
@(private)
BACKOFF :: 50 * time.Millisecond
// A staged editor or browser reply has this long to drain.
@(private)
STAGED_SEND_LIMIT :: 5 * time.Second
// Room for the status line and headers around a staged editor body.
@(private)
RESPONSE_HEAD_MAX :: 512
@(private)
UNAVAILABLE :: `{"error":"unavailable"}`
@(private)
INVALID_BODY :: `{"error":"invalid_request_body"}`

@(private)
stop_requested: i32

@(private)
on_stop :: proc "c" (sig: posix.Signal) {
	intrinsics.atomic_store(&stop_requested, 1)
}

// The quota launcher arms shutdown before reading the inherited pipe. serve
// carries the same latch through bind, dispatch and teardown in that mode.
serve_stop_arm :: proc() -> bool {
	intrinsics.atomic_store(&stop_requested, 0)
	ignore := cast(proc "c" (posix.Signal))posix.SIG_IGN
	failed := cast(proc "c" (posix.Signal))posix.SIG_ERR
	pipe := posix.signal(.SIGPIPE, ignore)
	interrupt := posix.signal(.SIGINT, on_stop)
	terminate := posix.signal(.SIGTERM, on_stop)
	return pipe != failed && interrupt != failed && terminate != failed
}

serve_stopping :: proc() -> bool {
	return intrinsics.atomic_load(&stop_requested) != 0
}

@(private)
Phase :: enum u8 {
	Head,
	Body,
	Reply, // a staged reply is waiting for the socket
	Waiting, // admitted bootstrap waiting for its configuration read
}

@(private)
Connection :: struct {
	socket:    net.TCP_Socket,
	loopback:  bool,
	phase:     Phase,
	started:   time.Tick,
	used:      int,
	head_only: bool,
	action:    lw.Action,
	document:  bool,
	cap:       u64,
	chunked:   bool,
	chunk:     Chunked,
	remaining: u64,
	// At most one of syntax, write, editor_route, worker_route, settings_route,
	// auth_route, graphql and device is selected.
	// Console read selection, copied before the head scratch expires.
	syntax:     wr.Syntax,
	operands:   wr.Operands,
	profile_ok: bool,
	announced:  u64,
	// A selected instance write. route borrows buf.
	write: bool,
	route: wa.Route,
	// An admitted editor request and the profile it named.
	editor_route:   we.Route,
	editor_profile: we.Small,
	// An authorized worker request.
	worker_route: lw.Workers_Route,
	// An admitted account route and its copied session cookie.
	auth_route:  lw.Auth_Route,
	session:     [lw.AUTH_TOKEN_BYTES]u8,
	has_session: bool,
	// An authorized key settings request.
	settings_route: lw.Settings_Route,
	// A selected device authorization route of a mounted store.
	device: lw.Device_Route,
	// A selected GraphQL request and its one attempt.
	graphql:         bool,
	graphql_attempt: lw.Graphql_Attempt,
	// The retained body of a selected write, editor, worker, settings, GraphQL or device request.
	body: [dynamic]u8,
	// An owned staged response.
	out:     []u8,
	out_len: int,
	sent:    int,
	staged:  time.Tick,
	buf:     [lw.HEADER_MAX]u8,
}

@(private)
Host :: struct {
	home, profile: string,
	requested:     u16, // as launched, zero for an assigned port
	port:          u16, // the verified socket port
	csrf:          [lw.TOKEN_BYTES]u8,
	bearer:        [lw.TOKEN_BYTES]u8, // the probe token, GraphQL's only authority
	graphql:       Graphql, // zero without an installed adapter
	store:        Store,
	grant:         wr.Grant,
	allocator:     mem.Allocator,
	writes:        Writes,
	state:         i32,
	record:        []u8,
	editor:        ^Editor, // nil without a mount
	workers:       Workers_Host,
	settings:      Settings_Host,
	configuration: Maybe(wc.Source), // absent without a grant
	profile_read:  Profile_Read,
	auth:          ^wl.Service, // nil without the explicit opt-in
	device:        ^Device_Host, // nil without a mount
	browser:       Browser_Document,
}

// 32 bytes of OS randomness as lowercase hex. A short read fails closed.
@(private)
mint_token :: proc(out: ^[lw.TOKEN_BYTES]u8) -> bool {
	fd := i32(posix.open("/dev/urandom", {.NOFOLLOW, .CLOEXEC}))
	if fd < 0 {return false}
	defer close_fd(fd)
	random: [lw.TOKEN_BYTES / 2]u8
	defer mem.zero_explicit(raw_data(random[:]), len(random))
	total := 0
	for total < len(random) {
		room: int = len(random) - total
		got := posix.read(posix.FD(fd), raw_data(random[total:]), uint(room))
		if got < 0 && posix.errno() == .EINTR {continue}
		if got <= 0 {return false}
		total += int(got)
	}
	digits := "0123456789abcdef"
	for value, i in random {
		out[2 * i] = digits[value >> 4]
		out[2 * i + 1] = digits[value & 15]
	}
	return true
}

// Send one whole response, then discard only data already queued so unread
// trailing bytes do not reset it. Responses are far below the socket buffer,
// so the nonblocking send either completes or the connection is dropped.
@(private)
respond :: proc(c: ^Connection, reply: lw.Reply) {
	out: [1536]u8
	text := render_response(out[:], reply, c.head_only)
	if _, err := net.send_tcp(c.socket, transmute([]u8)text); err == nil {
		finish_send(c.socket)
	}
	mem.zero_explicit(raw_data(out[:]), len(out))
}

@(private)
finish_send :: proc(socket: net.TCP_Socket) {
	if net.shutdown(socket, .Send) == nil {
		sink: [4096]u8
		for _ in 0 ..< 8 {
			n, rerr := net.recv_tcp(socket, sink[:])
			if rerr != nil || n <= 0 {break}
		}
	}
}

// Send what the socket accepts now. True when the connection is finished. A
// slow reader keeps only its own slot, until its reply deadline.
@(private)
flush_reply :: proc(c: ^Connection) -> bool {
	for c.sent < c.out_len {
		if c.document && (serve_stopping() || connection_expired(c)) {return true}
		sent := send_reply_bytes(c.socket, c.out[c.sent:c.out_len])
		if sent < 0 {
			err := posix.errno()
			if err == .EINTR {continue}
			return err != .EAGAIN
		}
		if sent == 0 {return true}
		c.sent += sent
	}
	finish_send(c.socket)
	return true
}

// Render one reply into an owned frame of size bytes and send what the socket
// accepts. True when the connection is finished.
@(private)
stage_reply :: proc(
	c: ^Connection,
	reply: lw.Reply,
	size: int,
	unavailable: string,
	allocator: mem.Allocator,
	set_cookie := "",
) -> bool {
	out, err := make([]u8, size, allocator)
	if err != nil {
		respond(c, gate_reply(503, unavailable))
		return true
	}
	length := len(render_response(out, reply, false, set_cookie))
	return publish_reply(c, out, length, time.tick_now())
}

// Transfer ownership of a complete frame to the connection before sending.
@(private)
publish_reply :: proc(c: ^Connection, out: []u8, length: int, staged: time.Tick) -> bool {
	c.out = out
	c.out_len = length
	c.sent = 0
	c.phase = .Reply
	c.staged = staged
	return flush_reply(c)
}

// Answer one completed console read through an owned bounded frame.
@(private)
console_reply :: proc(host: ^Host, c: ^Connection) -> bool {
	body_bytes := c.chunk.total if c.chunked else c.announced
	decision := wr.gate(c.syntax, c.profile_ok, body_bytes)
	scratch: [wr.BODY_MAX]u8
	defer mem.zero_explicit(raw_data(scratch[:]), len(scratch))
	body, status := console_answer(&host.grant, host.store, host.profile, &c.operands, decision, scratch[:], host.allocator)
	return stage_reply(c, gate_reply(status, body), wr.RESPONSE_MAX, wr.UNAVAILABLE_BODY, host.allocator)
}

// Run one completely framed editor request and stage its reply.
@(private)
editor_reply :: proc(host: ^Host, c: ^Connection) -> bool {
	reply := strings.builder_make(host.allocator)
	defer {
		mem.zero_explicit(raw_data(reply.buf), len(reply.buf))
		strings.builder_destroy(&reply)
	}
	status := editor_handle(host.editor, &c.editor_route, we.text(&c.editor_profile), c.body[:], &reply)
	size := strings.builder_len(reply) + RESPONSE_HEAD_MAX
	return stage_reply(c, gate_reply(status, strings.to_string(reply)), size, UNAVAILABLE, host.allocator)
}

@(private)
gate_reply :: proc(status: int, body: string) -> lw.Reply {
	return {status, body, true}
}

@(private)
refusal_reply :: proc(reject: lw.Reject) -> lw.Reply {
	status, _ := lw.reject_status(reject)
	body := `{"error":"internal"}`
	switch reject {
	case .None:
	case .Invalid_Host: body = `{"error":"invalid_host"}`
	case .Invalid_Path: body = `{"error":"invalid_path"}`
	case .Not_Found: body = `{"error":"not_found"}`
	case .Method_Not_Allowed: body = `{"error":"method_not_allowed"}`
	case .Body_Too_Large: body = `{"error":"body_too_large"}`
	case .Media_Type: body = `{"error":"json_content_type_required"}`
	case .Invalid_Origin: body = `{"error":"invalid_origin"}`
	case .Invalid_Csrf: body = `{"error":"invalid_csrf"}`
	case .Invalid_Profile: body = `{"error":"invalid_profile"}`
	case .Invalid_Bearer: body = `{"error":"invalid_bearer"}`
	}
	return gate_reply(status, body)
}

@(private)
refuse :: proc(c: ^Connection, reject: lw.Reject) {
	respond(c, refusal_reply(reject))
}

@(private)
dispatch :: proc(host: ^Host, c: ^Connection) -> bool {
	// The read that completed the request may itself have crossed the deadline.
	if connection_expired(c) {return read_timeout(c)}
	if c.auth_route != .None {return auth_reply(host, c)}
	if c.device != .None {
		device_handle(host.device, c)
		return true
	}
	if c.graphql {return graphql_answer(host, c)}
	if c.syntax != .Other {return console_reply(host, c)}
	if c.write {
		dispatch_write(host, c)
		return true
	}
	if c.editor_route.op != .None {return editor_reply(host, c)}
	if c.settings_route != .None {return settings_answer(host, c)}
	if c.worker_route != .None {
		snapshot: [512]u8
		respond(c, workers_reply(&host.workers, c.worker_route, c.body[:], snapshot[:]))
		return true
	}
	if c.document {return browser_reply(host, c)}
	inventory := lw.Inventory.Unreadable
	if c.action == .Overview {
		inventory = read_inventory(host.home, host.profile)
	}
	if c.action == .Bootstrap {
		if _, granted := host.configuration.?; granted {
			c.phase = .Waiting
			return false
		}
		bootstrap_reply(host, c, nil)
		return true
	}
	respond(c, lw.reply_for(c.action, inventory))
	return true
}

// A broken or surplus body, in the envelope of the selected route.
@(private)
refuse_body :: proc(c: ^Connection) {
	if c.device != .None {
		device_refuse(c, .Invalid_Request)
		return
	}
	respond(c, gate_reply(400, INVALID_BODY))
}

// Consume body bytes. True when the connection is finished. Only a selected
// write, editor, worker, settings, GraphQL, account or device request retains
// them, within the admitted cap. Document navigation also refuses bytes
// beyond the frame, without retaining a body.
@(private)
consume_body :: proc(host: ^Host, c: ^Connection, data: []u8) -> bool {
	retain_strict := c.editor_route.op != .None || c.graphql || c.auth_route != .None || c.device != .None
	strict := retain_strict || c.document
	retain := c.write || retain_strict || c.worker_route != .None || c.settings_route != .None
	if c.chunked {
		sink: []u8
		if retain {
			// Room for every byte this feed can accept, never beyond the cap.
			room := min(c.cap, c.chunk.total + u64(len(data)))
			if resize(&c.body, int(room)) != nil {
				respond(c, gate_reply(503, UNAVAILABLE))
				return true
			}
			sink = c.body[:]
		}
		status := chunk_feed(&c.chunk, data, c.cap, sink)
		if c.graphql && (status == .More || status == .Done) &&
		   !lw.graphql_receive(&c.graphql_attempt, c.chunk.total - c.graphql_attempt.received) {
			refuse(c, .Body_Too_Large)
			return true
		}
		switch status {
		case .More: return false
		case .Done:
			if strict && c.chunk.surplus {
				refuse_body(c)
				return true
			}
			if retain && resize(&c.body, int(c.chunk.total)) != nil {
				respond(c, gate_reply(503, UNAVAILABLE))
				return true
			}
			return dispatch(host, c)
		case .Invalid: refuse_body(c)
		case .Too_Large: refuse(c, .Body_Too_Large)
		}
		return true
	}
	if strict && u64(len(data)) > c.remaining {
		refuse_body(c)
		return true
	}
	if retain {
		wanted := int(min(u64(len(data)), c.remaining))
		if _, err := append(&c.body, ..data[:wanted]); err != nil {
			respond(c, gate_reply(503, UNAVAILABLE))
			return true
		}
		if c.graphql && !lw.graphql_receive(&c.graphql_attempt, u64(wanted)) {
			refuse(c, .Body_Too_Large)
			return true
		}
	}
	if u64(len(data)) < c.remaining {
		c.remaining -= u64(len(data))
		return false
	}
	c.remaining = 0
	return dispatch(host, c)
}

// Reserve the whole retained body up front, so it never moves while filling.
@(private)
reserve_body :: proc(c: ^Connection, size: u64, allocator: mem.Allocator) -> bool {
	body, err := make([dynamic]u8, 0, int(size), allocator)
	if err != nil {
		respond(c, gate_reply(503, UNAVAILABLE))
		return false
	}
	c.body = body
	return true
}

// The editor's own gates, after shared admission. True when finished.
@(private)
editor_gate :: proc(host: ^Host, c: ^Connection, head: ^Head, gate: lw.Gate) -> bool {
	headers := head.headers[:head.count]
	post := we.op_is_post(c.editor_route.op)
	if post {
		if reject := lw.write_admit(gate, headers); reject != .None {
			refuse(c, reject)
			return true
		}
	}
	profile := ""
	for h in headers {
		if lw.eq_fold(h.name, "x-noko-profile") || lw.eq_fold(h.name, "x-riela-profile") {profile = h.value}
	}
	if profile != host.profile {
		respond(c, gate_reply(409, `{"error":"conflict"}`))
		return true
	}
	c.editor_profile = we.small(profile)
	if !post && (c.chunked || c.remaining > 0) {
		respond(c, gate_reply(400, INVALID_BODY))
		return true
	}
	// Admission already bounded an announced length by the API cap.
	return !reserve_body(c, c.cap if c.chunked else c.remaining, host.allocator)
}

// Worker authority and the smaller worker cap, settled before 100 Continue.
// True when finished.
@(private)
workers_gate :: proc(host: ^Host, c: ^Connection, head: ^Head, gate: lw.Gate) -> bool {
	if !lw.workers_authorized(gate, host.profile, host.workers.config.writable, c.worker_route, head.headers[:head.count]) {
		respond(c, gate_reply(403, `{"error":"worker_forbidden"}`))
		return true
	}
	if c.remaining > lw.WORKERS_BODY_MAX {
		refuse(c, .Body_Too_Large)
		return true
	}
	c.cap = lw.WORKERS_BODY_MAX
	return !reserve_body(c, c.cap if c.chunked else c.remaining, host.allocator)
}

// Refine an admitted unknown API request into at most one operation. The route
// shapes are disjoint, and the matcher that claims a request owns every later
// refusal. True when the connection is finished.
@(private)
select_operation :: proc(host: ^Host, c: ^Connection, head: ^Head, gate: lw.Gate, scratch: []u8) -> bool {
	// The decoded admission path in scratch is no longer needed.
	c.operands, c.syntax = wr.recognize(head.method, head.target, scratch)
	if c.syntax != .Other {
		for h in head.headers[:head.count] {
			if lw.eq_fold(h.name, "x-noko-profile") || lw.eq_fold(h.name, "x-riela-profile") {
				c.profile_ok = h.value == host.profile
			}
		}
		return false
	}
	if head.method == "POST" {
		if select_write(host, c, head, gate, scratch) {return true}
		if c.write {return false}
	}
	mounts := host_mounts(host)
	if mounts.editor {
		c.editor_route = we.match(head.method, head.target)
		if c.editor_route.op != .None {return editor_gate(host, c, head, gate)}
	}
	if mounts.workers {
		c.worker_route = lw.workers_route(head.method, head.target)
		if c.worker_route != .None {return workers_gate(host, c, head, gate)}
	}
	if host.settings.config.enabled {
		c.settings_route = lw.settings_route(head.method, head.target)
		if c.settings_route != .None {return settings_gate(host, c, head, gate)}
	}
	return false
}

// The account admission claims the whole auth subtree. A mounted device store
// keeps its exact raw targets, which the shared admission then classifies.
@(private)
auth_path_claimed :: proc(host: ^Host, target: string) -> bool {
	return host.auth != nil && (host.device == nil || lw.device_route(target) == .None)
}

// Admit a complete head and start the body. True when finished.
@(private)
admit_head :: proc(host: ^Host, c: ^Connection, end: int) -> bool {
	head: Head
	switch parse_head(string(c.buf[:end]), false, &head) {
	case .None:
	case .Invalid:
		respond(c, gate_reply(400, `{"error":"invalid_request"}`))
		return true
	case .Too_Many:
		respond(c, gate_reply(431, `{"error":"headers_too_large"}`))
		return true
	}
	c.head_only = head.method == "HEAD"
	scratch: [lw.HEADER_MAX]u8
	announced: u64 = head.length if head.has_length else 0
	gate := lw.Gate{port = host.port, csrf = string(host.csrf[:]), peer_loopback = c.loopback}
	if auth_path_claimed(host, head.target) {
		decision := lw.auth_admit(gate, wl.origin_of(host.auth), head.method, head.target, head.headers[:head.count], announced, scratch[:])
		if decision.is_auth_path {return admit_auth(host, c, &head, decision, end)}
	}
	admitted, reject := lw.admit(
		gate,
		head.method,
		head.target,
		head.headers[:head.count],
		announced,
		scratch[:],
	)
	if reject != .None {
		refuse(c, reject)
		return true
	}
	c.phase = .Body
	c.action = admitted.action
	c.cap = admitted.cap
	c.chunked = head.chunked
	c.remaining = announced
	c.announced = announced
	c.profile_ok = true
	// Admission leaves the reserved GraphQL POST as Not_Found. An installed
	// adapter refines it.
	if host.graphql.handle != nil && head.method == "POST" && admitted.action == .Not_Found &&
	   select_graphql(host, c, &head, scratch[:]) {return true}
	if admitted.action == .Unknown_Api && select_operation(host, c, &head, gate, scratch[:]) {return true}
	if admitted.action == .Auth_Unavailable && host.device != nil && device_gate(host, c, &head, gate) {return true}
	c.document = lw.select_document(gate, admitted, head.method, head.target, head.headers[:head.count], host.browser.body != "")
	if !send_continue(c, &head, end) {return true}
	// Bytes after the declared body are never dispatched.
	return consume_body(host, c, c.buf[end:c.used])
}

// Answer Expect: 100-continue before any body byte has arrived. False when the
// socket refused it.
@(private)
send_continue :: proc(c: ^Connection, head: ^Head, end: int) -> bool {
	if !(c.chunked || c.remaining > 0) || c.used != end {return true}
	for h in head.headers[:head.count] {
		if lw.eq_fold(h.name, "expect") && lw.eq_fold(h.value, "100-continue") {
			interim := "HTTP/1.1 100 Continue\r\n\r\n"
			if _, err := net.send_tcp(c.socket, transmute([]u8)interim); err != nil {return false}
		}
	}
	return true
}

// One readable event. True when the connection is finished.
@(private)
advance :: proc(host: ^Host, c: ^Connection) -> bool {
	// A ready last frame is not admitted after the request deadline.
	if (c.phase == .Head || c.phase == .Body) && connection_expired(c) {return read_timeout(c)}
	switch c.phase {
	case .Head:
		n, err := net.recv_tcp(c.socket, c.buf[c.used:])
		if err != nil || n <= 0 {
			if c.used > 0 {
				respond(c, gate_reply(400, `{"error":"invalid_request"}`))
			}
			return true
		}
		c.used += n
		end := head_end(c.buf[:c.used])
		if end >= 0 {return admit_head(host, c, end)}
		if c.used == len(c.buf) {
			respond(c, gate_reply(431, `{"error":"headers_too_large"}`))
			return true
		}
	case .Body:
		chunk: [16 * 1024]u8
		n, err := net.recv_tcp(c.socket, chunk[:])
		if err != nil || n <= 0 {
			refuse_body(c)
			return true
		}
		return consume_body(host, c, chunk[:n])
	case .Reply:
		if c.graphql && host.graphql.process_read &&
		   (serve_stopping() || connection_expired(c) || !publication_live(host.state, host.record)) {return true}
		return flush_reply(c)
	case .Waiting:
		// Not polled. profile_progress owns this connection.
	}
	return false
}

when ODIN_TEST {
	// A deadline test supplies the time on its own thread. No product build has this.
	@(private, thread_local)
	test_clock: proc() -> time.Tick
	// Inject a syscall error that cannot be scheduled reliably on a nonblocking socket.
	@(private, thread_local)
	test_reply_send: proc(net.TCP_Socket, []u8) -> int
}

@(private)
send_reply_bytes :: proc(socket: net.TCP_Socket, bytes: []u8) -> int {
	when ODIN_TEST {if test_reply_send != nil {return test_reply_send(socket, bytes)}}
	return int(posix.send(posix.FD(socket), raw_data(bytes), uint(len(bytes)), {.NOSIGNAL}))
}

// The clock of every request and control deadline.
@(private)
deadline_now :: proc() -> time.Tick {
	when ODIN_TEST {if test_clock != nil {return test_clock()}}
	return time.tick_now()
}

@(private)
connection_expired :: proc(c: ^Connection) -> bool {
	if c.phase == .Reply && (c.document || c.editor_route.op != .None) {
		return time.tick_diff(c.staged, deadline_now()) >= STAGED_SEND_LIMIT
	}
	return lw.read_expired(i64(time.tick_diff(c.started, deadline_now()) / time.Millisecond))
}

@(private)
read_timeout :: proc(c: ^Connection) -> bool {
	respond(c, gate_reply(408, `{"error":"read_timeout"}`))
	return true
}

@(private)
release :: proc(c: ^Connection, allocator: mem.Allocator) {
	net.close(c.socket)
	if c.out != nil {
		mem.zero_explicit(raw_data(c.out), len(c.out))
		delete(c.out, allocator)
	}
	if cap(c.body) > 0 {mem.zero_explicit(raw_data(c.body), cap(c.body))}
	delete(c.body)
	mem.zero_explicit(rawptr(c), size_of(Connection))
	free(c, allocator)
}

@(private)
accept_one :: proc(listener: net.TCP_Socket, slots: ^[MAX_CONNECTIONS]^Connection, allocator: mem.Allocator) -> (backoff, fatal: bool) {
	client, source, err := net.accept_tcp(listener)
	if err != nil {
		#partial switch posix.errno() {
		case .EMFILE, .ENFILE, .ENOBUFS, .ENOMEM: return true, false
		case .EAGAIN, .EINTR, .ECONNABORTED, .ECONNRESET: return false, false
		}
		return false, true
	}
	address, is_v4 := source.address.(net.IP4_Address)
	for &slot in slots^ {
		if slot != nil {continue}
		c, alloc_err := new(Connection, allocator)
		if alloc_err != nil || c == nil {break}
		c.socket = client
		c.loopback = is_v4 && address[0] == 127
		c.started = time.tick_now()
		if net.set_blocking(client, false) != nil {
			release(c, allocator)
			return false, false
		}
		slot = c
		return false, false
	}
	net.close(client)
	return true, false
}

// Serve successive connections until cancellation or a fatal listener error.
@(private)
serve_loop :: proc(host: ^Host, listener: net.TCP_Socket, control: ^Control, allocator: mem.Allocator) -> Serve_Error {
	slots: [MAX_CONNECTIONS]^Connection
	// Deferred first, so it runs after the drain below has answered every
	// waiting request.
	defer profile_read_join(&host.profile_read)
	// Outstanding requests learn that the host is stopping. Each write is
	// nonblocking, so the drain is bounded far below five seconds.
	defer {
		for &slot in slots {
			if slot == nil {continue}
			// A partly sent reply is dropped, never mixed with a second one.
			if slot.phase != .Reply {respond(slot, gate_reply(503, `{"error":"Server stopping"}`))}
			release(slot, allocator)
			slot = nil
		}
	}
	resume := time.tick_now()
	paused := false
	for intrinsics.atomic_load(&stop_requested) == 0 {
		fds: [MAX_CONNECTIONS + 1 + CONTROL_SLOTS + 1]posix.pollfd
		owners: [MAX_CONNECTIONS + 1]int
		count := 0
		live := 0
		for slot, i in slots {
			if slot == nil {continue}
			live += 1
			if slot.phase == .Waiting {continue}
			fds[count] = {fd = posix.FD(slot.socket), events = {.IN}}
			if slot.phase == .Reply {fds[count].events = {.OUT}}
			owners[count] = i
			count += 1
		}
		if paused && time.tick_since(resume) >= BACKOFF {paused = false}
		listening := -1
		if live < MAX_CONNECTIONS && !paused {
			listening = count
			fds[count] = {fd = posix.FD(listener), events = {.IN}}
			count += 1
		}
		web_count := count
		count += control_poll_set(control, fds[count:])
		// Accepted editor jobs advance between listener turns.
		wait := 50
		if editor_advance(host.editor) {wait = 1}
		if host.profile_read.worker != nil {wait = min(wait, 5)}
		ready := posix.poll(raw_data(fds[:]), auto_cast count, auto_cast wait)
		if ready < 0 {
			if posix.errno() == .EINTR {continue}
			return .Listener
		}
		if intrinsics.atomic_load(&stop_requested) != 0 {break}
		for k in 0 ..< web_count {
			if k == listening {continue}
			i := owners[k]
			done := fds[k].revents != {} && advance(host, slots[i])
			if !done && connection_expired(slots[i]) {
				if slots[i].phase != .Reply {_ = read_timeout(slots[i])}
				done = true
			}
			if done {
				release(slots[i], allocator)
				slots[i] = nil
			}
		}
		control_service(control, fds[web_count:count])
		workers_progress(&host.workers)
		profile_progress(host, &slots, allocator)
		if listening >= 0 && fds[listening].revents != {} {
			backoff, fatal := accept_one(listener, &slots, allocator)
			if fatal {return .Listener}
			if backoff {
				paused = true
				resume = time.tick_now()
			}
		}
	}
	return .None
}

// Bind, publish, announce and serve until SIGINT or SIGTERM. home, profile and
// store are borrowed for the whole call. The port is closed and only this
// publication and control socket are removed on every exit. With a store,
// enabled workers or enabled settings the control socket is required. Otherwise serving continues
// if it is taken. writes, editor and drafter are borrowed for the whole call. Owned
// executions, editor jobs and workers end before that ownership is released.
serve :: proc(
	home, profile: string,
	requested: u16,
	announce: Announce_Proc,
	allocator := context.allocator,
	store := Store{},
	console := Console_Config{},
	writes := Writes{},
	editor := Editor_Grant{},
	workers := Workers{},
	profile_dir := "", // borrowed for the whole call, empty without a grant
	graphql := Graphql{},
	auth := Auth_Config{},
	settings := Settings{},
	device_root := "", // borrowed for the whole call, empty without a mount
	drafter := Drafter{}, // borrowed for the whole call, zero without an agent
	browser := Browser_Document{},
	account := Account_Mount{},
) -> (result: Serve_Error) {
	if account.enabled {
		conflicts: lw.Account_Mounts
		if store != {} {conflicts += {.store}}
		if console != {} {conflicts += {.grant, .ordinary_console}}
		if writes != {} {conflicts += {.writer}}
		if editor != {} || drafter != {} {conflicts += {.editor}}
		if workers != {} {conflicts += {.workers}}
		if profile_dir != "" {conflicts += {.configuration}}
		if graphql != {} {conflicts += {.graphql}}
		if graphql.process_read {conflicts += {.process_read}}
		if auth != {} {conflicts += {.ordinary_auth}}
		if settings != {} {conflicts += {.settings}}
		if device_root != "" {conflicts += {.device}}
		if browser != {} {conflicts += {.ordinary_console}}
		return serve_account(home, profile, requested, announce, allocator, account, conflicts)
	}
	if account != {} {return .State}
	// serve owns an opened GraphQL context from here on, on every return.
	mounted_graphql := graphql
	defer _ = graphql_close(&mounted_graphql, allocator)
	if announce == nil || !lw.profile_valid(profile) || (graphql.handle != nil && graphql.limit == nil) {return .State}
	if store.root != "" && (!ins.path_ok(store.root) || !ins.public_id(profile)) {return .State}
	if device_root != "" && !ins.path_ok(device_root) {return .Device}
	if graphql.process_read {
		if graphql.ctx == nil || graphql.handle == nil || graphql.close_checked == nil ||
		   graphql.open != nil || graphql.config != (Graphql_Config{profile = profile}) ||
		   profile_dir != "" || device_root != "" || store != {} || console != {} ||
		   writes != {} || editor != {} || workers != {} || auth != {} || settings != {} ||
		   drafter != {} || browser != {} || serve_stopping() {return .State}
	} else {
		_ = serve_stop_arm()
	}

	// Console grants are validated before bind and publication.
	grant: wr.Grant
	if !console_load(console, store, profile, &grant, allocator) {return .Console}
	configuration: Maybe(wc.Source)
	if profile_dir != "" {
		source, opened := wc.open(profile_dir, profile)
		if !opened {return .Configuration}
		configuration = source
	}
	// The passkey service is opened before bind and publication.
	accounts: ^wl.Service
	defer wl.close(accounts)
	if auth.root != "" {
		opened_service, auth_err := wl.open(auth.root, auth.origin, allocator = allocator)
		if auth_err != .None {return .Auth}
		accounts = opened_service
	}

	listener, port, listen_err := transport.listen(int(requested))
	if listen_err != nil {return .Bind}
	defer transport.close_listener(listener)
	endpoint, endpoint_err := net.bound_endpoint(listener)
	address, is_v4 := endpoint.address.(net.IP4_Address)
	if endpoint_err != nil || !is_v4 || address != net.IP4_Loopback || port < 1 || port > 65535 || endpoint.port != port {
		return .Bind
	}
	if requested != 0 && port != int(requested) {return .Bind}
	if net.set_blocking(listener, false) != nil {return .Bind}

	// Profile scope and handler values exist before publication.
	scope := open_scope(home, profile, true)
	if scope < 0 {return .State}
	close_fd(scope)
	state := open_state_dir(home, false)
	if state < 0 {return .State}
	defer close_fd(state)

	host := Host{home = home, profile = profile, requested = requested, port = u16(port), store = store, grant = grant, allocator = allocator, writes = writes, state = state, configuration = configuration, graphql = graphql, auth = accounts}
	host.browser = browser
	probe_token: [lw.TOKEN_BYTES]u8
	record_buf: [lw.RECORD_BUF]u8
	defer {
		mem.zero_explicit(raw_data(host.csrf[:]), len(host.csrf))
		mem.zero_explicit(raw_data(host.bearer[:]), len(host.bearer))
		mem.zero_explicit(raw_data(probe_token[:]), len(probe_token))
		mem.zero_explicit(raw_data(record_buf[:]), len(record_buf))
	}
	if !mint_token(&host.csrf) || !mint_token(&probe_token) {return .Entropy}
	host.bearer = probe_token
	record := lw.render_record(record_buf[:], int(posix.getpid()), host.port, string(probe_token[:]))

	control: Control
	control_reset(&control)
	defer envlive.destroy(&control.cache)
	defer control_close(&control)
	if !graphql.process_read {
		cache, cached := envlive.create(envlive.CAPACITY_MAX, max(u64), allocator)
		if !cached {return .Control}
		control.cache = cache
		// Bound before readiness. A second owner or a leftover entry is refused.
		if !control_open(&control, state, profile) && (store.root != "" || workers.enabled || settings.enabled) {return .Control}
		control.store, control.profile = store, profile
		control.state, control.record = state, transmute([]u8)record
	}
	host.record = transmute([]u8)record

	// An editor root mounts one private project for this process only.
	if editor.root != "" {
		seed, minted := new_token()
		if !minted {return .Entropy}
		generation: u64
		for b in seed[:16] {generation = generation << 4 | u64(b - '0' if b <= '9' else b - 'a' + 10)}
		mounted: bool
		host.editor, mounted = editor_open(editor, profile, generation, allocator, drafter)
		if !mounted {return .State}
	}
	// Deferred after control_close, so both run before it on early returns.
	defer editor_close(host.editor)
	host.workers = {config = workers, control = &control}
	if workers.enabled {
		made: bool
		host.workers.pool, made = ww.create({owner = WORKERS_OWNER}, allocator)
		if !made {return .Workers}
	}
	defer ww.destroy(&host.workers.pool)
	host.settings = {config = settings, port = host.port, control = &control}
	if settings.enabled && !settings_mount(&host.settings, state, profile) {return .Settings}

	// The origin of the bound port pins the store, so it opens after the bind.
	if device_root != "" {
		mounted: bool
		host.device, mounted = device_open(device_root, host.port, accounts, allocator)
		if !mounted {return .Device}
	}
	defer device_close(host.device)

	if graphql.process_read && serve_stopping() {return .State}
	if !publish(state, transmute([]u8)record) {return .Publish}

	line_buf: [64]u8
	result = .Announce
	if announce(readiness_line(line_buf[:], host.port)) {
		result = serve_loop(&host, listener, &control, allocator)
	}
	// Owned executions are cancelled and joined before the host is torn down.
	if writes.stop != nil {writes.stop(writes.user)}
	// Editor jobs drain and workers are joined while ownership is still held.
	editor_close(host.editor)
	host.editor = nil
	ww.destroy(&host.workers.pool)
	// Then the socket goes, so a later client sees no host.
	control_close(&control)
	// No callback can run now, so the mounted context goes before the publication.
	if !graphql_close(&mounted_graphql, allocator) && result == .None {result = .Cleanup}
	host.graphql.ctx = nil
	device_close(host.device)
	host.device = nil
	wl.close(accounts)
	accounts = nil
	host.auth = nil
	// The port stays bound until this publication is gone.
	if !unpublish(state, transmute([]u8)record) && result == .None {
		result = .Cleanup
	}
	return result
}

@(private)
readiness_line :: proc(buf: []u8, port: u16) -> string {
	n := copy(buf, "http://127.0.0.1:")
	digits: [5]u8
	i := len(digits)
	value := int(port)
	for {
		i -= 1
		digits[i] = u8('0' + value % 10)
		value /= 10
		if value == 0 {break}
	}
	n += copy(buf[n:], digits[i:])
	n += copy(buf[n:], "\n")
	return string(buf[:n])
}
