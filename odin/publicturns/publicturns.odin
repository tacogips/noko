package publicturns

// The public transport of the HTTP model turns: odin/providertransport behind
// the seam of odin/httpturns (docs/migration/noko-http-models.md). One call is
// one session, one dial and one request to one of the five fixed hosts.

import "core:mem"
import "../adapter"
import "../httpturns"
import pt "../providertransport"
import http "../../vendor/odin-http-client/odin/http"

// Must be the first statement of main. When handled is true this process is the
// private trust helper and must exit with code at once. Otherwise the public
// transport is installed on a platform that has one.
enter :: proc() -> (handled: bool, code: int) {
	helper, status := pt.host_entry()
	if helper {
		return true, int(status)
	}
	when pt.ADAPTER_READY {
		_ = httpturns.install_public(perform)
		_ = httpturns.install_public_decision(perform_decision)
	}
	return false, 0
}

// The transport calls of one turn. Tests replace the table. Production fixes it.
@(private)
Ops :: struct {
	open:      proc(dest: pt.Destination, model: string, ctl: pt.Control, a: mem.Allocator) -> (pt.Handle, pt.Open_Status),
	reserve:   proc(h: pt.Handle, l: http.Limits) -> pt.Reserve_Status,
	dialer:    proc(h: pt.Handle) -> http.Dialer,
	unreserve: proc(h: pt.Handle) -> bool, // only for a reservation no dial claimed
	inspect:   proc(h: pt.Handle) -> (pt.Result, bool),
	release:   proc(h: ^pt.Handle),
	supervise: proc() -> bool,
}

@(private)
open_session :: proc(dest: pt.Destination, model: string, ctl: pt.Control, a: mem.Allocator) -> (pt.Handle, pt.Open_Status) {
	return pt.open(dest, model, ctl, a)
}

@(private)
g_gate: Gate

@(private)
perform :: proc(route: adapter.Route, model: string, ctl: httpturns.Public_Control, req: http.Request, a: mem.Allocator) -> (http.Response, http.Failure, httpturns.Public_End) {
	ops := Ops{open_session, pt.reserve, pt.dialer, pt.unreserve, pt.inspect, pt.release, pt.supervise}
	return perform_ops(ops, &g_gate, route, model, ctl, req, a)
}

destination_of :: proc "contextless" (route: adapter.Route) -> pt.Destination {
	#partial switch route {
	case .Cursor_Api: return .Cursor_Api
	case .OpenAi:     return .OpenAi
	case .Anthropic:  return .Anthropic
	case .Gemini:     return .Gemini
	case .OpenRouter: return .OpenRouter
	}
	return .None
}

// lifetime: lives on the stack of perform_ops, which outlives every callback.
@(private)
Turn :: struct {
	ctl:   httpturns.Public_Control,
	gate:  ^Gate,
	id:    u64, // zero once the gate was given back
	inner: http.Dialer,
	dialed: bool, // the inner dial was entered and owns the reservation
 destination: pt.Destination,
 wrapper: httpturns.Decision_Connection_Wrapper,
}

@(private)
turn_cancelled :: proc(ctx: rawptr) -> bool {
	c := (^Turn)(ctx).ctl
	return c.cancelled(c.ctx)
}

@(private)
turn_revoked :: proc(ctx: rawptr) -> bool {
	c := (^Turn)(ctx).ctl
	return c.revoked(c.ctx)
}

// A reading past the signed range is a clock fault. The session refuses it.
@(private)
turn_now :: proc(ctx: rawptr) -> i64 {
	c := (^Turn)(ctx).ctl
	now := c.now_ms(c.ctx)
	return -1 if now > u64(max(i64)) else i64(now)
}

@(private)
turn_leave :: proc "contextless" (t: ^Turn) {
	if t.id != 0 {
		_ = gate_release(t.gate, t.id)
		t.id = 0
	}
}

// A successful dial has proven the helper gone and its slot free, so the gate
// opens before the first request byte. A failed dial may return with the
// reservation still active. perform_ops then keeps the gate until the session
// was released and supervised.
@(private)
turn_dial :: proc(user: rawptr, target: ^http.Target, l: http.Limits) -> (http.Conn, http.Error, http.Phase) {
	t := (^Turn)(user)
	if t.wrapper.wrap != nil {
		if target == nil || t.dialed || pt.target_check(t.destination, target, "") != .None {
			return {}, .Policy_Denied, .Dial
		}
		if t.ctl.cancelled(t.ctl.ctx) || t.ctl.revoked(t.ctl.ctx) { return {}, .Cancelled, .Dial }
		if t.ctl.now_ms(t.ctl.ctx) >= t.ctl.deadline_ms { return {}, .Timeout, .Dial }
	}
	t.dialed = true
	conn, err, phase := t.inner.dial(t.inner.user, target, l)
	if err == .None {
		turn_leave(t)
		if t.wrapper.wrap != nil {
			conn = t.wrapper.wrap(t.wrapper.ctx, conn)
			if conn.read == nil || conn.write == nil || conn.close == nil {
				if conn.close != nil { conn.close(conn.user) }
				return {}, .Policy_Denied, .Dial
			}
		}
	}
	return conn, err, phase
}

@(private)
before_dial :: proc "contextless" (e: http.Error) -> http.Failure {
	return http.Failure{err = e, phase = .Dial}
}

@(private)
open_failure :: proc "contextless" (s: pt.Open_Status) -> http.Failure {
	#partial switch s {
	case .Time:       return before_dial(.Timeout)
	case .Allocation: return before_dial(.Allocation)
	}
	return before_dial(.Policy_Denied)
}

@(private)
reserve_failure :: proc "contextless" (s: pt.Reserve_Status) -> http.Failure {
	#partial switch s {
	case .Timeout:             return before_dial(.Timeout)
	case .Cancelled, .Revoked: return before_dial(.Cancelled)
	case .Allocation:          return before_dial(.Allocation)
	}
	return before_dial(.Policy_Denied)
}

@(private)
session_clean :: proc "contextless" (r: pt.Result) -> bool {
	return r.fault == .None && r.facts == (pt.Facts{})
}

@(private)
perform_ops :: proc(ops: Ops, gate: ^Gate, route: adapter.Route, model: string, ctl: httpturns.Public_Control, req: http.Request, a: mem.Allocator) -> (http.Response, http.Failure, httpturns.Public_End) {
	return perform_destination(ops, gate, destination_of(route), model, ctl, req, {}, a)
}

@(private)
perform_destination :: proc(ops: Ops, gate: ^Gate, dest: pt.Destination, model: string, ctl: httpturns.Public_Control, req: http.Request, wrapper: httpturns.Decision_Connection_Wrapper, a: mem.Allocator) -> (resp: http.Response, fail: http.Failure, end: httpturns.Public_End) {
	if dest == .None || ctl.cancelled == nil || ctl.revoked == nil || ctl.now_ms == nil || ctl.deadline_ms > u64(max(i64)) {
		return {}, before_dial(.Policy_Denied), {}
	}
	id, w := gate_wait(gate, ctl)
	switch w {
	case .Held:
	case .Expired:             return {}, before_dial(.Timeout), {}
	case .Cancelled, .Revoked: return {}, before_dial(.Cancelled), {}
	}
	turn := Turn{ctl = ctl, gate = gate, id = id, destination = dest, wrapper = wrapper}
	defer turn_leave(&turn) // runs after release and supervise below

	if wrapper.wrap != nil {
		if ctl.cancelled(ctl.ctx) || ctl.revoked(ctl.ctx) { return {}, before_dial(.Cancelled), {} }
		if ctl.now_ms(ctl.ctx) >= ctl.deadline_ms { return {}, before_dial(.Timeout), {} }
	}
	control := pt.Control{ctx = &turn, cancelled = turn_cancelled, revoked = turn_revoked, now_ms = turn_now, end_ms = i64(ctl.deadline_ms)}
	h, opened := ops.open(dest, model if dest == .Gemini else "", control, a)
	if opened != .Ok {
		return {}, open_failure(opened), {}
	}
	reserved := ops.reserve(h, req.limits)
	if reserved == .Ok {
		turn.inner = ops.dialer(h)
		resp, fail = http.perform_with(req, http.Dialer{user = &turn, dial = turn_dial}, a)
	} else {
		fail = reserve_failure(reserved)
	}
	// A request refused before the dial leaves the reservation unclaimed. It is
	// dropped here, before inspect, because release would wipe a missed drain.
	dropped := true
	if reserved == .Ok && !turn.dialed {
		dropped = ops.unreserve(h)
	}
	r, seen := ops.inspect(h)
	ops.release(&h)
	end = httpturns.Public_End {
		clean          = dropped && seen && h == nil && session_clean(r),
		possible_write = !seen || r.possible_write,
		dials          = int(r.dials),
		writes         = int(r.writes),
	}
	if !end.clean {
		_ = ops.supervise()
	}
	return resp, fail, end
}
