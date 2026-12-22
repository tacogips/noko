#+build darwin
package store

// The only writer of delegated entries. It takes the topic policy shared lock
// first, then the board writer lock, and holds both through publication. The
// clock and the Literal runner are borrowed callbacks for one call.

import wb ".."
import tp "../../topics"
import topicstore "../../topics/store"
import "core:mem"

// Trusted wall seconds. False reports a clock failure.
Clock :: #type proc(ctx: rawptr) -> (seconds: u64, ok: bool)
// Run the pinned local operation. Writes at most len(out) bytes, retains
// neither slice.
Runner :: #type proc(ctx: rawptr, input: []u8, out: []u8) -> (n: int, ok: bool)

Delegation_Reply :: struct {
	result: wb.Result,
	// The policy layer refusal, when the board was never consulted.
	policy: tp.Reason,
}

@(private)
Delegation_Call :: struct {
	store:     ^Store,
	bot:       u64,
	expected:  u64,
	req:       wb.Request,
	sig:       wb.Signature,
	ctx:       rawptr,
	clock:     Clock,
	runner:    Runner,
	allocator: mem.Allocator,
	out:       wb.Result,
}

delegation_apply :: proc(s: ^Store, topic_dir: i32, expected_version: u64, req: wb.Request, sig: wb.Signature, ctx: rawptr, clock: Clock, runner: Runner, allocator := context.allocator) -> (reply: Delegation_Reply) {
	d := req.delegation
	if !d.present || clock == nil || runner == nil {
		reply.result.reason = .Invalid
		return
	}
	call := Delegation_Call{store = s, bot = d.bot, expected = expected_version, req = req, sig = sig, ctx = ctx, clock = clock, runner = runner, allocator = allocator}
	locked :: proc(ctx: rawptr, policy: topicstore.Scoped_Policy) {
		call := cast(^Delegation_Call)ctx
		// One directory cannot be both authorities.
		if policy.device == call.store.device && policy.inode == call.store.inode {
			call.out.reason = .Unsafe_Path
			return
		}
		facts := wb.Policy_Facts{device = policy.device, inode = policy.inode, bot = call.bot, revision = u64(policy.revision), active = policy.life == .Active}
		call.out = run_delegation(call, facts)
	}
	reply.policy = topicstore.with_policy(topic_dir, tp.MainBot_ID(d.bot), req.topic, &call, locked, allocator)
	reply.result = call.out
	return
}

// Durability barriers before a repeated request is confirmed.
@(private)
image_barrier :: proc(s: ^Store) -> wb.Reason {
	fd := i32(posix_open_image(s.dir))
	if fd < 0 {return .Indeterminate}
	defer posix_close(fd)
	if !sync_fd(fd) || fullsync(fd) != .None || !sync_fd(s.dir) {return .Indeterminate}
	return .None
}

@(private)
run_delegation :: proc(call: ^Delegation_Call, facts: wb.Policy_Facts) -> (r: wb.Result) {
	s := call.store
	if s.needs_reload {
		r.reason = .Indeterminate
		return
	}
	if sys_flock(s.dir, 2 | 4) != 0 {
		r.reason = .IO
		if sys_errno()^ == EWOULDBLOCK {r.reason = .Busy}
		return
	}
	defer sys_flock(s.dir, 8)
	state, why := load(s, call.allocator)
	if why != .None {
		r.reason = why
		return
	}
	defer wb.state_release(&state)
	at, ok := call.clock(call.ctx)
	if !ok {
		r.reason = .Clock_Regressed
		return
	}
	// The candidate is checked and applied in memory only. Nothing is
	// visible until publication below.
	r = wb.delegation_apply(&state, call.expected, call.req, call.sig, at, facts)
	if r.replayed {
		if b := image_barrier(s); b != .None {r = wb.Result{reason = b}}
		return
	}
	if r.reason != .None || !r.changed {return}
	refuse :: proc(r: wb.Result, why: wb.Reason) -> wb.Result {
		return wb.Result{reason = why, version = r.version - 1}
	}
	if call.req.delegation.route == .Run {
		input, found := wb.delegation_input(&state, call.req.task)
		if !found {return refuse(r, .Bad_Evidence)}
		out: [wb.MAX_TEXT]u8
		n, ran := call.runner(call.ctx, input, out[:])
		if !ran || n < 1 || n > len(out) || string(out[:n]) != string(call.req.payload) || wb.sha256(out[:n]) != call.req.ref {
			return refuse(r, .Bad_Evidence)
		}
		sealed, sok := call.clock(call.ctx)
		if !sok || sealed < at {return refuse(r, .Clock_Regressed)}
		if sealed >= call.req.delegation.prior_deadline {return refuse(r, .Lease_Expired)}
	}
	image, ierr := encode_image(&state, call.allocator)
	if ierr != .None {return refuse(r, ierr)}
	defer delete(image, call.allocator)
	if pr := publish(s, image, state.version); pr != .None {
		r.reason = pr
		r.changed = pr == .Indeterminate
		if pr != .Indeterminate {r.version = state.version - 1}
	}
	return
}
