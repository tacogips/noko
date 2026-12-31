package providertransport

// Borrowed http.Dialer of the provider HTTPS transport
// (docs/migration/noko-provider-transport.md). One session admits one dial and
// one connection attempt. All native effects live in the per-platform files.
// This file owns session state, clocks, stop checks and the http.Conn surface.

import "core:mem"
import "core:time"
import "../../vendor/odin-http-client/odin/http"

@(private)
MAGIC :: u32(0x50545331)

// Bounded control inputs. All probes are required. `now_ms` and `end_ms` share
// one host absolute millisecond domain. Callbacks are serialized and must not
// call back into the session.
Control :: struct {
	ctx:       rawptr,
	cancelled: proc(ctx: rawptr) -> bool,
	revoked:   proc(ctx: rawptr) -> bool,
	now_ms:    proc(ctx: rawptr) -> i64,
	end_ms:    i64,
}

Open_Status :: enum u8 {
	Ok,
	Unsupported,
	Unknown_Destination,
	Invalid_Model,
	Invalid_Control,
	Time,
	Allocation,
}

// Opaque owner handle. Nil when absent or released.
Handle :: distinct rawptr

// Facts that the pure session cannot hold. None carries names or addresses.
Facts :: struct {
	alloc_failed:   bool,
	cleanup_failed: bool,
	reentry:        bool,
	io_failed:      bool,
	fired:          bool, // a guard expiry was latched
	clock:          Time_Fault,
}

Result :: struct {
	stage:           Stage,
	fault:           Fault,
	dest:            Destination,
	dials:           u8,
	connects:        u8,
	resolver_starts: u8,
	writes:          u32,
	possible_write:  bool,
	pin_set:         bool,
	facts:           Facts,
}

// Outcome of one native step or stop check.
@(private)
Op :: enum u8 {
	Ok,
	Eof,
	Timeout,
	Cancelled,
	Revoked,
	Clock,
	Alloc,
	Failed,
}

@(private)
State :: struct {
	magic:      u32,
	allocator:  mem.Allocator,
	sess:       Session,
	dest:       Destination,
	model:      [MAX_MODEL_BYTES]u8,
	model_len:  int,
	ctl:        Control,
	start_ns:   i64,
	turn_end:   i64,
	prev_ns:    i64,
	phase_end:  i64,
	op_end:     i64, // zero when no per operation limit is active
	busy:       bool,
	closed:     bool, // I/O is disarmed for good
	facts:      Facts,
	answers:    [MAX_ANSWER_RECORDS]Addr,
	native:     Native,
}

// Creates one session. Call immediately before http.perform_with because the
// monotonic start and the turn end are captured here. Other platforms return
// Unsupported before any effect.
open :: proc(dest: Destination, model: string, ctl: Control, allocator := context.allocator) -> (h: Handle, status: Open_Status) {
	when !NATIVE_SUPPORTED {
		return nil, .Unsupported
	}
	if host_of(dest) == "" { return nil, .Unknown_Destination }
	if len(model) > MAX_MODEL_BYTES || (dest == .Gemini && !model_valid(model)) { return nil, .Invalid_Model }
	if ctl.cancelled == nil || ctl.revoked == nil || ctl.now_ms == nil { return nil, .Invalid_Control }

	host_now := ctl.now_ms(ctl.ctx)
	if host_now < 0 || ctl.end_ms <= host_now { return nil, .Time }
	span, span_ok := ms_to_ns(ctl.end_ms - host_now)
	if !span_ok { return nil, .Time }
	mono := tick_ns()
	if mono < 0 || mono > max(i64) - span { return nil, .Time }

	st, aerr := new(State, allocator)
	if aerr != nil { return nil, .Allocation }
	st.magic = MAGIC
	st.allocator = allocator
	st.sess = session_new(dest)
	st.dest = dest
	copy(st.model[:], model)
	st.model_len = len(model)
	st.ctl = ctl
	st.start_ns = mono
	st.prev_ns = mono
	st.turn_end = mono + span
	st.phase_end = mono + span
	native_init(st)
	return Handle(rawptr(st)), .Ok
}

// The returned dialer borrows the session and dies with release.
dialer :: proc(h: Handle) -> http.Dialer {
	return http.Dialer{user = rawptr(h), dial = dial_proc}
}

inspect :: proc(h: Handle) -> (r: Result, ok: bool) {
	st := state_of(rawptr(h))
	if st == nil { return {}, false }
	return Result{
		stage           = st.sess.stage,
		fault           = st.sess.fault,
		dest            = st.sess.dest,
		dials           = st.sess.dials,
		connects        = st.sess.connects,
		resolver_starts = st.sess.resolver_starts,
		writes          = st.sess.writes,
		possible_write  = st.sess.possible_write,
		pin_set         = st.sess.pin_set,
		facts           = st.facts,
	}, true
}

// Idempotent cleanup of unused sessions and partial setup. Wipes the storage,
// frees it once with the allocator of open and invalidates the owner handle.
// A call from inside a callback is refused and leaves the handle valid.
release :: proc(h: ^Handle) {
	if h == nil || h^ == nil { return }
	st := state_of(rawptr(h^))
	if st == nil { h^ = nil; return }
	if st.busy {
		st.facts.reentry = true
		return
	}
	h^ = nil
	st.busy = true
	native_close(st)
	st.sess = session_release(st.sess)
	a := st.allocator
	mem.zero_explicit(st, size_of(State))
	free(st, a)
}

@(private)
state_of :: proc(user: rawptr) -> ^State {
	st := (^State)(user)
	if st == nil || st.magic != MAGIC { return nil }
	return st
}

@(private)
real_tick_ns :: proc() -> i64 {
	return time.tick_now()._nsec
}

// Trace builds pin the clock to the step timestamp of the replay adapter. Normal
// builds compile the branch out.
@(private)
tick_ns :: proc() -> i64 {
	when NATIVE_SUPPORTED {
		when TRACE_ENABLED {
			if trace_clock_active { return trace_clock_ns }
		}
	}
	return real_tick_ns()
}

// ---------------------------------------------------------------- stops

@(private)
latch :: proc(st: ^State, f: Fault) {
	st.sess = session_stop(st.sess, f)
}

@(private)
latch_policy :: proc(st: ^State) {
	st.sess = session_stop(st.sess, .Policy)
}

@(private)
effective_end :: proc(st: ^State) -> i64 {
	e := min(st.phase_end, st.turn_end)
	if st.op_end > 0 && st.op_end < e { e = st.op_end }
	return e
}

// Wait slice in whole milliseconds, rounded down so a wait never overshoots.
@(private)
slice_ms :: proc(st: ^State) -> u32 {
	return u32(wait_slice(tick_ns(), effective_end(st)) / MS_TO_NS)
}

// Reads the clock once and checks it against the turn end and the last read.
@(private)
clock_step :: proc(st: ^State) -> Op {
	now := tick_ns()
	cf := clock_check(st.start_ns, st.prev_ns, now, st.turn_end)
	switch cf {
	case .None:
		st.prev_ns = now
		return .Ok
	case .Exhausted:
		st.facts.fired = true
		latch(st, .Timeout)
		return .Timeout
	case .Regression, .Overflow, .Epoch:
		st.facts.clock = cf
		latch_policy(st)
		return .Clock
	}
	return .Ok
}

// Order on a fresh tie is cancellation, absolute expiry, revocation, then
// phase expiry. The first stop is latched and ends all further work.
@(private)
check :: proc(st: ^State) -> Op {
	if st.sess.stage == .Terminal || st.sess.stage == .Released { return .Failed }
	if st.ctl.cancelled(st.ctl.ctx) {
		latch(st, .Cancelled)
		return .Cancelled
	}
	if op := clock_step(st); op != .Ok { return op }
	if st.ctl.revoked(st.ctl.ctx) {
		latch(st, .Revoked)
		return .Revoked
	}
	// Time spent in the callbacks counts against every end.
	if op := clock_step(st); op != .Ok { return op }
	now := st.prev_ns
	if now >= st.phase_end || (st.op_end > 0 && now >= st.op_end) {
		st.facts.fired = true
		latch(st, .Timeout)
		return .Timeout
	}
	return .Ok
}

// Guard for every application send attempt including partial ones.
@(private)
write_guard :: proc(st: ^State) -> Op {
	s, ok := session_write(st.sess, tick_ns(), effective_end(st))
	st.sess = s
	if ok { return .Ok }
	if s.fault == .Timeout {
		st.facts.fired = true
		return .Timeout
	}
	return .Failed
}

// ---------------------------------------------------------------- dial

// The pinned client already normalized the limits before the custom dial:
// zero connect and request took their defaults and zero idle took request.
// Only visible values are judged here and never normalized again. Anything
// non positive or above its cap is unsafe, a tighter value is honored.
@(private)
limits_safe :: proc "contextless" (l: http.Limits) -> bool {
	return l.connect > 0 && i64(l.connect) <= CONNECT_CAP_NS &&
		l.request > 0 && i64(l.request) <= HEAD_CAP_NS &&
		l.idle > 0 && i64(l.idle) <= IDLE_CAP_NS
}

// Dial through TLS ends at start plus the smaller of connect and request.
@(private)
dial_end :: proc(st: ^State, l: http.Limits) -> (end: i64, ok: bool) {
	if !limits_safe(l) { return 0, false }
	e, f := phase_end(st.start_ns, min(i64(l.connect), i64(l.request)), st.turn_end)
	return e, f == .None
}

// The final head ends at start plus request.
@(private)
head_end :: proc(st: ^State, l: http.Limits) -> (end: i64, ok: bool) {
	if !limits_safe(l) { return 0, false }
	e, f := phase_end(st.start_ns, i64(l.request), st.turn_end)
	return e, f == .None
}

@(private)
dial_fail :: proc(st: ^State, op: Op, otherwise: http.Error, phase: http.Phase) -> (http.Conn, http.Error, http.Phase) {
	native_close(st)
	// A failed dial never leaves a live session. The first fault is kept.
	if st.sess.stage != .Terminal && st.sess.stage != .Released {
		switch {
		case op == .Timeout:   st.sess = session_stop(st.sess, .Timeout)
		case op == .Cancelled: st.sess = session_stop(st.sess, .Cancelled)
		case op == .Revoked:   st.sess = session_stop(st.sess, .Revoked)
		case phase == .Handshake && st.sess.stage == .Peer_Verified:
			st.sess = session_tls(st.sess, .Protocol)
		case:
			latch_policy(st)
		}
	}
	e := otherwise
	switch op {
	case .Ok, .Eof, .Failed:
	case .Timeout:   e = .Timeout
	case .Cancelled: e = .Cancelled
	case .Revoked:   e = .Cancelled
	case .Clock:     e = .Invalid_Input
	case .Alloc:
		st.facts.alloc_failed = true
		latch_policy(st)
		e = .Allocation
	}
	return {}, e, phase
}

@(private)
dial_proc :: proc(user: rawptr, t: ^http.Target, l: http.Limits) -> (http.Conn, http.Error, http.Phase) {
	st := state_of(user)
	if st == nil { return {}, .Policy_Denied, .Dial }
	if st.busy {
		st.facts.reentry = true
		return {}, .Policy_Denied, .Dial
	}
	st.busy = true
	defer st.busy = false
	return dial_locked(st, t, l)
}

@(private)
dial_locked :: proc(st: ^State, t: ^http.Target, l: http.Limits) -> (http.Conn, http.Error, http.Phase) {
	// The dial is spent before any callback or effect.
	denial := target_check(st.dest, t, string(st.model[:st.model_len]))
	st.sess = session_dial(st.sess, denial)
	if st.sess.stage != .Dialing { return {}, .Policy_Denied, .Dial }

	end, end_ok := dial_end(st, l)
	if !end_ok {
		latch_policy(st)
		return {}, .Invalid_Input, .Dial
	}
	st.phase_end = end
	st.op_end = 0

	// The dial only claims the reservation made before it. It never starts a
	// child, and without a live matching reservation it fails closed before any
	// resolution, connect or handshake.
	if op := native_prepare(st, l); op != .Ok { return dial_fail(st, op, .Tls_Protocol, .Dial) }
	if op := check(st); op != .Ok { return dial_fail(st, op, .Policy_Denied, .Dial) }

	n, rop := native_resolve(st, host_of(st.dest))
	if rop != .Ok {
		st.sess = session_resolved(st.sess, nil)
		return dial_fail(st, rop, .Resolution, .Dial)
	}
	st.sess = session_resolved(st.sess, st.answers[:n])
	if st.sess.stage != .Resolved { return dial_fail(st, .Failed, .Resolution, .Dial) }

	if op := check(st); op != .Ok { return dial_fail(st, op, .Policy_Denied, .Dial) }
	if st.sess.connects != 0 { return dial_fail(st, .Failed, .Policy_Denied, .Dial) }
	cop := native_connect(st)
	st.sess = session_connected(st.sess, cop == .Ok)
	if cop != .Ok { return dial_fail(st, cop, .Connect, .Dial) }

	if !peer_matches(st) { return dial_fail(st, .Failed, .Policy_Denied, .Dial) }
	if op := check(st); op != .Ok { return dial_fail(st, op, .Policy_Denied, .Dial) }

	tres, top := native_tls(st, t.host)
	if top != .Ok { return dial_fail(st, top, .Tls_Protocol, .Handshake) }
	st.sess = session_tls(st.sess, tres)
	if st.sess.stage != .Secure {
		e := http.Error.Tls_Protocol
		if st.sess.fault == .Tls_Validation { e = .Tls_Validation }
		return dial_fail(st, .Failed, e, .Handshake)
	}

	// Recheck the same socket before the connection is handed out.
	if !peer_matches(st) {
		latch_policy(st)
		return dial_fail(st, .Failed, .Policy_Denied, .Handshake)
	}
	if op := check(st); op != .Ok { return dial_fail(st, op, .Policy_Denied, .Handshake) }

	hend, hok := head_end(st, l)
	if !hok {
		latch_policy(st)
		return dial_fail(st, .Failed, .Invalid_Input, .Handshake)
	}
	st.phase_end = hend
	st.op_end = 0
	conn := http.Conn{
		user         = st,
		read         = conn_read,
		write        = conn_write,
		set_timeout  = conn_set_timeout,
		set_deadline = conn_set_deadline,
		fired        = conn_fired,
		close        = conn_close,
		now          = conn_now,
		start        = st.start_ns,
	}
	return conn, .None, .Handshake
}

// Full tuple comparison of the actual peer against the pin.
@(private)
peer_matches :: proc(st: ^State) -> bool {
	a, port, ok := native_peer(st)
	if !ok { a, port = Addr{}, 0 }
	st.sess = session_peer_check(st.sess, a, port)
	return st.sess.stage != .Terminal
}

// Compares without moving the stage when the tuple matches again after the
// first verification. A mismatch is a permanent peer fault.
@(private)
session_peer_check :: proc(s: Session, peer: Addr, port: u16) -> Session {
	if s.stage == .Connected { return session_peer(s, peer, port) }
	if !s.pin_set || !addr_equal(s.pin, peer, PUBLIC_PORT, port) { return session_stop(s, .Policy) }
	return s
}

// ---------------------------------------------------------------- conn

@(private)
io_status :: proc(op: Op, n: int) -> http.Io_Status {
	switch op {
	case .Ok:
		if n > 0 { return .Ok }
		return .Error
	case .Eof:     return .Eof
	case .Timeout: return .Timeout
	case .Cancelled, .Revoked, .Clock, .Alloc, .Failed:
	}
	return .Error
}

@(private)
conn_enter :: proc(user: rawptr) -> ^State {
	st := state_of(user)
	if st == nil { return nil }
	if st.busy {
		st.facts.reentry = true
		latch_policy(st)
		return nil
	}
	if st.closed || st.sess.stage != .Secure || st.sess.fault != .None { return nil }
	st.busy = true
	return st
}

@(private)
conn_read :: proc(user: rawptr, buf: []u8) -> (int, http.Io_Status) {
	st := conn_enter(user)
	if st == nil { return 0, .Error }
	defer st.busy = false // every successful entry leaves, an empty buffer included
	if len(buf) == 0 { return 0, .Error }
	n, op := native_read(st, buf)
	st.op_end = 0
	if op == .Failed && st.sess.fault == .None {
		st.facts.io_failed = true
		latch_policy(st)
	}
	return n, io_status(op, n)
}

@(private)
conn_write :: proc(user: rawptr, buf: []u8) -> (int, http.Io_Status) {
	st := conn_enter(user)
	if st == nil { return 0, .Error }
	defer st.busy = false // every successful entry leaves, an empty buffer included
	if len(buf) == 0 { return 0, .Error }
	n, op := native_write(st, buf)
	st.op_end = 0
	if op == .Failed && st.sess.fault == .None {
		st.facts.io_failed = true
		latch_policy(st)
	}
	return n, io_status(op, n)
}

// Further limits the next operation. Zero or negative never extends time.
@(private)
conn_set_timeout :: proc(user: rawptr, d: time.Duration) -> bool {
	st := state_of(user)
	if st == nil || d <= 0 { return false }
	now := tick_ns()
	if i64(d) > max(i64) - now { return false }
	st.op_end = now + i64(d)
	return true
}

// Replaces the active phase end with the absolute end that the pinned
// exchange chose for its phase, clipped to the immutable turn end. The head
// wait keeps one end, and only decoded payload progress supplies a later one.
// The adapter never infers a phase and never adds time. An end before the
// session start, negative ones included, clamps to the start and is already
// expired at every reading that has not regressed.
@(private)
conn_set_deadline :: proc(user: rawptr, deadline: i64) {
	st := state_of(user)
	if st == nil { return }
	st.phase_end = min(max(deadline, st.start_ns), st.turn_end)
}

// The exchange detects expiry itself through fired and now, sometimes without
// another read or write. Both therefore run the stop checks on a live Secure
// session, so every expiry the exchange can see is also latched here. A closed,
// faulted or not yet Secure session is only observed. checked is true when the
// checks ran and passed.
@(private)
conn_sync :: proc(st: ^State) -> (checked: bool) {
	if st.busy {
		st.facts.reentry = true
		return false
	}
	if st.closed || st.sess.stage != .Secure || st.sess.fault != .None { return false }
	st.busy = true
	defer st.busy = false
	return check(st) == .Ok
}

@(private)
conn_fired :: proc(user: rawptr) -> bool {
	st := state_of(user)
	if st == nil { return false }
	conn_sync(st)
	return st.facts.fired
}

// After passing checks this is the very reading they proved to be before every
// end. A second reading could pass the deadline without anything being latched.
@(private)
conn_now :: proc(user: rawptr) -> i64 {
	st := state_of(user)
	if st != nil && conn_sync(st) { return st.prev_ns }
	return tick_ns()
}

// Disarms I/O, tears native handles down and closes the descriptor once. It
// never waits for the peer. Storage stays until release.
@(private)
conn_close :: proc(user: rawptr) {
	st := state_of(user)
	if st == nil { return }
	if st.busy {
		st.facts.reentry = true
		return
	}
	st.busy = true
	defer st.busy = false
	native_close(st)
	st.closed = true
}
