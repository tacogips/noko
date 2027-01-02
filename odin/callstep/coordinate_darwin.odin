#+build darwin
package callstep

// At-most-once issue of one selected step: reserve a fresh key, commit the
// issue, run and join, commit the terminal receipt, then reopen and compare.
// Every admission and settlement decision is the one in decide.

import "core:crypto"
import "core:mem"
import "core:strings"
import "decide"

// Test failure points. Production passes the zero value.
Fault :: enum u8 {None, Reserve_Commit, Issue_Commit, Settle_Commit, Damage_Readback, Close_Readback, Reopen_Readback}

Executed :: struct {
	status:     decide.Status,
	issues:     u32,
	has_output: bool,
	length:     int,
}

// run returns only after every worker it started was physically joined. It
// writes at most len(out) accepted bytes.
Executor :: struct {
	ctx:       rawptr,
	now_ms:    proc(ctx: rawptr) -> u64,
	cancelled: proc(ctx: rawptr) -> bool,
	run:       proc(ctx: rawptr, remaining_ms: u64, out: []u8) -> Executed,
	// live retains the verified catalog through logical issue; release_live
	// releases it on the invocation thread, before any physical dispatch.
	live:      proc(ctx: rawptr) -> bool,
	release_live: proc(ctx: rawptr) -> bool,
}

// facts.elapsed_ms and facts.cancelled are sampled here from the executor.
Request :: struct {
	root:       Store_Root,
	run_id:     u64,
	binding:    decide.Binding,
	facts:      decide.Facts,
	started_ms: u64,
	fault:      Fault,
	conversation: ^Conversation,
}

Outcome :: struct {
	status:     decide.Status,
	verdict:    decide.Verdict,
	issues:     u32,
	receipted:  bool,
	has_output: bool,
	length:     int,
	buffer:     []u8,
	allocator:  mem.Allocator,
	execution:  Execution_ID,
}

output_bytes :: proc(o: ^Outcome) -> []u8 {
	if o.buffer == nil || !o.has_output {return nil}
	return o.buffer[:o.length]
}

release_outcome :: proc(o: ^Outcome) {
	if o.buffer != nil {
		mem.zero_explicit(raw_data(o.buffer), len(o.buffer))
		delete(o.buffer, o.allocator)
	}
	o^ = {}
}

@(private)
sample :: proc(req: ^Request, ex: Executor) -> decide.Facts {
	f := req.facts
	now := ex.now_ms(ex.ctx)
	// A clock that moved backwards counts as expiry.
	f.elapsed_ms = now - req.started_ms if now >= req.started_ms else max(u64)
	f.cancelled = ex.cancelled(ex.ctx)
	return f
}

coordinate :: proc(request: Request, ex: Executor, a: mem.Allocator) -> (o: Outcome, err: Error) {
	req := request
	if req.run_id == 0 || req.run_id > u64(max(i64)) || ex.now_ms == nil || ex.cancelled == nil || ex.run == nil || (ex.live == nil) != (ex.release_live == nil) {
		return {}, .Refused
	}
	encoded: [MAX_BINDING_BYTES]u8
	size, fits := encode_binding(req.binding, encoded[:])
	if !fits {return {}, .Refused}
	identity := encoded[:size]

	// A preflight refusal leaves no reservation.
	early := decide.issue_verdict(sample(&req, ex), true, 0)
	if early == .Cancelled || early == .Expired {
		o.verdict = early
		o.status = .Cancelled if early == .Cancelled else .Timed_Out
		return o, .None
	}
	if early != .Issue {return {verdict = early}, .Refused}
	if ex.live != nil {
		if !ex.live(ex.ctx) {return {}, .Refused}
		if !ex.release_live(ex.ctx) {return {}, .Storage}
	}
	if c := req.conversation; c != nil && (req.binding.route != .Agent || !scope_matches_owner(req.root,&c.scope)) {
		return {}, .Refused
	}

	// All storage exists before any effect.
	buffer, alloc_err := make([]u8, 2 * MAX_OUTPUT, a)
	if alloc_err != nil {return {}, .Out_Of_Memory}
	// The caller releases the outcome on every path.
	o.buffer, o.allocator = buffer, a
	out, readback := buffer[:MAX_OUTPUT], buffer[MAX_OUTPUT:]

	random: [8]u8
	crypto.rand_bytes(random[:])
	ticket: u64
	for b in random {ticket = ticket << 8 | u64(b)}
	ticket = max(ticket & u64(max(i64)), 1)

	held := false
	defer if held {_ = ex.release_live(ex.ctx)}
	if ex.live != nil {
		held = ex.live(ex.ctx)
		if !held {return o,.Refused}
	}
	mode := Store_Mode.Conversation if req.conversation != nil else .Ordinary
	db := open_store(req.root,mode) or_return
	defer if db != nil {_ = close_store(db)}
	if req.fault == .Reserve_Commit {return o, .Storage}
	store_reserve(db, req.run_id, ticket, identity, req.conversation) or_return
	state, reserved := decide.reserve({}, req.binding, ticket)
	if !reserved {return o, .Refused}

	verdict: decide.Verdict
	state, verdict = decide.issue(state, req.binding, sample(&req, ex))
	o.verdict = verdict
	executed: Executed
	from := Stored_Phase.Reserved
	#partial switch verdict {
	case .Issue:
		if req.fault == .Issue_Commit {return o, .Storage}
		store_advance(db, req.run_id, identity, .Reserved, {ticket = ticket, phase = .Issued, issues = 1}, nil) or_return
		from = .Issued
		if held {
			held = false
			if !ex.release_live(ex.ctx) {return o,.Storage}
		}
		now := sample(&req, ex)
		if now.cancelled {
			executed.status = .Cancelled
		} else if now.elapsed_ms >= now.timeout_ms {
			executed.status = .Timed_Out
		} else {
			executed = ex.run(ex.ctx, now.timeout_ms - now.elapsed_ms, out)
		}
		joined: bool
		state, joined = decide.join(state, ticket)
		if !joined {return o, .Refused}
	case .Cancelled, .Expired:
		if held {
			held = false
			if !ex.release_live(ex.ctx) {return o,.Storage}
		}
	case:
		return o, .Refused
	}

	if c := req.conversation; c != nil && executed.status == .Completed {
		id := vendor_id(&c.event)
		source := vendor_id(&c.source.event)
		valid := c.issued.run == req.run_id && c.issued.ordinal == req.binding.ordinal &&
			c.issued.serial > 0 && c.issued.serial <= req.facts.max_steps && id != "" &&
			(source == "" || id == source) && executed.has_output &&
			executed.length >= 0 && executed.length <= len(out)
		if valid {
			text := string(out[:executed.length])
			valid = !strings.contains(text,id) && (source == "" || !strings.contains(text,source))
		}
		if !valid {executed = {status=.Failed,issues=executed.issues}}
	}

	after := sample(&req, ex)
	cancelled := after.cancelled || verdict == .Cancelled
	expired := after.elapsed_ms >= after.timeout_ms || verdict == .Expired
	settled: bool
	state, settled = decide.settle(state, req.binding, ticket, executed.status, cancelled, expired)
	if !settled {return o, .Refused}
	row := Row{ticket = ticket, phase = .Terminal, status = state.status, issues = min(executed.issues, 1)}
	if state.status == .Completed && executed.has_output {
		if executed.length < 0 || executed.length > len(out) {return o, .Refused}
		row.has_output, row.length = true, executed.length
	}
	if req.fault == .Settle_Commit {return o, .Storage}
	store_advance(db, req.run_id, identity, from, row, out[:row.length], req.conversation) or_return
	if req.fault == .Damage_Readback {
		sql_run(db, "UPDATE receipts SET status=0") or_return
	}
	closing := db
	db = nil
	closed := close_store(closing)
	if closed != .None {return o,closed}
	if req.fault == .Close_Readback {return o,.Storage}

	// Report only what a fresh connection reads back.
	if req.fault == .Reopen_Readback {return o,.Storage}
	reopened := open_store(req.root,.Existing) or_return
	db = reopened
	stored := store_read(db, req.run_id, identity, readback) or_return
	if stored != row || string(readback[:stored.length]) != string(out[:row.length]) {return o, .Corrupt}
	if c := req.conversation; c != nil && row.status == .Completed {
		confirm_conversation(db,c,identity,readback) or_return
	}
	closing = db
	db = nil
	close_store(closing) or_return

	if c := req.conversation; c != nil && row.status == .Completed {
		o.execution = c.issued
	}
	o.status, o.issues, o.receipted = stored.status, stored.issues, true
	o.has_output, o.length = stored.has_output, stored.length
	copy(out, readback[:stored.length])
	return o, .None
}
