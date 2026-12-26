#+build darwin
package webhost

// The client of the worker routes of the running host, for the Noko app
// (docs/migration/noko-app-instances.md, section 6.3). Loopback only, on the
// published port. The CSRF token of the host stays in the caller's session and
// in buffers of this file, which are wiped on every path.

import "base:intrinsics"
import "core:encoding/json"
import "core:mem"
import "core:net"
import "core:strings"
import "core:sys/posix"
import "core:time"
import lw "../localweb"
import ww "../webworkers"

WORKERS_CLIENT_LIMIT :: 1500 * time.Millisecond // all exchanges of one call

// What one bootstrap of the running host said. Holds its live token: owned by
// one caller, ended with workers_session_clear, never copied.
Workers_Session :: struct {
	ready:             bool,
	port:              u16,
	token:             [lw.TOKEN_BYTES]u8,
	profile:           [lw.PROFILE_MAX]u8,
	profile_n:         int,
	enabled, writable: bool,
	observation:       Workers_Observation, // of the fetch that filled this
}

// Names one fetched session. It says nothing about the token, is never zero for
// a session and is never given out twice by this process.
Workers_Observation :: distinct u64

Workers_Fault :: enum u8 {
	None,
	Not_Running, // no private record, or nobody listens
	Not_Enabled, // the host has no workers mount
	Read_Only, // it has no write grant
	Refused, // 401, 403 or 404 also with a fresh session
	Conflict, // 409
	Unavailable, // 503
	Timeout,
	Invalid_Reply,
}

Workers_Verb :: enum u8 {
	Write,
	Start,
	Stop,
}

Workers_Command :: struct {
	verb:    Workers_Verb,
	setting: ww.Setting, // Write only
}

@(private)
WORKERS_REQUEST_MAX :: 1024
@(private)
WORKERS_SNAPSHOT_MAX :: 512
@(private)
WORKERS_PARSE_MAX :: 8 * 1024

@(private)
Workers_Target :: enum u8 {
	Bootstrap,
	Read,
	Write,
	Start,
	Stop,
}

// The observation to hand to workers_send_bound. Zero without a session.
workers_observation :: proc(s: ^Workers_Session) -> Workers_Observation {
	return s.observation if s.ready else 0
}

@(private = "file")
observations: u64

workers_session_clear :: proc(s: ^Workers_Session) {
	mem.zero_explicit(s, size_of(Workers_Session))
}

// One request into buf. token and profile are unused for Bootstrap, setting is
// used by Write only.
@(private)
workers_request :: proc(buf: []u8, target: Workers_Target, port: u16, profile, token: string, setting: ww.Setting) -> string {
	body_buf: [64]u8
	body := strings.builder_from_bytes(body_buf[:])
	#partial switch target {
	case .Write:
		strings.write_string(&body, `{"enabled":`)
		strings.write_string(&body, "true" if setting.enabled else "false")
		strings.write_string(&body, `,"count":`)
		strings.write_int(&body, int(setting.count))
		strings.write_byte(&body, '}')
	case .Start, .Stop:
		strings.write_string(&body, "{}")
	}
	line: string
	switch target {
	case .Bootstrap: line = "GET /api/v1/bootstrap"
	case .Read: line = "GET " + lw.WORKERS_PATH
	case .Write: line = "PUT " + lw.WORKERS_PATH
	case .Start: line = "POST " + lw.WORKERS_PATH + "/start"
	case .Stop: line = "POST " + lw.WORKERS_PATH + "/stop"
	}
	b := strings.builder_from_bytes(buf)
	strings.write_string(&b, line)
	strings.write_string(&b, " HTTP/1.1\r\nHost: " + lw.LOOPBACK_HOST + ":")
	strings.write_int(&b, int(port))
	if target != .Bootstrap {
		strings.write_string(&b, "\r\nX-Noko-Profile: ")
		strings.write_string(&b, profile)
		strings.write_string(&b, "\r\nOrigin: http://" + lw.LOOPBACK_HOST + ":")
		strings.write_int(&b, int(port))
		strings.write_string(&b, "\r\nX-Noko-CSRF: ")
		strings.write_string(&b, token)
	}
	if target == .Write || target == .Start || target == .Stop {
		strings.write_string(&b, "\r\nX-Noko-Workers-Write: 1\r\nContent-Type: application/json\r\nContent-Length: ")
		strings.write_int(&b, strings.builder_len(body))
	}
	strings.write_string(&b, "\r\nConnection: close\r\n\r\n")
	strings.write_string(&b, strings.to_string(body))
	return strings.to_string(b)
}

// Fills s from a bootstrap document of the host on port. s is unchanged when the
// document is refused.
@(private)
workers_bootstrap_decode :: proc(data: []u8, port: u16, s: ^Workers_Session) -> bool {
	if !lw.valid_utf8(string(data)) {return false}
	// The parsed strings hold the token: they live in this buffer only.
	storage: [WORKERS_PARSE_MAX]u8
	defer mem.zero_explicit(raw_data(storage[:]), len(storage))
	arena: mem.Arena
	mem.arena_init(&arena, storage[:])
	a := mem.arena_allocator(&arena)
	value, err := json.parse(data, .JSON, true, a)
	if err != .None {return false}
	defer json.destroy_value(value, a)
	object, is_object := value.(json.Object)
	if !is_object {return false}
	token, has_token := object["csrfToken"].(json.String)
	profile, has_profile := object["profile"].(json.String)
	server, has_server := object["server"].(json.Object)
	capabilities, has_capabilities := object["capabilities"].(json.Array)
	if !has_token || !has_profile || !has_server || !has_capabilities {return false}
	if !lw.probe_token_ok(token) || !lw.profile_valid(profile) {return false}
	bound, has_bound := server["boundPort"].(json.Integer)
	if !has_bound || i64(bound) != i64(port) {return false}
	enabled, writable := false, false
	for item in capabilities {
		name, is_name := item.(json.String)
		if !is_name {return false}
		switch name {
		case "workers": enabled = true
		case "workers-write": writable = true
		}
	}
	s^ = {ready = true, port = port, enabled = enabled, writable = writable}
	copy(s.token[:], token)
	s.profile_n = copy(s.profile[:], profile)
	return true
}

// Strict without a second grammar: the parsed values must render back to
// exactly the received bytes.
@(private)
workers_snapshot_decode :: proc(data: []u8) -> (view: ww.Snapshot, ok: bool) {
	if !lw.valid_utf8(string(data)) {return {}, false}
	storage: [WORKERS_PARSE_MAX]u8
	arena: mem.Arena
	mem.arena_init(&arena, storage[:])
	a := mem.arena_allocator(&arena)
	value, err := json.parse(data, .JSON, true, a)
	if err != .None {return {}, false}
	defer json.destroy_value(value, a)
	object := value.(json.Object) or_return

	number :: proc(object: json.Object, name: string, limit: i64) -> (i64, bool) {
		v, is_integer := object[name].(json.Integer)
		if !is_integer || i64(v) < 0 || i64(v) > limit {return 0, false}
		return i64(v), true
	}
	enabled := object["enabled"].(json.Boolean) or_return
	view.enabled = bool(enabled)
	count := number(object, "count", ww.SLOTS_MAX) or_return
	if count < 1 {return {}, false}
	view.count = u8(count)
	generation := number(object, "generation", max(i64)) or_return
	view.generation = u64(generation)
	view.live = u8(number(object, "live", count) or_return)
	view.queued = u8(number(object, "queued", 1) or_return)
	view.busy = u8(number(object, "busy", 1) or_return)
	view.completed = u8(number(object, "completed", 1) or_return)
	if view.completed == 1 {
		view.result = u32(number(object, "result", i64(max(u32))) or_return)
	}
	phase := object["phase"].(json.String) or_return
	found := false
	for name, p in workers_phase {
		if name == phase {view.phase, found = p, true}
	}
	if !found {return {}, false}
	#partial switch failure in object["failure"] {
	case json.Null:
	case json.String:
		found = false
		for quoted, f in workers_failure {
			// The table holds the quoted wire form. None is the literal null.
			if f != .None && quoted[1:len(quoted) - 1] == failure {view.failure, found = f, true}
		}
		if !found {return {}, false}
	case:
		return {}, false
	}
	document: [WORKERS_SNAPSHOT_MAX]u8
	if workers_document(document[:], view) != string(data) {return {}, false}
	return view, true
}

// stale means that the host refused the session: nothing was done.
@(private)
workers_fault_of :: proc(err: Probe_Error, status: int) -> (fault: Workers_Fault, stale: bool) {
	#partial switch err {
	case .None:
		return .None, false
	case .Refused:
		return .Not_Running, false
	case .Timeout:
		return .Timeout, false
	case .Status:
		switch status {
		case 401, 403, 404: return .Refused, true
		case 409: return .Conflict, false
		case 503: return .Unavailable, false
		}
	}
	return .Invalid_Reply, false
}

when ODIN_TEST {
	// A test plays the published port and the running host on its own thread.
	// No product build has these.
	@(private, thread_local)
	test_workers_exchange: proc(port: u16, request: string, body: []u8) -> (size: int, status: int, err: Probe_Error)
	@(private, thread_local)
	test_workers_port: proc() -> (u16, bool)
	// Below the exchange: the test supplies the connected socket.
	@(private, thread_local)
	test_workers_dial: proc(port: u16) -> (net.TCP_Socket, Probe_Error)
}

@(private = "file")
workers_port :: proc(home: string) -> (u16, bool) {
	when ODIN_TEST {if test_workers_port != nil {return test_workers_port()}}
	return read_port(home)
}

@(private = "file")
workers_dial :: proc(port: u16, since: time.Tick) -> (net.TCP_Socket, Probe_Error) {
	when ODIN_TEST {if test_workers_dial != nil {return test_workers_dial(port)}}
	return dial_loopback(port, since)
}

// One exchange on a new loopback socket. since is chosen by the caller so that
// PROBE_LIMIT counted from it ends at the deadline of the whole call. pending
// admits status 202, which only a command may see.
@(private = "file")
workers_exchange :: proc(port: u16, request: string, body: []u8, since: time.Tick, pending := false) -> (size: int, status: int, err: Probe_Error) {
	when ODIN_TEST {if test_workers_exchange != nil {return test_workers_exchange(port, request, body)}}
	socket, dial_err := workers_dial(port, since)
	if dial_err != .None {return 0, 0, dial_err}
	defer net.close(socket)
	return exchange(socket, request, body, true, since, pending)
}

// An accepted and pending command counts only with a whole, valid document in
// the phase that this command leaves behind. A write is never pending.
@(private = "file")
workers_pending_ok :: proc(target: Workers_Target, status: int, reply: []u8) -> bool {
	if status != 202 {return true}
	view, ok := workers_snapshot_decode(reply)
	if !ok {return false}
	#partial switch target {
	case .Start: return view.phase == .Starting
	case .Stop: return view.phase == .Stopping
	}
	return false
}

@(private = "file")
workers_fetch :: proc(port: u16, s: ^Workers_Session, since: time.Tick) -> Workers_Fault {
	request_buf: [WORKERS_REQUEST_MAX]u8
	reply: [lw.BOOTSTRAP_BUF]u8
	defer mem.zero_explicit(raw_data(request_buf[:]), len(request_buf))
	defer mem.zero_explicit(raw_data(reply[:]), len(reply))
	request := workers_request(request_buf[:], .Bootstrap, port, "", "", {})
	size, status, err := workers_exchange(port, request, reply[:], since)
	if err != .None {
		fault, _ := workers_fault_of(err, status)
		return .Refused if fault == .Refused else fault
	}
	if !workers_bootstrap_decode(reply[:size], port, s) {return .Invalid_Reply}
	s.observation = Workers_Observation(intrinsics.atomic_add(&observations, 1) + 1)
	return .None
}

// One call: a session if needed, then the request. command is nil for a read,
// which fills view.
@(private = "file")
workers_call :: proc(home: string, s: ^Workers_Session, command: Maybe(Workers_Command), view: ^ww.Snapshot) -> Workers_Fault {
	ignore := posix.SIG_IGN
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))ignore)
	port, found := workers_port(home)
	if !found {
		workers_session_clear(s)
		return .Not_Running
	}
	since := time.tick_add(deadline_now(), WORKERS_CLIENT_LIMIT - PROBE_LIMIT)
	sent, writes := command.?
	target := Workers_Target.Read
	if writes {
		switch sent.verb {
		case .Write: target = .Write
		case .Start: target = .Start
		case .Stop: target = .Stop
		}
	}
	// Ends after at most two rounds: a refusal of a session fetched in this call
	// is final.
	for {
		fresh := false
		if !s.ready || s.port != port {
			workers_session_clear(s)
			if fault := workers_fetch(port, s, since); fault != .None {return fault}
			fresh = true
		}
		if !s.enabled {
			// Not kept: a host restarted on this port may have workers.
			s.ready = false
			return .Not_Enabled
		}
		if writes && !s.writable {return .Read_Only}

		request_buf: [WORKERS_REQUEST_MAX]u8
		reply: [WORKERS_SNAPSHOT_MAX]u8
		defer mem.zero_explicit(raw_data(request_buf[:]), len(request_buf))
		defer mem.zero_explicit(raw_data(reply[:]), len(reply))
		request := workers_request(request_buf[:], target, port, string(s.profile[:s.profile_n]), string(s.token[:]), sent.setting)
		size, status, err := workers_exchange(port, request, reply[:], since, writes)
		fault, stale := workers_fault_of(err, status)
		if stale {
			workers_session_clear(s)
			if fresh {return .Refused}
			continue
		}
		if fault == .None && !writes {
			decoded, ok := workers_snapshot_decode(reply[:size])
			if !ok {return .Invalid_Reply}
			view^ = decoded
		}
		if fault == .None && writes && !workers_pending_ok(target, status, reply[:size]) {return .Invalid_Reply}
		return fault
	}
}

// Sends c only to the host that was observed. seen is workers_observation of s
// at the time the caller showed that host. Nothing is fetched and nothing is
// sent a second time. .Refused means that the session is absent, newer than
// seen or no longer that of the running host: read again and ask again.
workers_send_bound :: proc(home: string, s: ^Workers_Session, c: Workers_Command, seen: Workers_Observation) -> Workers_Fault {
	ignore := posix.SIG_IGN
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))ignore)
	port, found := workers_port(home)
	if !found {
		workers_session_clear(s)
		return .Not_Running
	}
	since := time.tick_add(deadline_now(), WORKERS_CLIENT_LIMIT - PROBE_LIMIT)
	// A session newer than seen stays for its own caller.
	if seen == 0 || workers_observation(s) != seen {return .Refused}
	if s.port != port {
		workers_session_clear(s)
		return .Refused
	}
	if !s.enabled {return .Not_Enabled}
	if !s.writable {return .Read_Only}
	target: Workers_Target
	switch c.verb {
	case .Write: target = .Write
	case .Start: target = .Start
	case .Stop: target = .Stop
	}
	request_buf: [WORKERS_REQUEST_MAX]u8
	reply: [WORKERS_SNAPSHOT_MAX]u8
	defer mem.zero_explicit(raw_data(request_buf[:]), len(request_buf))
	defer mem.zero_explicit(raw_data(reply[:]), len(reply))
	request := workers_request(request_buf[:], target, port, string(s.profile[:s.profile_n]), string(s.token[:]), c.setting)
	size, status, err := workers_exchange(port, request, reply[:], since, true)
	fault, stale := workers_fault_of(err, status)
	if stale {workers_session_clear(s)}
	if fault == .None && !workers_pending_ok(target, status, reply[:size]) {return .Invalid_Reply}
	return fault
}

// view is meaningful only when fault is None.
workers_read :: proc(home: string, s: ^Workers_Session) -> (view: ww.Snapshot, fault: Workers_Fault) {
	fault = workers_call(home, s, nil, &view)
	return
}

workers_send :: proc(home: string, s: ^Workers_Session, c: Workers_Command) -> Workers_Fault {
	view: ww.Snapshot
	return workers_call(home, s, c, &view)
}
