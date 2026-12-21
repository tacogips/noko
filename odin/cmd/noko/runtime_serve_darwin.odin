#+build darwin
package main

// Runtime mode of `noko workflow serve`:
//
//   noko workflow serve --runtime N --store ROOT --once
//
// One authenticated loopback GraphQL read of one operator-selected saved run.
// The mode is selected by a leading --runtime, after the any-position
// --catalog dispatch. Mixed modes, extra grants, duplicate flags, a missing
// --once and invalid operands exit 2 before stdin is read or anything binds.
// Order: signals and the 60 second deadline, the stdin token, the mount check,
// then the listener. The run never creates, repairs, resumes, launches or
// writes anything; the only store access is the one read the session wrapper
// grants. Every orderly exit closes the listener, releases the mount and zeroes
// the token, in the order the wrapper's release events dictate.

import "core:net"
import "core:mem"
import "core:time"
import pdfcli "../../pdfcli"
import runhost "../../runhost"
import rs "../../runtimesession"
import "../../../vendor/odin-graphql/graphql/transport"

RUNTIME_SERVE_USAGE :: "usage: noko workflow serve --runtime N --store ROOT --once\n"
RUNTIME_SERVE_HELP :: `usage: noko workflow serve --runtime N --store ROOT --once
Serve one confirmed session receipt on 127.0.0.1 over GraphQL. N is the run id
(a positive decimal) and ROOT an absolute private store. Nothing launches,
resumes, repairs or writes a run. stdin carries exactly 64 lowercase hex
characters and one LF, then EOF; the request sends it as
"Authorization: Bearer <secret>". On success stdout receives one line,
http://127.0.0.1:PORT/graphql. Exactly one request is served, the server
stops after 60 seconds (hard alarm at 61), and the response is at most 64 KiB.
Query: { sessionStatus { sessionId revision terminal { cause } } }
One root field and a document of at most 8 KiB. sessionId and revision are
decimal strings; terminal is null for a confirmed nonterminal receipt,
otherwise its cause. A missing, denied, corrupt or stale receipt answers with
the RESOLVER error and null data, with no read detail.
`

Runtime_Serve_Options :: struct {
	run_id: u64,
	root:   string, // borrowed from argv
}

// Match the borrowed tail literally: `--runtime N --store ROOT --once`, or
// `--runtime --help`. Anything else is invalid.
runtime_serve_parse :: proc(tail: []string) -> (opts: Runtime_Serve_Options, help: bool, ok: bool) {
	if len(tail) == 2 && tail[0] == "--runtime" && tail[1] == "--help" { return {}, true, true }
	if len(tail) != 5 || tail[0] != "--runtime" || tail[2] != "--store" || tail[4] != "--once" { return {}, false, false }
	id, id_ok := runhost.canonical_run_id(tail[1])
	if !id_ok || !runhost.root_spelling_ok(tail[3]) { return {}, false, false }
	return Runtime_Serve_Options{run_id = id, root = tail[3]}, false, true
}

Runtime_Serve :: struct {
	server:        Runtime_Server,
	token:         [CATALOG_SERVE_TOKEN_BYTES]u8,
	authority:     [32]u8,
	authority_len: int,
	listener:      net.TCP_Socket,
	listener_open: bool,
}

// Identify only a request carrying the launch bearer for this authority, then
// record it in the wrapper. The principal is the host's own read-only one.
runtime_serve_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	serve := cast(^Runtime_Serve)ctx
	if serve == nil || serve.authority_len == 0 { return nil, false }
	if !serve_bearer_ok(headers, string(serve.authority[:serve.authority_len]), &serve.token) { return nil, false }
	if !rs.rs_identify(&serve.server.session, true) { return nil, false }
	return runtime_principal(&serve.server), true
}

// Turn the wrapper's release events into real releases: the listener first,
// then the mount and the token. Anything the wrapper did not get to release is
// released anyway, so no path leaves a descriptor or the token behind.
@(private = "file")
runtime_serve_close :: proc(serve: ^Runtime_Serve) {
	_ = rs.rs_stop(&serve.server.session)
	for _ in 0 ..< 4 {
		if !rs.rs_release(&serve.server.session) { break }
		if !serve.server.session.base.listener_owned { runtime_serve_close_listener(serve) }
	}
	runtime_serve_close_listener(serve)
	mem.zero_explicit(raw_data(serve.token[:]), len(serve.token))
	serve.server.schema = {}
}

@(private = "file")
runtime_serve_close_listener :: proc(serve: ^Runtime_Serve) {
	if serve.listener_open {
		transport.close_listener(serve.listener)
		serve.listener_open = false
	}
}

// Entry for argv after `workflow serve` when it begins with --runtime.
runtime_serve_main :: proc(tail: []string) -> int {
	opts, help, ok := runtime_serve_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, RUNTIME_SERVE_USAGE)
		return 2
	}
	if help { return 0 if pdfcli.write_all(.Out, RUNTIME_SERVE_HELP) else 1 }
	start := time.tick_now()
	if !catalog_serve_signals() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	return runtime_serve_run(opts, start)
}

@(private = "file")
runtime_serve_run :: proc(opts: Runtime_Serve_Options, start: time.Tick) -> int {
	serve: Runtime_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	if !runtime_server_init(&serve.server, opts.root, opts.run_id, runtime_read_confirmed, nil) {
		return catalog_serve_fail("operands", 1)
	}
	defer runtime_serve_close(&serve)
	if !catalog_serve_secret(&serve.token) {
		_ = rs.rs_prepare(&serve.server.session, false)
		return catalog_serve_fail("secret", 1)
	}
	mounted := runtime_server_mount_ok(&serve.server)
	_ = rs.rs_prepare(&serve.server.session, mounted)
	if !mounted { return catalog_serve_fail("mount", 1) }

	listener, port, lerr := transport.listen(0)
	if lerr != nil {
		_ = rs.rs_bind(&serve.server.session, false)
		return catalog_serve_fail("bind", 1)
	}
	serve.listener, serve.listener_open = listener, true
	ep, eerr := net.bound_endpoint(listener)
	addr, is4 := ep.address.(net.IP4_Address)
	bound := eerr == nil && is4 && addr == net.IP4_Loopback && ep.port == port && port >= 1 && port <= 65535
	if bound {
		serve.authority_len = catalog_serve_authority(serve.authority[:], port)
		line: [64]u8
		n := 0
		for s in ([]string{"http://", string(serve.authority[:serve.authority_len]), "/graphql\n"}) { copy(line[n:], s); n += len(s) }
		bound = pdfcli.write_all(.Out, string(line[:n]))
	}
	if !bound {
		runtime_serve_close_listener(&serve)
		_ = rs.rs_bind(&serve.server.session, false)
		return catalog_serve_fail("bind", 1)
	}
	_ = rs.rs_bind(&serve.server.session, true)

	limits := runtime_limits()
	for {
		switch catalog_serve_wait(listener, start) {
		case .Expired: return 124
		case .Failed: return catalog_serve_fail("accept", 1)
		case .Idle: continue
		case .Ready:
		}
		// The one attempt is reserved before the transport is entered, so a
		// failed authentication or a disconnect uses it up too.
		if !rs.rs_begin(&serve.server.session) { return catalog_serve_fail("serve", 1) }
		_, serr := transport.serve_one_with_executor(listener, runtime_server_execute_proc, rawptr(&serve.server), runtime_serve_identify, rawptr(&serve), limits, context.allocator)
		// An interrupted read is a settled Unavailable, never a lost grant.
		if serve.server.session.read == .Granted { _ = rs.rs_settle(&serve.server.session, false) }
		fatal := serr != .None && serr != .Io
		_ = rs.rs_finish(&serve.server.session, !fatal)
		if fatal { return catalog_serve_fail("serve", 1) }
		return 1 if serr == .Io else 0
	}
}
