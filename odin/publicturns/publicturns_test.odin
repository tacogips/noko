#+test
#+build darwin
package publicturns

// perform_ops with a fake session over an in-memory connection. The HTTP client,
// the gate and the ordering are the production ones. No socket, helper, name or
// provider is used. Tests run on one thread; the two-turn test makes its own
// threads and waits for events, never for a fixed time.
//
// lifetime: the serial fixture owns static observations and a separate static Gate.
// Each Side lives on its caller's stack until all users have returned or joined.

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:testing"
import "../adapter"
import "../httpturns"
import pt "../providertransport"
import http "../../vendor/odin-http-client/odin/http"

@(private = "file")
BODY :: "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"

// Loop bound of an event wait: about five seconds, only ever reached on a defect.
@(private = "file")
WAIT_STEPS :: 5000

// What both turns of one test share.
@(private = "file")
Rig :: struct {
	slot:           u32, // atomic: the fake trust slot, the id of the side that uses it
	order:          u32, // atomic event counter
	supervises:     int, // atomic
	supervise_fail: bool,
	holder_supervise: u64, // atomic
}

@(private = "file")
g_rig: Rig

@(private = "file")
g_rig_gate: Gate

// One turn: its stop sources, script and observations.
@(private = "file")
Side :: struct {
	id:           u32, // 1 or 2
	now:          u64,
	deadline:     u64,
	cancel:       u32, // atomic
	revoke:       u32, // atomic
	polls:        u32, // atomic: gate_wait polls of cancelled
	open_status:  pt.Open_Status,
	reserve_status: pt.Reserve_Status,
	dial_error:   http.Error,
	result:       pt.Result,
	unseen:       bool,
	keep_handle:  bool,
	drop_miss:    bool, // unreserve misses its bound and reports it once
	drops:        u32, // atomic
	holder_drop:  u64,
	// A dial may wait for the other turn to have tried the gate.
	other:        ^Side,
	in_dial:      u32, // atomic
	left_dial:    u32, // atomic: the wait in the dial is over
	meet_steps:   int, // bound of that wait in milliseconds
	met:          bool, // the other turn tried the gate during this dial
	blocked:      bool, // and failed to claim it
	opens, reserves, dials, releases: u32, // atomic
	refused_slot: u32, // atomic: reserve found the slot busy
	writes:       int,
	holder_first_write: u64,
	holder_release:     u64,
	reserve_order, release_order: u32,
	model:        [32]u8,
	model_len:    int,
	dest:         pt.Destination,
	steps:        [16]u8, // o r d u i R
	step_count:   int,
	read_at:      int,
	// Result of the thread body.
	fail:         http.Failure,
	end:          httpturns.Public_End,
}

@(private = "file")
note :: proc(s: ^Side, c: u8) {
	if s.step_count < len(s.steps) {
		s.steps[s.step_count] = c
		s.step_count += 1
	}
}

@(private = "file")
side_new :: proc(id: u32) -> Side {
	return Side{id = id, now = 1000, deadline = 100_000, open_status = .Ok, reserve_status = .Ok, meet_steps = WAIT_STEPS}
}

@(private = "file")
rig_reset :: proc() {
	g_rig = {}
}

// Start a case after the previous calls have returned and workers have joined.
@(private = "file")
fresh_gate :: proc() -> ^Gate {
	sync.atomic_store(&g_rig_gate.holder, u64(0))
	sync.atomic_store(&g_rig_gate.last, u64(0))
	return &g_rig_gate
}

@(private = "file")
c_cancelled :: proc(ctx: rawptr) -> bool {
	s := (^Side)(ctx)
	sync.atomic_add(&s.polls, 1)
	return sync.atomic_load(&s.cancel) != 0
}

@(private = "file")
c_revoked :: proc(ctx: rawptr) -> bool {
	return sync.atomic_load(&(^Side)(ctx).revoke) != 0
}

@(private = "file")
c_now :: proc(ctx: rawptr) -> u64 {
	return (^Side)(ctx).now
}

@(private = "file")
control_of :: proc(s: ^Side) -> httpturns.Public_Control {
	return {ctx = s, cancelled = c_cancelled, revoked = c_revoked, now_ms = c_now, deadline_ms = s.deadline}
}

// The handle carries the Side. perform_ops passes a Turn as the session context,
// and the Turn holds the control of the test.
@(private = "file")
f_open :: proc(dest: pt.Destination, model: string, ctl: pt.Control, a: mem.Allocator) -> (pt.Handle, pt.Open_Status) {
	s := (^Side)((^Turn)(ctl.ctx).ctl.ctx)
	sync.atomic_add(&s.opens, 1)
	note(s, 'o')
	s.dest = dest
	s.model_len = copy(s.model[:], model)
	if s.open_status != .Ok {
		return nil, s.open_status
	}
	return pt.Handle(rawptr(s)), .Ok
}

@(private = "file")
f_reserve :: proc(h: pt.Handle, l: http.Limits) -> pt.Reserve_Status {
	s := (^Side)(rawptr(h))
	sync.atomic_add(&s.reserves, 1)
	note(s, 'r')
	s.reserve_order = sync.atomic_add(&g_rig.order, 1) + 1
	if s.reserve_status != .Ok {
		return s.reserve_status
	}
	if _, won := sync.atomic_compare_exchange_strong(&g_rig.slot, 0, s.id); !won {
		sync.atomic_store(&s.refused_slot, 1)
		return .Launch_Failed
	}
	return .Ok
}

@(private = "file")
f_read :: proc(user: rawptr, buf: []u8) -> (int, http.Io_Status) {
	s := (^Side)(user)
	body: string = BODY
	if s.read_at >= len(body) {
		return 0, .Eof
	}
	n := copy(buf, body[s.read_at:])
	s.read_at += n
	return n, .Ok
}

@(private = "file")
f_write :: proc(user: rawptr, buf: []u8) -> (int, http.Io_Status) {
	s := (^Side)(user)
	if s.writes == 0 {
		s.holder_first_write = sync.atomic_load(&g_rig_gate.holder)
	}
	s.writes += 1
	return len(buf), .Ok
}

// A successful dial frees the fake slot first, as the real trust path does. A
// failed one keeps it until release, like the early returns of dial_locked.
@(private = "file")
f_dial :: proc(user: rawptr, t: ^http.Target, l: http.Limits) -> (http.Conn, http.Error, http.Phase) {
	s := (^Side)(user)
	sync.atomic_add(&s.dials, 1)
	note(s, 'd')
	sync.atomic_store(&s.in_dial, 1)
	if o := s.other; o != nil {
		// Until the other turn failed to claim the gate, which its second poll
		// proves, or got past a missing gate and was refused by the busy slot.
		for _ in 0 ..< s.meet_steps {
			polled := sync.atomic_load(&o.polls) >= 2
			refused := sync.atomic_load(&o.refused_slot) > 0
			if polled || refused {
				s.met = true
				s.blocked = !refused
				break
			}
			time.sleep(time.Millisecond)
		}
		sync.atomic_store(&s.left_dial, 1)
	}
	if s.dial_error != .None {
		return {}, s.dial_error, .Dial
	}
	_, _ = sync.atomic_compare_exchange_strong(&g_rig.slot, s.id, 0)
	return http.Conn{user = s, read = f_read, write = f_write}, .None, .Handshake
}

@(private = "file")
f_dialer :: proc(h: pt.Handle) -> http.Dialer {
	return http.Dialer{user = rawptr(h), dial = f_dial}
}

// A missed drop keeps the fake slot, which release then wipes without a trace.
@(private = "file")
f_unreserve :: proc(h: pt.Handle) -> bool {
	s := (^Side)(rawptr(h))
	sync.atomic_add(&s.drops, 1)
	note(s, 'u')
	s.holder_drop = sync.atomic_load(&g_rig_gate.holder)
	if s.drop_miss {
		return false
	}
	_, _ = sync.atomic_compare_exchange_strong(&g_rig.slot, s.id, 0)
	return true
}

@(private = "file")
f_inspect :: proc(h: pt.Handle) -> (pt.Result, bool) {
	s := (^Side)(rawptr(h))
	note(s, 'i')
	return s.result, !s.unseen
}

@(private = "file")
f_release :: proc(h: ^pt.Handle) {
	s := (^Side)(rawptr(h^))
	sync.atomic_add(&s.releases, 1)
	note(s, 'R')
	s.holder_release = sync.atomic_load(&g_rig_gate.holder)
	_, _ = sync.atomic_compare_exchange_strong(&g_rig.slot, s.id, 0)
	s.release_order = sync.atomic_add(&g_rig.order, 1) + 1
	if !s.keep_handle {
		h^ = nil
	}
}

@(private = "file")
f_supervise :: proc() -> bool {
	sync.atomic_add(&g_rig.supervises, 1)
	sync.atomic_store(&g_rig.holder_supervise, sync.atomic_load(&g_rig_gate.holder))
	return !g_rig.supervise_fail
}

@(private = "file")
FAKE_OPS :: Ops{f_open, f_reserve, f_dialer, f_unreserve, f_inspect, f_release, f_supervise}

@(private = "file")
request :: proc() -> http.Request {
	req := http.new_request(.POST, "https://api.openai.com/v1/responses", nil, nil)
	req.limits = http.Limits{max_upload = 1024, max_response = 1024, max_meta = 4096, connect = 5 * time.Second, request = 5 * time.Second, idle = 5 * time.Second}
	return req
}

@(private = "file")
turn :: proc(g: ^Gate, s: ^Side, route: adapter.Route = .OpenAi) {
	resp, fail, end := perform_ops(FAKE_OPS, g, route, "m-1", control_of(s), request(), context.allocator)
	if fail.err == .None {
		http.response_destroy(&resp)
	}
	s.fail = fail
	s.end = end
}

@(private = "file")
free_gate :: proc(t: ^testing.T, g: ^Gate, loc := #caller_location) {
	testing.expect_value(t, sync.atomic_load(&g.holder), u64(0), loc = loc)
}

@(test)
each_route_has_one_destination :: proc(t: ^testing.T) {
	testing.expect_value(t, destination_of(.Cursor_Api), pt.Destination.Cursor_Api)
	testing.expect_value(t, destination_of(.OpenAi), pt.Destination.OpenAi)
	testing.expect_value(t, destination_of(.Anthropic), pt.Destination.Anthropic)
	testing.expect_value(t, destination_of(.Gemini), pt.Destination.Gemini)
	testing.expect_value(t, destination_of(.OpenRouter), pt.Destination.OpenRouter)
	for r in adapter.Route {
		#partial switch r {
		case .Cursor_Api, .OpenAi, .Anthropic, .Gemini, .OpenRouter:
		case:
			testing.expect_value(t, destination_of(r), pt.Destination.None)
		}
	}
}

@(test)
only_gemini_gets_the_model_at_open :: proc(t: ^testing.T) {
	for route in ([2]adapter.Route{.Gemini, .OpenAi}) {
		g := fresh_gate()
		rig_reset()
		s := side_new(1)
		turn(g, &s, route)
		testing.expect_value(t, s.dest, destination_of(route))
		testing.expect_value(t, string(s.model[:s.model_len]), "m-1" if route == .Gemini else "")
	}
}

@(test)
a_successful_turn_opens_the_gate_before_the_first_request_byte :: proc(t: ^testing.T) {
	g := fresh_gate()
	rig_reset()
	s := side_new(1)
	turn(g, &s)
	testing.expect_value(t, s.fail.err, http.Error.None)
	testing.expect_value(t, string(s.steps[:s.step_count]), "ordiR")
	testing.expect(t, s.writes > 0)
	testing.expect_value(t, s.holder_first_write, u64(0))
	testing.expect(t, s.end.clean && !s.end.possible_write)
	testing.expect_value(t, sync.atomic_load(&g_rig.supervises), 0)
	free_gate(t, g)
}

@(test)
every_refused_open_or_reservation_frees_the_gate_without_a_dial :: proc(t: ^testing.T) {
	for st in pt.Open_Status {
		if st == .Ok {
			continue
		}
		g := fresh_gate()
		rig_reset()
		s := side_new(1)
		s.open_status = st
		turn(g, &s)
		want := http.Error.Timeout if st == .Time else (http.Error.Allocation if st == .Allocation else http.Error.Policy_Denied)
		testing.expectf(t, s.fail.err == want && s.fail.phase == .Dial, "open %v gave %v", st, s.fail)
		testing.expect_value(t, sync.atomic_load(&s.dials), u32(0))
		testing.expect_value(t, sync.atomic_load(&s.releases), u32(0))
		testing.expect_value(t, s.writes, 0)
		free_gate(t, g)
	}
	for st in pt.Reserve_Status {
		if st == .Ok {
			continue
		}
		g := fresh_gate()
		rig_reset()
		s := side_new(1)
		s.reserve_status = st
		turn(g, &s)
		want := http.Error.Policy_Denied
		#partial switch st {
		case .Timeout:             want = .Timeout
		case .Cancelled, .Revoked: want = .Cancelled
		case .Allocation:          want = .Allocation
		}
		testing.expectf(t, s.fail.err == want && s.fail.phase == .Dial, "reserve %v gave %v", st, s.fail)
		testing.expect_value(t, sync.atomic_load(&s.dials), u32(0))
		testing.expect_value(t, sync.atomic_load(&s.releases), u32(1))
		testing.expect_value(t, s.writes, 0)
		free_gate(t, g)
	}
}

@(test)
a_failed_dial_keeps_the_gate_until_release_and_supervise :: proc(t: ^testing.T) {
	g := fresh_gate()
	rig_reset()
	s := side_new(1)
	s.dial_error = .Connect
	s.result.fault = .Connect
	turn(g, &s)
	testing.expect_value(t, s.fail.err, http.Error.Connect)
	testing.expect(t, s.holder_release != 0)
	testing.expect_value(t, sync.atomic_load(&g_rig.supervises), 1)
	testing.expect_value(t, sync.atomic_load(&g_rig.holder_supervise), s.holder_release)
	testing.expect_value(t, s.writes, 0)
	testing.expect(t, !s.end.clean)
	free_gate(t, g)
	testing.expect_value(t, sync.atomic_load(&g.last), u64(1))
}

// Also the two-thread case: A holds the gate while B asks, and A's dial only
// returns after B failed to claim it. B may reserve only after A released and
// supervised.
@(private = "file")
Job :: struct {
	g:     ^Gate,
	s:     ^Side,
	after: ^u32, // atomic, nil to ask at once
}

@(private = "file")
job_run :: proc(j: Job) {
	if j.after != nil {
		for _ in 0 ..< WAIT_STEPS {
			if sync.atomic_load(j.after) != 0 {
				break
			}
			time.sleep(time.Millisecond)
		}
	}
	turn(j.g, j.s)
}

// Runs A, then B once A is in its dial, or with late only after A's wait there is
// over. Every started thread is joined. False when a turn did not start or the
// two never met, which is a failure of the setup and says nothing of the gate.
@(private = "file")
two_turns :: proc(a, b: ^Side, g: ^Gate, late := false) -> bool {
	a.other = b
	// lifetime: g points to the static fixture Gate. The caller owns a and b.
	// Each started worker is joined before return, so a.other stays valid.
	first := thread.create_and_start_with_poly_data(Job{g = g, s = a}, job_run)
	if first == nil {
		return false
	}
	for _ in 0 ..< WAIT_STEPS {
		if sync.atomic_load(&a.in_dial) != 0 {
			break
		}
		time.sleep(time.Millisecond)
	}
	// lifetime: after points into the caller's a and stays valid until B joins.
	second := thread.create_and_start_with_poly_data(Job{g = g, s = b, after = &a.left_dial if late else nil}, job_run)
	if second != nil {
		thread.destroy(second) // joins
	}
	thread.destroy(first)
	return second != nil && a.met
}

@(test)
a_waiting_turn_reserves_only_after_a_failed_turn_released :: proc(t: ^testing.T) {
	g := fresh_gate()
	rig_reset()
	a, b := side_new(1), side_new(2)
	a.dial_error = .Connect
	a.result.fault = .Connect
	if !testing.expect(t, two_turns(&a, &b, g), "setup: the two turns never met") {
		return
	}
	testing.expect(t, a.blocked, "B was not made to wait for the gate")
	testing.expect_value(t, sync.atomic_load(&b.refused_slot), u32(0))
	testing.expect_value(t, b.fail.err, http.Error.None)
	testing.expect(t, b.reserve_order > a.release_order)
	testing.expect_value(t, sync.atomic_load(&g_rig.supervises), 1)
	free_gate(t, g)
}

@(test)
two_turns_never_share_the_trust_slot :: proc(t: ^testing.T) {
	g := fresh_gate()
	rig_reset()
	a, b := side_new(1), side_new(2)
	if !testing.expect(t, two_turns(&a, &b, g), "setup: the two turns never met") {
		return
	}
	testing.expect(t, a.blocked, "B was not made to wait for the gate")
	testing.expect_value(t, sync.atomic_load(&a.refused_slot) + sync.atomic_load(&b.refused_slot), u32(0))
	testing.expect_value(t, a.fail.err, http.Error.None)
	testing.expect_value(t, b.fail.err, http.Error.None)
	testing.expect_value(t, sync.atomic_load(&a.dials) + sync.atomic_load(&b.dials), u32(2))
	free_gate(t, g)
	testing.expect_value(t, sync.atomic_load(&g.last), u64(2))
}

// The control of the setup: B asks only after A stopped waiting for it.
@(test)
a_late_second_turn_fails_the_setup :: proc(t: ^testing.T) {
	g := fresh_gate()
	rig_reset()
	a, b := side_new(1), side_new(2)
	a.meet_steps = 20
	testing.expect(t, !two_turns(&a, &b, g, late = true), "turns that never met were accepted")
	testing.expect(t, !a.blocked)
	testing.expect_value(t, sync.atomic_load(&b.refused_slot), u32(0))
	free_gate(t, g)
}

@(test)
a_failed_drain_still_frees_the_gate :: proc(t: ^testing.T) {
	g := fresh_gate()
	rig_reset()
	g_rig.supervise_fail = true
	s := side_new(1)
	s.dial_error = .Connect
	s.result.fault = .Connect
	turn(g, &s)
	testing.expect(t, !s.end.clean)
	testing.expect_value(t, sync.atomic_load(&g_rig.supervises), 1)
	free_gate(t, g)
}

@(test)
a_request_refused_before_the_dial_releases_once :: proc(t: ^testing.T) {
	g := fresh_gate()
	rig_reset()
	s := side_new(1)
	req := request()
	req.uri = "not a url"
	resp, fail, _ := perform_ops(FAKE_OPS, g, .OpenAi, "m-1", control_of(&s), req, context.allocator)
	if fail.err == .None {
		http.response_destroy(&resp)
	}
	testing.expect_value(t, fail.phase, http.Phase.Validate)
	testing.expect_value(t, sync.atomic_load(&s.dials), u32(0))
	testing.expect_value(t, sync.atomic_load(&s.releases), u32(1))
	free_gate(t, g)
}

@(test)
a_reservation_never_dialed_is_dropped_before_inspect :: proc(t: ^testing.T) {
	for miss in ([?]bool{false, true}) {
		g := fresh_gate()
		rig_reset()
		s := side_new(1)
		s.drop_miss = miss
		req := request()
		req.uri = "not a url"
		resp, fail, end := perform_ops(FAKE_OPS, g, .OpenAi, "m-1", control_of(&s), req, context.allocator)
		if fail.err == .None {
			http.response_destroy(&resp)
		}
		testing.expect_value(t, fail.phase, http.Phase.Validate)
		testing.expect_value(t, string(s.steps[:s.step_count]), "oruiR")
		testing.expect(t, sync.atomic_load(&s.dials) == 0 && s.writes == 0 && sync.atomic_load(&s.drops) == 1 && sync.atomic_load(&s.releases) == 1)
		testing.expect_value(t, end.clean, !miss)
		testing.expect(t, !end.possible_write)
		testing.expect_value(t, sync.atomic_load(&g_rig.supervises), 1 if miss else 0)
		if miss {
			testing.expect(t, s.holder_drop != 0)
			testing.expect_value(t, sync.atomic_load(&g_rig.holder_supervise), s.holder_drop)
		}
		testing.expect_value(t, sync.atomic_load(&g_rig.slot), u32(0))
		free_gate(t, g)
	}
}

// Once the dial was entered the reservation is its own, whatever it returned.
@(test)
a_dialed_reservation_is_never_dropped :: proc(t: ^testing.T) {
	for dial_error in ([?]http.Error{.None, .Connect}) {
		g := fresh_gate()
		rig_reset()
		s := side_new(1)
		s.dial_error = dial_error
		s.result.fault = .Connect if dial_error != .None else .None
		turn(g, &s)
		testing.expect_value(t, sync.atomic_load(&s.drops), u32(0))
		testing.expect_value(t, sync.atomic_load(&s.dials), u32(1))
		free_gate(t, g)
	}
}

@(private = "file")
unclean_turn :: proc(t: ^testing.T, s: ^Side, label: string) {
	g := fresh_gate()
	rig_reset()
	turn(g, s)
	testing.expectf(t, !s.end.clean, "%s: reported clean", label)
	supervises := sync.atomic_load(&g_rig.supervises)
	testing.expectf(t, supervises == 1, "%s: supervise %d", label, supervises)
}

@(test)
any_fault_or_fact_makes_the_end_unclean :: proc(t: ^testing.T) {
	for f in pt.Fault {
		if f == .None {
			continue
		}
		s := side_new(1)
		s.result.fault = f
		unclean_turn(t, &s, "fault")
	}
	facts := []pt.Facts{{alloc_failed = true}, {cleanup_failed = true}, {reentry = true}, {io_failed = true}, {fired = true}, {clock = .Exhausted}}
	for f in facts {
		s := side_new(1)
		s.result.facts = f
		unclean_turn(t, &s, "facts")
	}
	s := side_new(1)
	s.keep_handle = true // a release that did not give the handle up
	unclean_turn(t, &s, "handle kept")
	gone := side_new(1)
	gone.unseen = true
	unclean_turn(t, &gone, "not inspected")
	testing.expect(t, gone.end.possible_write)
}

@(test)
the_counts_and_the_write_latch_come_from_the_session :: proc(t: ^testing.T) {
	g := fresh_gate()
	rig_reset()
	s := side_new(1)
	s.result = pt.Result{dials = 1, writes = 7, possible_write = true}
	turn(g, &s)
	testing.expect_value(t, s.end.dials, 1)
	testing.expect_value(t, s.end.writes, 7)
	testing.expect(t, s.end.possible_write)
}

@(test)
a_stopped_turn_never_opens_a_session_behind_a_held_gate :: proc(t: ^testing.T) {
	Row :: struct {
		cancel, revoke: u32,
		now:            u64,
		want:           http.Error,
	}
	rows := []Row{{1, 0, 1000, .Cancelled}, {0, 1, 1000, .Cancelled}, {0, 0, 100_000, .Timeout}}
	for row in rows {
		g := fresh_gate()
		rig_reset()
		testing.expect_value(t, sync.atomic_load(&g.holder), u64(0))
		testing.expect_value(t, sync.atomic_load(&g.last), u64(0))
		f := side_new(2)
		sync.atomic_store(&f.cancel, row.cancel)
		sync.atomic_store(&f.revoke, row.revoke)
		f.now = row.now
		turn(g, &f)
		testing.expect_value(t, f.fail.err, row.want)
		testing.expect_value(t, sync.atomic_load(&f.opens), u32(0))
		testing.expect_value(t, sync.atomic_load(&g.holder), u64(0)) // a free gate stays free
		last := sync.atomic_load(&g.last)
		testing.expect(t, gate_try(g, 99))
		rig_reset()
		testing.expect_value(t, sync.atomic_load(&g.holder), u64(99))
		testing.expect_value(t, sync.atomic_load(&g.last), last)
		s := side_new(1)
		sync.atomic_store(&s.cancel, row.cancel)
		sync.atomic_store(&s.revoke, row.revoke)
		s.now = row.now
		turn(g, &s)
		testing.expect_value(t, s.fail.err, row.want)
		testing.expect_value(t, s.fail.phase, http.Phase.Dial)
		testing.expect_value(t, sync.atomic_load(&s.opens), u32(0))
		testing.expect_value(t, sync.atomic_load(&g.holder), u64(99))
	}
}

@(test)
only_the_holder_releases_the_gate :: proc(t: ^testing.T) {
	g: Gate
	testing.expect(t, !gate_try(&g, 0))
	testing.expect(t, gate_try(&g, 1))
	testing.expect(t, !gate_try(&g, 2))
	testing.expect(t, !gate_release(&g, 2))
	testing.expect(t, !gate_release(&g, 0))
	testing.expect_value(t, sync.atomic_load(&g.holder), u64(1))
	testing.expect(t, gate_release(&g, 1))
	testing.expect(t, !gate_release(&g, 1))
	free_gate(t, &g)
}

@(test)
a_deadline_past_the_signed_range_is_refused_before_open :: proc(t: ^testing.T) {
	g := fresh_gate()
	rig_reset()
	s := side_new(1)
	s.deadline = u64(max(i64)) + 1
	turn(g, &s)
	testing.expect_value(t, s.fail.err, http.Error.Policy_Denied)
	testing.expect_value(t, sync.atomic_load(&s.opens), u32(0))
}

// --- replay of the witnesses of tests/http_models/Gate.qnt ---------------------

GATE_TRACE_DIR :: #config(GATE_TRACE_DIR, "")

@(private = "file")
Stop_Source :: enum u8 {Cancel, Revoke, Deadline}

@(private = "file")
STOPPED_AS := [Stop_Source]Wait{.Cancel = .Cancelled, .Revoke = .Revoked, .Deadline = .Expired}

@(private = "file")
Gate_Kind :: enum u8 {None, Stopped, Try, Release}

// One state of a witness. holder is the model's gate holder. The holder that a
// decision saw is the same one, except for no decision, which always says 0.
@(private = "file")
Gate_Step :: struct {
	kind:   Gate_Kind,
	id:     u64, // 0 for no decision
	won:    bool,
	holder: u64,
}

// An ITF integer 0..2: {"#bigint": "n"}.
@(private = "file")
gate_int :: proc(value: json.Value) -> (n: u64, ok: bool) {
	wrapped := value.(json.Object) or_return
	if len(wrapped) != 1 {
		return 0, false
	}
	digits := wrapped["#bigint"].(json.String) or_return
	return gate_digit(string(digits))
}

@(private = "file")
gate_digit :: proc(text: string) -> (u64, bool) {
	switch text {
	case "0": return 0, true
	case "1": return 1, true
	case "2": return 2, true
	}
	return 0, false
}

// Every type and value of a state is checked before anything is replayed from
// it: nothing is read as turn 2 or as false because it is not turn 1 or true.
@(private = "file")
gate_step_decode :: proc(state: json.Value) -> (step: Gate_Step, ok: bool) {
	fields := state.(json.Object) or_return
	obs := fields["obs"].(json.Object) or_return
	if len(obs) != 4 {
		return {}, false
	}
	kind := obs["kind"].(json.String) or_return
	id := obs["id"].(json.String) or_return
	out := obs["out"].(json.String) or_return
	seen := obs["holder"].(json.String) or_return
	s: Gate_Step
	switch string(kind) {
	case "none":    s.kind = .None
	case "stopped": s.kind = .Stopped
	case "try":     s.kind = .Try
	case "release": s.kind = .Release
	case:           return {}, false
	}
	switch string(out) {
	case "true":  s.won = true
	case "false": s.won = false
	case:         return {}, false
	}
	s.id = gate_digit(string(id)) or_return
	said := gate_digit(string(seen)) or_return
	s.holder = gate_int(fields["holder"]) or_return
	if s.kind == .None {
		if s.id != 0 || s.won || said != 0 {
			return {}, false
		}
	} else if s.id == 0 || said != s.holder || (s.kind == .Stopped && s.won) {
		return {}, false
	}
	return s, true
}

// The production gate holds exactly whom the model says, also with no decision.
@(private = "file")
gate_agrees :: proc(g: ^Gate, step: Gate_Step) -> bool {
	return sync.atomic_load(&g.holder) == step.holder
}

@(test)
the_witness_decoder_refuses_what_it_does_not_know :: proc(t: ^testing.T) {
	Row :: struct {
		name, text: string,
		ok:         bool,
	}
	rows := []Row {
		{"a try", `{"holder":{"#bigint":"1"},"obs":{"kind":"try","id":"1","out":"true","holder":"1"}}`, true},
		{"a none behind a held gate", `{"holder":{"#bigint":"2"},"obs":{"kind":"none","id":"0","out":"false","holder":"0"}}`, true},
		{"a stop", `{"holder":{"#bigint":"0"},"obs":{"kind":"stopped","id":"2","out":"false","holder":"0"}}`, true},
		{"id 9", `{"holder":{"#bigint":"1"},"obs":{"kind":"try","id":"9","out":"true","holder":"1"}}`, false},
		{"invalid Boolean text", `{"holder":{"#bigint":"1"},"obs":{"kind":"try","id":"1","out":"yes","holder":"1"}}`, false},
		{"a Boolean, not its text", `{"holder":{"#bigint":"1"},"obs":{"kind":"try","id":"1","out":true,"holder":"1"}}`, false},
		{"no id", `{"holder":{"#bigint":"1"},"obs":{"kind":"try","out":"true","holder":"1"}}`, false},
		{"no holder of the model", `{"obs":{"kind":"try","id":"1","out":"true","holder":"1"}}`, false},
		{"no obs", `{"holder":{"#bigint":"1"}}`, false},
		{"an unknown kind", `{"holder":{"#bigint":"1"},"obs":{"kind":"take","id":"1","out":"true","holder":"1"}}`, false},
		{"a none with an id", `{"holder":{"#bigint":"1"},"obs":{"kind":"none","id":"1","out":"false","holder":"0"}}`, false},
		{"a none that says who holds", `{"holder":{"#bigint":"1"},"obs":{"kind":"none","id":"0","out":"false","holder":"1"}}`, false},
		{"a none that won", `{"holder":{"#bigint":"0"},"obs":{"kind":"none","id":"0","out":"true","holder":"0"}}`, false},
		{"a decision without a turn", `{"holder":{"#bigint":"0"},"obs":{"kind":"try","id":"0","out":"false","holder":"0"}}`, false},
		{"a stop that won", `{"holder":{"#bigint":"0"},"obs":{"kind":"stopped","id":"1","out":"true","holder":"0"}}`, false},
		{"a holder mismatch", `{"holder":{"#bigint":"2"},"obs":{"kind":"try","id":"1","out":"false","holder":"1"}}`, false},
		{"a model holder of 9", `{"holder":{"#bigint":"9"},"obs":{"kind":"none","id":"0","out":"false","holder":"0"}}`, false},
		{"a plain model holder", `{"holder":1,"obs":{"kind":"none","id":"0","out":"false","holder":"0"}}`, false},
	}
	for row in rows {
		value, err := json.parse_string(row.text)
		defer json.destroy_value(value)
		if !testing.expect(t, err == .None, row.name) {continue}
		step, ok := gate_step_decode(value)
		testing.expectf(t, ok == row.ok, "%s: accepted %v", row.name, ok)
		if !row.ok {
			testing.expectf(t, step == {}, "%s: a refused state left %v", row.name, step)
		}
	}
	g: Gate
	testing.expect(t, gate_agrees(&g, {holder = 0}))
	testing.expect(t, !gate_agrees(&g, {holder = 1}))
	testing.expect(t, gate_try(&g, 2))
	testing.expect(t, gate_agrees(&g, {kind = .None, holder = 2}))
	testing.expect(t, !gate_agrees(&g, {holder = 0}))
}

@(private = "file")
replay_witnesses :: proc(t: ^testing.T) {
	tries, refused, foreign_release, released, stopped_free, stopped_held: int
	for name in ([?]string{"both_run", "stop_wait_run", "stop_free_run", "dial_fail_run", "retained_run", "late_release_run", "unreserve_miss_run"}) {
		path := strings.concatenate({GATE_TRACE_DIR, "/", name, ".itf.json"}, context.temp_allocator)
		data, read_err := os.read_entire_file(path, context.allocator)
		defer delete(data)
		if !testing.expect(t, read_err == nil, path) { continue }
		value, parse_err := json.parse(data)
		defer json.destroy_value(value)
		if !testing.expect(t, parse_err == .None, path) { continue }
		states := value.(json.Object)["states"].(json.Array)
		testing.expect(t, len(states) > 1, path)
		g := fresh_gate()
		for state, i in states {
			step, known := gate_step_decode(state)
			if !testing.expectf(t, known, "%s step %d: an unknown state", name, i) {break}
			got: bool
			switch step.kind {
			case .None:
				got = step.won
			case .Stopped:
				// The real wait and the real turn, once per stop source.
				before := sync.atomic_load(&g.holder)
				stopped_free += int(before == 0)
				stopped_held += int(before != 0)
				for source in Stop_Source {
					s := side_new(u32(step.id))
					switch source {
					case .Cancel:   sync.atomic_store(&s.cancel, u32(1))
					case .Revoke:   sync.atomic_store(&s.revoke, u32(1))
					case .Deadline: s.now = s.deadline
					}
					rig_reset()
					waited, w := gate_wait(g, control_of(&s))
					testing.expectf(t, waited == 0 && w == STOPPED_AS[source], "%s step %d %v: %d %v", name, i, source, waited, w)
					turn(g, &s)
					testing.expectf(t, sync.atomic_load(&s.opens) == 0, "%s step %d %v: a stopped turn opened", name, i, source)
				}
				got = false
			case .Try:
				got = gate_try(g, step.id)
				tries += 1
				refused += int(!step.won)
			case .Release:
				got = gate_release(g, step.id)
				released += int(step.won)
				foreign_release += int(!step.won)
			}
			where_ := fmt.tprintf("%s step %d", name, i)
			testing.expectf(t, got == step.won, "%s: %v %d gave %v", where_, step.kind, step.id, got)
			testing.expectf(t, gate_agrees(g, step), "%s: holder %d want %d", where_, sync.atomic_load(&g.holder), step.holder)
		}
	}
	// The witnesses must have exercised every outcome.
	testing.expect(t, tries > 0 && refused > 0 && released > 0 && foreign_release > 0)
	testing.expect(t, stopped_free > 0 && stopped_held > 0)
}

when GATE_TRACE_DIR != "" {
	@(test)
	gate_witnesses_replay_through_production :: proc(t: ^testing.T) {
		replay_witnesses(t)
	}
}
