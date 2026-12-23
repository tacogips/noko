#+build darwin
package main

// The one bounded loopback attempt shared by the runtime and work hosts. It owns
// the stdin token, the ephemeral IPv4 loopback bind, the announcement line, the
// deadline wait, the one reserved transport attempt and the orderly release in
// the order the runtime session wrapper dictates. Each host keeps its own schema,
// executor and read callback and passes them in. Nothing here reads a store.

import "core:net"
import "core:mem"
import "core:time"
import pdfcli "../../pdfcli"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"
import "../../../vendor/odin-graphql/graphql/transport"

// One launch secret, its authority and the listener. Keep it at a stable address
// for the whole attempt. session and principal are borrowed from the host.
Oneshot :: struct {
	token:         [CATALOG_SERVE_TOKEN_BYTES]u8,
	authority:     [32]u8,
	authority_len: int,
	listener:      net.TCP_Socket,
	listener_open: bool,
	session:       ^rs.Runtime_Session,
	principal:     rawptr,
	// Optional. Called once after the announcement line was written. False
	// aborts the attempt like a failed bind. Read-only hosts leave it nil.
	announced:     Oneshot_Announced_Proc,
	announced_ctx: rawptr,
}

Oneshot_Announced_Proc :: #type proc(ctx: rawptr) -> bool

// The mount check behind rs_prepare, supplied by the host.
Oneshot_Mount_Proc :: #type proc(ctx: rawptr) -> bool

// Identify only a request carrying the launch bearer for this authority, then
// record it in the wrapper. The principal is the host's own read-only one.
oneshot_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	shot := cast(^Oneshot)ctx
	if shot == nil || shot.session == nil || shot.principal == nil || shot.authority_len == 0 { return nil, false }
	if !serve_bearer_ok(headers, string(shot.authority[:shot.authority_len]), &shot.token) { return nil, false }
	if !rs.rs_identify(shot.session, true) { return nil, false }
	return shot.principal, true
}

// Turn the wrapper's release events into real releases: the listener first,
// then the mount and the token. Anything the wrapper did not get to release is
// released anyway, so no path leaves a descriptor or the token behind.
oneshot_close :: proc(shot: ^Oneshot, session: ^rs.Runtime_Session) {
	_ = rs.rs_stop(session)
	for _ in 0 ..< 4 {
		if !rs.rs_release(session) { break }
		if !session.base.listener_owned { oneshot_close_listener(shot) }
	}
	oneshot_close_listener(shot)
	mem.zero_explicit(raw_data(shot.token[:]), len(shot.token))
}

oneshot_close_listener :: proc(shot: ^Oneshot) {
	if shot.listener_open {
		transport.close_listener(shot.listener)
		shot.listener_open = false
	}
}

// Reads the private stdin credential of a host with its own credential form.
Oneshot_Secret_Proc :: #type proc(ctx: rawptr, out: ^[CATALOG_SERVE_TOKEN_BYTES]u8) -> bool

// Run one attempt. The caller has initialised the session and defers
// oneshot_close. Order: the stdin token, the mount check, the listener, the
// announcement, then one reserved transport attempt before the deadline.
oneshot_run :: proc(
	shot: ^Oneshot, session: ^rs.Runtime_Session, mount_ok: Oneshot_Mount_Proc, mount_ctx: rawptr,
	execute: transport.Execute_Proc, execute_ctx: rawptr, identify: transport.Identify_Proc, identify_ctx: rawptr,
	limits: gql.Limits, start: time.Tick, read_secret: Oneshot_Secret_Proc = nil, secret_ctx: rawptr = nil,
) -> int {
	got := read_secret(secret_ctx, &shot.token) if read_secret != nil else catalog_serve_secret(&shot.token)
	if !got {
		_ = rs.rs_prepare(session, false)
		return catalog_serve_fail("secret", 1)
	}
	mounted := mount_ok(mount_ctx)
	_ = rs.rs_prepare(session, mounted)
	if !mounted { return catalog_serve_fail("mount", 1) }

	listener, port, lerr := transport.listen(0)
	if lerr != nil {
		_ = rs.rs_bind(session, false)
		return catalog_serve_fail("bind", 1)
	}
	shot.listener, shot.listener_open = listener, true
	ep, eerr := net.bound_endpoint(listener)
	addr, is4 := ep.address.(net.IP4_Address)
	bound := eerr == nil && is4 && addr == net.IP4_Loopback && ep.port == port && port >= 1 && port <= 65535
	if bound {
		shot.authority_len = catalog_serve_authority(shot.authority[:], port)
		line: [64]u8
		n := 0
		for s in ([]string{"http://", string(shot.authority[:shot.authority_len]), "/graphql\n"}) { copy(line[n:], s); n += len(s) }
		bound = pdfcli.write_all(.Out, string(line[:n]))
		if bound && shot.announced != nil { bound = shot.announced(shot.announced_ctx) }
	}
	if !bound {
		oneshot_close_listener(shot)
		_ = rs.rs_bind(session, false)
		return catalog_serve_fail("bind", 1)
	}
	_ = rs.rs_bind(session, true)

	for {
		switch catalog_serve_wait(listener, start) {
		case .Expired: return 124
		case .Failed: return catalog_serve_fail("accept", 1)
		case .Idle: continue
		case .Ready:
		}
		// The one attempt is reserved before the transport is entered, so a
		// failed authentication or a disconnect uses it up too.
		if !rs.rs_begin(session) { return catalog_serve_fail("serve", 1) }
		_, serr := transport.serve_one_with_executor(listener, execute, execute_ctx, identify, identify_ctx, limits, context.allocator)
		// An interrupted read is a settled Unavailable, never a lost grant.
		if session.read == .Granted { _ = rs.rs_settle(session, false) }
		fatal := serr != .None && serr != .Io
		_ = rs.rs_finish(session, !fatal)
		if fatal { return catalog_serve_fail("serve", 1) }
		return 1 if serr == .Io else 0
	}
}
