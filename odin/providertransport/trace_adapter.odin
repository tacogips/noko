#+build darwin
package providertransport

// Replay trace adapter (tests/provider_transport/consumer). Compiled only with
// -define:PROVIDER_TRANSPORT_TRACE=true. Default builds contain no symbol of it
// and export nothing new.
//
// The adapter owns no decision. Every verdict comes from the production
// procedures of this package: open, release, target_check, session_*, check,
// write_guard, effective_end, dial_end, head_end, resolver_finish,
// classify_delivery, dial_fail, dial_proc, conn_enter, conn_close,
// conn_set_timeout, conn_set_deadline and io_status. It only
//
//   1. sequences those procedures in the order of dial_locked and native_*,
//   2. substitutes the native effects that cannot run offline (trust child
//      launch, async resolver start, numeric connect, getpeername, TLS record
//      I/O) with the smallest stand-in that feeds the same procedure, and
//   3. maps a virtual clock onto the monotonic clock that `check` reads.
//
// Clock mapping. check, write_guard and conn_set_timeout read tick_ns()
// directly. Before each operation the adapter reads the real clock once as R,
// stores every time field as R + (virtual - virtual_now) and pins tick_ns() to
// R until the operation ends. A virtual end equal to the virtual now is then
// exactly the reading, so production decides equality. After the call each
// field is floored to a whole tick. An operation slower than TRACE_SKEW_NS of
// real time sets `skew` and the replay must discard the run.
//
// See tests/provider_transport/consumer/README.md for the protocol, the
// mapping to Session.qnt and every known mismatch.

import "../../vendor/odin-http-client/odin/http"

@(private)
TRACE_ENABLED :: #config(PROVIDER_TRANSPORT_TRACE, false)

// Keeps the HTTP import used when the adapter is compiled out.
@(private)
Trace_Http_Error :: http.Error

when TRACE_ENABLED {

@(private)
TRACE_TICK_NS :: SECOND_NS
@(private)
TRACE_SKEW_NS :: 250 * MS_TO_NS
@(private)
TRACE_F_GETFD :: 1

// Set from trace_begin to trace_finish, see tick_ns.
@(private)
trace_clock_active: bool
@(private)
trace_clock_ns: i64

@(private)
trace_port_cancels: int
// Bit i is set once the native cancel of family port i + 1 ran. A second cancel
// of one port, which the Darwin API forbids after a delivery or a cancel, is
// kept apart in `trace_double_cancel`.
@(private)
trace_cancel_mask: u32
@(private)
trace_double_cancel: bool

@(private)
trace_port_cancel :: proc "c" (port: u32) {
	trace_port_cancels += 1
	if port < 1 || port > 2 {
		trace_double_cancel = true
		return
	}
	bit := u32(1) << (port - 1)
	if trace_cancel_mask & bit != 0 { trace_double_cancel = true }
	trace_cancel_mask |= bit
}

Trace_Tls :: enum u8 {
	Ok,
	Validation,
	Protocol,
	Stall, // handshake does not finish, only time or a stop can end it
}

Trace_Read :: enum u8 {
	Head,
	Metadata,
	Payload,
	Eof,
	Truncated,
}

// Plain result of one operation. Names are those of the production enums.
Trace_Out :: struct {
	res:      string, // http.Error, Io_Status or step name, see the README
	phase:    string, // http.Phase of a dial failure, else empty
	op:       string, // production Op behind the result when there is one
	n:        int, // I/O progress
	end:      i64, // effective end that guarded an attempted write, ns, virtual
	guarded:  bool, // a write attempt passed or failed write_guard
	unmapped: string, // non-empty when production has no path for the step
}

// Everything the replay may compare. Times are virtual nanoseconds.
Trace_Obs :: struct {
	inspect_ok:    bool,
	r:             Result,
	pin:           Addr,
	start:         i64,
	prev:          i64,
	turn_end:      i64,
	phase_end:     i64,
	op_end:        i64,
	busy:          bool,
	closed:        bool,
	handed:        bool,
	released:      bool,
	fd_open:       bool,
	fd_closes:     int,
	stray_close:   bool,
	sentinel_same: bool,
	resolver_live: bool,
	ports_live:    int, // native resolver ports with no delivery and no cancel
	port_cancels:  int,
	cancel_mask:   u32,
	double_cancel: bool,
	cancel_polls:  int,
	revoke_polls:  int,
	skew:          bool,
}

Trace :: struct {
	h:             Handle,
	st:            ^State,
	cancelled:     bool,
	revoked:       bool,
	cancel_polls:  int,
	revoke_polls:  int,
	delta:         i64,
	anchor:        i64,
	v_start:       i64,
	v_prev:        i64,
	v_turn:        i64,
	v_phase:       i64,
	v_op:          i64,
	skew:          bool,
	handed:        bool,
	released:      bool,
	fd:            i32,
	fd_closed:     bool,
	fd_closes:     int,
	sentinel:      i32,
	sentinel_same: bool,
	stray_close:   bool,
	base_cancels:  int,
	obs:           Trace_Obs,
}

@(private)
trace_cancelled :: proc(ctx: rawptr) -> bool {
	t := (^Trace)(ctx)
	t.cancel_polls += 1
	return t.cancelled
}

@(private)
trace_revoked :: proc(ctx: rawptr) -> bool {
	t := (^Trace)(ctx)
	t.revoke_polls += 1
	return t.revoked
}

@(private)
trace_now_ms :: proc(ctx: rawptr) -> i64 {
	return 0
}

@(private)
floor_tick :: proc(x: i64) -> i64 {
	return x - ((x % TRACE_TICK_NS) + TRACE_TICK_NS) % TRACE_TICK_NS
}

// Opens one session through the production `open` (a .None destination is
// built from session_new as open refuses it). turn_ticks is the turn end.
trace_open :: proc(t: ^Trace, dest: Destination, model: string, turn_ticks: i64, allocator := context.allocator) -> Open_Status {
	t^ = Trace{fd = -1, sentinel = -1}
	ctl := Control{
		ctx       = t,
		cancelled = trace_cancelled,
		revoked   = trace_revoked,
		now_ms    = trace_now_ms,
		end_ms    = turn_ticks * 1000,
	}
	t.base_cancels = trace_port_cancels
	trace_cancel_mask = 0
	trace_double_cancel = false
	if dest == .None {
		st, aerr := new(State, allocator)
		if aerr != nil { return .Allocation }
		mono := real_tick_ns()
		st.magic = MAGIC
		st.allocator = allocator
		st.sess = session_new(dest)
		st.dest = dest
		st.ctl = ctl
		st.start_ns = mono
		st.prev_ns = mono
		st.turn_end = mono + turn_ticks * SECOND_NS
		st.phase_end = st.turn_end
		native_init(st)
		t.h = Handle(rawptr(st))
	} else {
		h, status := open(dest, model, ctl, allocator)
		if status != .Ok { return status }
		t.h = h
	}
	t.st = state_of(rawptr(t.h))
	if t.st == nil { return .Allocation }
	// Virtual zero is the session start. trace_finish reads the turn end that
	// open computed from the millisecond domain back as virtual time.
	t.delta = t.st.start_ns
	trace_finish(t)
	return .Ok
}

trace_signal :: proc(t: ^Trace, cancel: bool) {
	if cancel { t.cancelled = true } else { t.revoked = true }
}

@(private)
trace_begin :: proc(t: ^Trace, now_ticks: i64) {
	st := t.st
	if st == nil { return }
	t.anchor = real_tick_ns()
	t.delta = t.anchor - now_ticks * TRACE_TICK_NS
	st.start_ns = t.v_start + t.delta
	st.prev_ns = t.v_prev + t.delta
	st.turn_end = t.v_turn + t.delta
	st.phase_end = t.v_phase + t.delta
	st.op_end = 0 if t.v_op == 0 else t.v_op + t.delta
	trace_clock_ns = t.anchor
	trace_clock_active = true
}

@(private)
trace_fd_sync :: proc(t: ^Trace) {
	if t.fd >= 0 && !t.fd_closed && c_fcntl(t.fd, TRACE_F_GETFD) < 0 {
		t.fd_closed = true
		t.fd_closes += 1
		// Occupy the lowest free descriptor. A second close of the same number
		// would now close this sentinel and be seen below.
		t.sentinel = c_socket(AF_INET, SOCK_STREAM, 0)
		t.sentinel_same = t.sentinel == t.fd
	}
	if t.sentinel >= 0 && c_fcntl(t.sentinel, TRACE_F_GETFD) < 0 {
		t.stray_close = true
		t.sentinel = -1
	}
}

// Normalizes the virtual clock, probes descriptors and fills the observation.
@(private)
trace_finish :: proc(t: ^Trace) {
	// Unpinned first, so no early return can leave the clock frozen.
	trace_clock_active = false
	trace_fd_sync(t)
	o := &t.obs
	o.released = t.released
	o.handed = t.handed
	o.fd_open = t.fd >= 0 && !t.fd_closed
	o.fd_closes = t.fd_closes
	o.stray_close = t.stray_close
	o.sentinel_same = t.sentinel_same
	o.port_cancels = trace_port_cancels - t.base_cancels
	o.cancel_mask = trace_cancel_mask
	o.double_cancel = trace_double_cancel
	o.cancel_polls = t.cancel_polls
	o.revoke_polls = t.revoke_polls
	if t.released || t.st == nil {
		o.inspect_ok = false
		o.released = true
		o.busy = false
		o.resolver_live = false
		o.ports_live = 0
		return
	}
	st := t.st
	if real_tick_ns() - t.anchor >= TRACE_SKEW_NS && t.anchor != 0 { t.skew = true }
	t.v_start = floor_tick(st.start_ns - t.delta)
	t.v_prev = floor_tick(st.prev_ns - t.delta)
	t.v_turn = floor_tick(st.turn_end - t.delta)
	t.v_phase = floor_tick(st.phase_end - t.delta)
	t.v_op = 0 if st.op_end == 0 else floor_tick(st.op_end - t.delta)
	r, ok := inspect(t.h)
	o.inspect_ok = ok
	o.r = r
	o.pin = st.sess.pin
	o.start = t.v_start
	o.prev = t.v_prev
	o.turn_end = t.v_turn
	o.phase_end = t.v_phase
	o.op_end = t.v_op
	o.busy = st.busy
	o.closed = st.closed
	o.ports_live = 0
	for i in 0 ..< 2 {
		if st.native.res.live[i] { o.ports_live += 1 }
	}
	o.resolver_live = o.ports_live > 0
	o.skew = t.skew
}

trace_obs :: proc(t: ^Trace) -> Trace_Obs {
	return t.obs
}

// Whether the native port of one family still has no delivery.
trace_family_live :: proc(t: ^Trace, fam: int) -> bool {
	if t.released || t.st == nil { return false }
	return t.st.native.res.live[0 if fam == 4 else 1]
}

@(private)
terminal :: proc(st: ^State) -> bool {
	return st.sess.stage == .Terminal || st.sess.stage == .Released
}

@(private)
op_name :: proc(op: Op) -> string {
	switch op {
	case .Ok:        return "Ok"
	case .Eof:       return "Eof"
	case .Timeout:   return "Timeout"
	case .Cancelled: return "Cancelled"
	case .Revoked:   return "Revoked"
	case .Clock:     return "Clock"
	case .Alloc:     return "Alloc"
	case .Failed:    return "Failed"
	}
	return "Unknown"
}

@(private)
error_name :: proc(e: http.Error) -> string {
	switch e {
	case .None:           return "Ok"
	case .Invalid_Input:  return "Invalid_Input"
	case .Policy_Denied:  return "Policy_Denied"
	case .Resolution:     return "Resolution"
	case .Connect:        return "Connect"
	case .Tls_Validation: return "Tls_Validation"
	case .Tls_Protocol:   return "Tls_Protocol"
	case .Timeout:        return "Timeout"
	case .Cancelled:      return "Cancelled"
	case .Allocation:     return "Allocation"
	case .Socket_Io, .Invalid_Framing, .Unsupported_Framing, .Truncated, .Limit, .Head_Rejected, .Length_Mismatch, .File_Io:
	}
	return "Other"
}

@(private)
phase_name :: proc(p: http.Phase) -> string {
	switch p {
	case .Validate:  return "Validate"
	case .Dial:      return "Dial"
	case .Handshake: return "Handshake"
	case .Send:      return "Send"
	case .Head:      return "Head"
	case .Body:      return "Body"
	case .Done:      return "Done"
	}
	return "Unknown"
}

@(private)
status_name :: proc(s: http.Io_Status) -> string {
	switch s {
	case .Ok:      return "Ok"
	case .Eof:     return "Eof"
	case .Timeout: return "Timeout"
	case .Error:   return "Error"
	}
	return "Unknown"
}

@(private)
dial_out :: proc(e: http.Error, p: http.Phase, op: Op) -> Trace_Out {
	return Trace_Out{res = error_name(e), phase = phase_name(p), op = op_name(op)}
}

// A failed dial step. dial_fail unwinds and latches, then the dial ends.
@(private)
dial_failed :: proc(t: ^Trace, op: Op, otherwise: http.Error, phase: http.Phase) -> Trace_Out {
	_, e, p := dial_fail(t.st, op, otherwise, phase)
	t.st.busy = false
	return dial_out(e, p, op)
}

@(private)
done :: proc(t: ^Trace, out: Trace_Out) -> Trace_Out {
	trace_finish(t)
	return out
}

@(private)
stand_in_start_resolver :: proc(st: ^State) {
	r := &st.native.res
	for i in 0 ..< 2 {
		r.fam[i] = .Pending
		r.live[i] = true
		r.port[i] = u32(i + 1)
	}
	r.cancel_fn = trace_port_cancel
}

// ---------------------------------------------------------------- dial

// Dial. Denials, a repeated dial, reentry and unsafe limits run through the
// real dial_proc, which returns before any native effect on those paths. Only
// an admitted dial is stepped here. The trust child launch of dial_locked is
// not performed: without a launcher it fails closed in production.
trace_dial :: proc(t: ^Trace, tg: ^http.Target, l: http.Limits, now_ticks: i64) -> Trace_Out {
	if t.released || t.st == nil { return Trace_Out{res = "Released"} }
	st := t.st
	trace_begin(t, now_ticks)
	model := string(st.model[:st.model_len])
	denial := target_check(st.dest, tg, model)
	if st.sess.stage != .Bound || denial != .None || !limits_safe(l) {
		_, e, p := dial_proc(rawptr(st), tg, l)
		return done(t, dial_out(e, p, .Ok))
	}
	st.sess = session_dial(st.sess, denial)
	if st.sess.stage != .Dialing { return done(t, dial_out(.Policy_Denied, .Dial, .Ok)) }
	st.busy = true
	end, end_ok := dial_end(st, l)
	if !end_ok {
		latch_policy(st)
		st.busy = false
		return done(t, dial_out(.Invalid_Input, .Dial, .Ok))
	}
	st.phase_end = end
	st.op_end = 0
	if op := check(st); op != .Ok { return done(t, dial_failed(t, op, .Policy_Denied, .Dial)) }
	stand_in_start_resolver(st)
	return done(t, dial_out(.None, .Dial, .Ok))
}

// One delivered native callback of a family, through classify_delivery. Returns
// false when production holds no live port for the family (late, duplicate or
// after cancellation): a callback cannot arrive then.
trace_deliver :: proc(t: ^Trace, fam: int, recs: []Addr, err: bool) -> bool {
	if t.released || t.st == nil { return false }
	idx := 0 if fam == 4 else 1
	r := &t.st.native.res
	if !r.live[idx] { return false }
	defer trace_finish(t)
	if err {
		classify_delivery(r, idx, 1, nil)
		return true
	}
	if len(recs) == 0 {
		classify_delivery(r, idx, EAI_NODATA, nil)
		return true
	}
	store := make([]Sockaddr_Storage, len(recs), context.temp_allocator)
	infos := make([]Addrinfo, len(recs), context.temp_allocator)
	port := u16(0)
	for a, i in recs {
		ss, n := sockaddr_of(a, port)
		store[i] = ss
		family: i32 = AF_INET
		if a.family == .V6 { family = AF_INET6 }
		infos[i] = Addrinfo{
			family   = family,
			socktype = SOCK_STREAM,
			addrlen  = u32(n),
			addr     = &store[i],
		}
		if i > 0 { infos[i - 1].next = &infos[i] }
	}
	classify_delivery(r, idx, 0, &infos[0])
	return true
}

// Mirrors the wait loop and the tail of native_resolve and dial_locked: a stop
// check each pass, completion when no family is pending or one failed, then
// resolver_finish and session_resolved.
trace_seal :: proc(t: ^Trace, now_ticks: i64) -> Trace_Out {
	if t.released || t.st == nil { return Trace_Out{res = "Released"} }
	st := t.st
	trace_begin(t, now_ticks)
	if terminal(st) { return done(t, Trace_Out{res = "Failed", op = "Failed"}) }
	if st.sess.stage != .Dialing { return done(t, Trace_Out{res = "Unmapped", unmapped = "seal outside Dialing"}) }
	r := &st.native.res
	if op := check(st); op != .Ok {
		resolver_cancel(st)
		st.sess = session_resolved(st.sess, nil)
		return done(t, dial_failed(t, op, .Resolution, .Dial))
	}
	pending, failed := 0, false
	for i in 0 ..< 2 {
		if r.fam[i] == .Pending { pending += 1 }
		if r.fam[i] == .Failed { failed = true }
	}
	if pending > 0 && !failed { return done(t, Trace_Out{res = "Incomplete"}) }
	n, rop := resolver_finish(st)
	if rop != .Ok {
		st.sess = session_resolved(st.sess, nil)
		return done(t, dial_failed(t, rop, .Resolution, .Dial))
	}
	st.sess = session_resolved(st.sess, st.answers[:n])
	if st.sess.stage != .Resolved { return done(t, dial_failed(t, .Failed, .Resolution, .Dial)) }
	return done(t, dial_out(.None, .Dial, .Ok))
}

// The socket of native_connect is a real unconnected descriptor. Nothing is
// connected and nothing is sent.
trace_connect :: proc(t: ^Trace, ok: bool, now_ticks: i64) -> Trace_Out {
	if t.released || t.st == nil { return Trace_Out{res = "Released"} }
	st := t.st
	trace_begin(t, now_ticks)
	if terminal(st) { return done(t, Trace_Out{res = "Failed", op = "Failed"}) }
	if op := check(st); op != .Ok { return done(t, dial_failed(t, op, .Policy_Denied, .Dial)) }
	if st.sess.connects != 0 { return done(t, dial_failed(t, .Failed, .Policy_Denied, .Dial)) }
	if ok && st.sess.stage == .Resolved && st.sess.pin_set {
		family: i32 = AF_INET
		if st.sess.pin.family == .V6 { family = AF_INET6 }
		fd := c_socket(family, SOCK_STREAM, 0)
		if fd >= 0 {
			st.native.fd = fd
			t.fd = fd
			t.fd_closed = false
		}
	}
	cop := Op.Ok if ok else Op.Failed
	st.sess = session_connected(st.sess, cop == .Ok)
	if cop != .Ok { return done(t, dial_failed(t, cop, .Connect, .Dial)) }
	if st.sess.stage != .Connected { return done(t, dial_failed(t, .Failed, .Policy_Denied, .Dial)) }
	return done(t, dial_out(.None, .Dial, .Ok))
}

// peer_matches with the getpeername result supplied, then the stop check.
trace_peer :: proc(t: ^Trace, a: Addr, port: u16, now_ticks: i64) -> Trace_Out {
	if t.released || t.st == nil { return Trace_Out{res = "Released"} }
	st := t.st
	trace_begin(t, now_ticks)
	if terminal(st) { return done(t, Trace_Out{res = "Failed", op = "Failed"}) }
	st.sess = session_peer_check(st.sess, a, port)
	if st.sess.stage == .Terminal { return done(t, dial_failed(t, .Failed, .Policy_Denied, .Dial)) }
	if op := check(st); op != .Ok { return done(t, dial_failed(t, op, .Policy_Denied, .Dial)) }
	return done(t, dial_out(.None, .Dial, .Ok))
}

// The first check of native_tls, the verdict and the dial_locked mapping. A
// Stall verdict ends nothing: only a later stop check can.
trace_tls :: proc(t: ^Trace, verdict: Trace_Tls, now_ticks: i64) -> Trace_Out {
	if t.released || t.st == nil { return Trace_Out{res = "Released"} }
	st := t.st
	trace_begin(t, now_ticks)
	if terminal(st) { return done(t, Trace_Out{res = "Failed", op = "Failed"}) }
	if op := check(st); op != .Ok { return done(t, dial_failed(t, op, .Tls_Protocol, .Handshake)) }
	if st.sess.stage != .Peer_Verified { return done(t, dial_failed(t, .Failed, .Tls_Protocol, .Handshake)) }
	res: Tls_Result
	switch verdict {
	case .Stall:      return done(t, Trace_Out{res = "Pending"})
	case .Ok:         res = .Ok
	case .Validation: res = .Validation
	case .Protocol:   res = .Protocol
	}
	st.sess = session_tls(st.sess, res)
	if st.sess.stage != .Secure {
		e := http.Error.Tls_Protocol
		if st.sess.fault == .Tls_Validation { e = .Tls_Validation }
		return done(t, dial_failed(t, .Failed, e, .Handshake))
	}
	return done(t, dial_out(.None, .Handshake, .Ok))
}

// The recheck, the stop check, head_end and the hand-out of dial_locked.
trace_handout :: proc(t: ^Trace, a: Addr, port: u16, l: http.Limits, now_ticks: i64) -> Trace_Out {
	if t.released || t.st == nil { return Trace_Out{res = "Released"} }
	st := t.st
	trace_begin(t, now_ticks)
	if terminal(st) { return done(t, Trace_Out{res = "Failed", op = "Failed"}) }
	if t.handed { return done(t, Trace_Out{res = "Unmapped", unmapped = "second hand-out"}) }
	st.sess = session_peer_check(st.sess, a, port)
	if st.sess.stage != .Secure {
		latch_policy(st)
		return done(t, dial_failed(t, .Failed, .Policy_Denied, .Handshake))
	}
	if op := check(st); op != .Ok { return done(t, dial_failed(t, op, .Policy_Denied, .Handshake)) }
	hend, hok := head_end(st, l)
	if !hok {
		latch_policy(st)
		return done(t, dial_failed(t, .Failed, .Invalid_Input, .Handshake))
	}
	st.phase_end = hend
	st.op_end = 0
	st.busy = false
	t.handed = true
	return done(t, dial_out(.None, .Handshake, .Ok))
}

trace_tick :: proc(t: ^Trace, now_ticks: i64) -> Trace_Out {
	if t.released || t.st == nil { return Trace_Out{res = "Released"} }
	st := t.st
	trace_begin(t, now_ticks)
	if terminal(st) { return done(t, Trace_Out{res = "Failed", op = "Failed"}) }
	op := check(st)
	if op == .Ok { return done(t, Trace_Out{res = "Ok", op = "Ok"}) }
	if t.handed { return done(t, Trace_Out{res = op_name(op), op = op_name(op)}) }
	phase := http.Phase.Handshake if st.sess.stage == .Secure || st.sess.stage == .Peer_Verified else http.Phase.Dial
	return done(t, dial_failed(t, op, .Policy_Denied, phase))
}

// ---------------------------------------------------------------- conn

// native_write with the TLS record send replaced: stop check, write_guard,
// then `sent` bytes of progress. sent == 0 is a hard failure of the send.
trace_write :: proc(t: ^Trace, sent: int, now_ticks: i64) -> Trace_Out {
	if t.released || t.st == nil { return Trace_Out{res = "Released"} }
	st := t.st
	trace_begin(t, now_ticks)
	if conn_enter(rawptr(st)) == nil { return done(t, Trace_Out{res = "Error"}) }
	out := Trace_Out{}
	op := check(st)
	if op == .Ok {
		out.end = effective_end(st) - t.delta
		out.guarded = true
		op = write_guard(st)
	}
	n := 0
	if op == .Ok {
		if sent > 0 { n = sent } else { op = .Failed }
	}
	st.op_end = 0
	if op == .Failed && st.sess.fault == .None {
		st.facts.io_failed = true
		latch_policy(st)
	}
	out.res = status_name(io_status(op, n))
	out.op = op_name(op)
	out.n = n
	st.busy = false
	return done(t, out)
}

// native_read with the TLS record read replaced by one stand-in outcome.
trace_read :: proc(t: ^Trace, kind: Trace_Read, amount: int, now_ticks: i64) -> Trace_Out {
	if t.released || t.st == nil { return Trace_Out{res = "Released"} }
	st := t.st
	trace_begin(t, now_ticks)
	if conn_enter(rawptr(st)) == nil { return done(t, Trace_Out{res = "Error"}) }
	n := 0
	op := check(st)
	if op == .Ok {
		switch kind {
		case .Eof:       op = .Eof
		case .Truncated: op = .Failed
		case .Head, .Metadata, .Payload: n = amount
		}
	}
	st.op_end = 0
	if op == .Failed && st.sess.fault == .None {
		st.facts.io_failed = true
		latch_policy(st)
	}
	st.busy = false
	return done(t, Trace_Out{res = status_name(io_status(op, n)), op = op_name(op), n = n})
}

// conn_set_deadline with an absolute virtual end in ticks.
trace_set_deadline :: proc(t: ^Trace, end_ticks: i64, now_ticks: i64) -> Trace_Out {
	if t.released || t.st == nil { return Trace_Out{res = "Ignored"} }
	trace_begin(t, now_ticks)
	conn_set_deadline(rawptr(t.st), end_ticks * TRACE_TICK_NS + t.delta)
	return done(t, Trace_Out{res = "Ok"})
}

trace_set_timeout :: proc(t: ^Trace, dur_ticks: i64, now_ticks: i64) -> Trace_Out {
	if t.released || t.st == nil { return Trace_Out{res = "False"} }
	trace_begin(t, now_ticks)
	ok := conn_set_timeout(rawptr(t.st), auto_cast (dur_ticks * TRACE_TICK_NS))
	return done(t, Trace_Out{res = "True" if ok else "False"})
}

trace_close :: proc(t: ^Trace) -> Trace_Out {
	if t.released || t.st == nil { return Trace_Out{res = "Noop"} }
	busy := t.st.busy
	conn_close(rawptr(t.st))
	return done(t, Trace_Out{res = "Refused" if busy else "Ok"})
}

// Release through the real owner handle. A refused release leaves it valid.
trace_release :: proc(t: ^Trace) -> Trace_Out {
	if t.released || t.st == nil { return Trace_Out{res = "Noop"} }
	was_busy := t.st.busy
	release(&t.h)
	if t.h != nil {
		// A refusal while idle means State was freed but the handle kept:
		// never dereference it again.
		if !was_busy { t.st = nil }
		return done(t, Trace_Out{res = "Refused"})
	}
	t.released = true
	t.st = nil
	return done(t, Trace_Out{res = "Ok"})
}

// A callback or caller that enters while the session is busy.
trace_reenter :: proc(t: ^Trace, kind: string) -> Trace_Out {
	if t.released || t.st == nil { return Trace_Out{res = "Ignored"} }
	st := t.st
	saved := st.busy
	st.busy = true
	out := Trace_Out{}
	switch kind {
	case "dial":
		tg: http.Target
		_, e, _ := dial_proc(rawptr(st), &tg, http.Limits{})
		out.res = error_name(e)
		st.busy = saved
	case "conn":
		out.res = "Error" if conn_enter(rawptr(st)) == nil else "Unexpected"
		st.busy = saved
	case "release":
		release(&t.h)
		if t.h != nil {
			out.res = "Refused"
			st.busy = saved
		} else {
			out.res = "Unexpected"
			t.released = true
			t.st = nil
		}
	case:
		st.busy = saved
		out.res = "Unmapped"
		out.unmapped = "unknown reenter kind"
	}
	return done(t, out)
}

// Idempotent end of a replay: releases an owned session, closes stand-ins.
trace_destroy :: proc(t: ^Trace) {
	if !t.released && t.st != nil {
		t.st.busy = false
		release(&t.h)
		t.released = true
		t.st = nil
	}
	trace_finish(t)
	if t.fd >= 0 && !t.fd_closed { _ = c_close(t.fd); t.fd_closed = true }
	if t.sentinel >= 0 { _ = c_close(t.sentinel); t.sentinel = -1 }
}

}
