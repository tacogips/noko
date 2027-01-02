#+build darwin
package flowrun

// Typed standalone HTTP turn run (docs/migration/noko-workflow-http-grants.md,
// Gate A). run_with_turns takes the existing run inputs, a borrowed list of
// reviewed node requests and an independent trusted host context. It checks the
// whole plan against them, copies what it keeps, and only then starts the
// existing scheduler. A mismatch of any kind is Denied before the first effect.
//
// Ownership.
//   * Requests, offers and the context are borrowed until run_with_turns returns.
//   * One Turn_Run is allocated from `a` before any effect. It holds private
//     copies of every string it keeps and the run ledger of odin/httpgrant at a
//     stable address. It is released after every worker was joined.
//   * Each worker settles its own job through turn_job. The final text is
//     copied once into the job and the owned original is released at once.
//
// This path never reaches a local launcher, a Grant or a child directory, and
// it never imports odin/agentpolicy/worker. The separate adapter, send latch,
// broker redemption and settlement live in odin/httpgrant.

import "core:mem"
import "../adapter"
import "../httpgrant"
import "../httpturns"
import "../turnprofile"

// The host offer of one node. The handle is an opaque broker reference with no
// credential in it.
Turn_Offer :: struct {
	node_id: string,
	handle:  httpgrant.Handle,
}

// The trusted host context. It is independent of the node requests and of the
// workflow file. The clock of the run host is the only clock, so the context
// carries its identity only.
Turn_Context :: struct {
	broker:    httpgrant.Broker,
	offers:    []Turn_Offer,
	// Live revocation source of the owner. A missing probe denies the run.
	revoke:    httpturns.Revoke,
	// Optional bounded progress metadata. Never carries prompt or reply bytes.
	progress:  httpgrant.Progress_Sink,
	plan, owner_epoch, execution, clock_id: u64,
}

// A prepared node. Immutable after preparation.
@(private)
Turn_Node :: struct {
	req:    Turn_Request,
	handle: httpgrant.Handle,
}

// Run owned state. It must stay at one address until every worker is joined.
@(private)
Turn_Run :: struct {
	ledger:    httpgrant.Ledger,
	broker:    httpgrant.Broker,
	revoke:    httpturns.Revoke,
	progress:  httpgrant.Progress_Sink,
	plan, owner_epoch, execution: u64,
	count:     int,
	nodes:     [MAX_TURN_NODES]Turn_Node,
	text:      []u8, // backing of every copied string
	pplan:     ^Plan, // borrowed checked plan, used by a durable pool
}

@(private)
turn_find :: proc(turns: []Turn_Request, id: string) -> int {
	for i in 0 ..< len(turns) {
		if turns[i].node_id == id {
			return i
		}
	}
	return -1
}

@(private)
intern :: proc(buf: []u8, pos: ^int, s: string) -> string {
	n := copy(buf[pos^:], s)
	out := string(buf[pos^:pos^ + n])
	pos^ += n
	return out
}

// The context alone, before any plan check.
@(private)
turn_context_ok :: proc(c: Turn_Context) -> bool {
	if c.broker.lease == nil || c.broker.redeem == nil || c.broker.issuer == 0 || c.revoke.revoked == nil {
		return false
	}
	return c.plan != 0 && c.owner_epoch != 0 && c.execution != 0 && c.clock_id != 0
}

// Checks the whole plan against the requests and offers. Exactly one request
// and one offer must exist for every selected agent node, and none may be
// unknown, duplicated or unused. Nothing is allocated and nothing runs.
@(private)
turn_plan_ok :: proc(plan: ^Plan, turns: []Turn_Request, c: Turn_Context) -> bool {
	if !turn_context_ok(c) || len(turns) > MAX_TURN_NODES || len(c.offers) != len(turns) {
		return false
	}
	for i in 0 ..< len(turns) {
		if !turn_request_ok(turns[i]) || turn_find(turns[:i], turns[i].node_id) >= 0 {
			return false
		}
	}
	offered: [MAX_TURN_NODES]bool
	for o in c.offers {
		k := turn_find(turns, o.node_id)
		if !node_ok(o.node_id) || k < 0 || offered[k] {
			return false
		}
		if o.handle.issuer != c.broker.issuer || o.handle.id == 0 || o.handle.generation == 0 {
			return false
		}
		offered[k] = true
	}
	used: [MAX_TURN_NODES]bool
	for s in 0 ..< plan.n_steps {
		if plan_node_kind(plan, u32(s)) != .Agent {
			continue
		}
		k := turn_find(turns, plan_node_id(plan, u32(s)))
		if k < 0 {
			return false
		}
		used[k] = true
	}
	for k in 0 ..< len(turns) {
		if !used[k] {
			return false
		}
	}
	return true
}

@(private)
turn_release :: proc(tr: ^Turn_Run, a: mem.Allocator) {
	if tr == nil {
		return
	}
	// Every worker is joined by now. A late stop can only revoke.
	_ = httpgrant.ledger_terminate(&tr.ledger)
	if tr.text != nil {
		mem.zero_explicit(raw_data(tr.text), len(tr.text))
		delete(tr.text, a)
	}
	mem.zero_explicit(tr, size_of(Turn_Run))
	free(tr, a)
}

// Builds the immutable private state. Returns Denied for any mismatch and
// Out_Of_Memory with nothing leaked when an allocation fails.
@(private)
turn_prepare :: proc(plan: ^Plan, cfg: Run_Config, host: Host, turns: []Turn_Request, c: Turn_Context, a: mem.Allocator) -> (tr: ^Turn_Run, code: Code) {
	if cfg.grant != nil {
		return nil, .Denied
	}
	now := host.now_ms(host.ctx)
	if cfg.deadline_ms > max(u64) - now {
		return nil, .Denied
	}
	return turn_prepare_at(plan, cfg.run_id, now + cfg.deadline_ms, turns, c, a)
}

// The shared preparation. `run_end_ms` is the absolute end on the shared
// monotonic clock. The durable host calls it through turn_host_prepare.
@(private)
turn_prepare_at :: proc(plan: ^Plan, run_id, run_end_ms: u64, turns: []Turn_Request, c: Turn_Context, a: mem.Allocator) -> (tr: ^Turn_Run, code: Code) {
	if run_id == 0 || run_end_ms == 0 || !turn_plan_ok(plan, turns, c) {
		return nil, .Denied
	}
	// HTTP turns have no tools, so a stated level cannot be honoured.
	if turns_access_check(plan).refused {
		return nil, .Access_Unsupported
	}
	size := 0
	for r in turns {
		size += len(r.node_id) + len(r.request.vendor) + len(r.request.model)
	}
	made, err := new(Turn_Run, a)
	if err != nil {
		return nil, .Out_Of_Memory
	}
	tr = made
	text, terr := make([]u8, size, a)
	if terr != nil {
		free(tr, a)
		return nil, .Out_Of_Memory
	}
	tr.text = text
	pos := 0
	for r, i in turns {
		n := Turn_Node{req = r}
		q := r.request
		n.req.node_id = intern(text, &pos, r.node_id)
		q.vendor = intern(text, &pos, r.request.vendor)
		q.model = intern(text, &pos, r.request.model)
		// Validated equal to the static base, so the copy holds no borrowed byte.
		q.endpoint = turnprofile.base_of(turnprofile.profile_of(q.vendor))
		// Every other string is empty or the static exact base, so no borrowed
		// byte survives in the copy.
		n.req.request = q
		n.req.authority.request = q
		n.req.launcher.vendor, n.req.launcher.model = q.vendor, q.model
		n.req.authority.http.endpoint, n.req.launcher.http.endpoint, n.req.workspace.http.endpoint = q.endpoint, q.endpoint, q.endpoint
		for o in c.offers {
			if o.node_id == r.node_id {
				n.handle = o.handle
			}
		}
		tr.nodes[i] = n
	}
	tr.count = len(turns)
	tr.pplan = plan
	tr.broker, tr.revoke, tr.progress = c.broker, c.revoke, c.progress
	tr.plan, tr.owner_epoch, tr.execution = c.plan, c.owner_epoch, c.execution
	if !httpgrant.ledger_init(&tr.ledger, run_id, c.plan, c.owner_epoch, c.clock_id, run_end_ms) {
		turn_release(tr, a)
		return nil, .Denied
	}
	return tr, .None
}

// The typed sibling of `run`. The plan, requests, context, host and allocator are
// borrowed through the call and every worker is joined before it returns. Missing
// or mismatched authority is Denied with no effect. `cfg.grant` must be nil,
// because every agent node is an HTTP node here. The result follows `run`.
run_with_turns :: proc(plan: ^Plan, cfg: Run_Config, host: Host, turns: []Turn_Request, ctx: Turn_Context, a: mem.Allocator) -> (res: Run_Result) {
	res.a = a
	if plan == nil || !plan.admitted || cfg.run_id == 0 || host.now_ms == nil {
		res.code = .Internal
		return
	}
	if cfg.deadline_ms < 1 || cfg.deadline_ms > MAX_DEADLINE_MS {
		res.code = .Usage
		return
	}
	tr, code := turn_prepare(plan, cfg, host, turns, ctx, a)
	if code != .None {
		res.code = code
		return
	}
	res = run_with(plan, nil, cfg, host, a, tr)
	turn_release(tr, a)
	return
}

@(private)
turn_node_of :: proc(tr: ^Turn_Run, id: string) -> ^Turn_Node {
	if tr == nil {
		return nil
	}
	for i in 0 ..< tr.count {
		if tr.nodes[i].req.node_id == id {
			return &tr.nodes[i]
		}
	}
	return nil
}

// Refuses a start for any effect that is not an agent effect of a prepared node.
@(private)
turn_effect_ok :: proc(job: ^Job) -> bool {
	return job.eff.kind == .Agent && job.eff.ticket.serial != 0 && turn_node_of((^Turn_Run)(job.turn), job.eff.node_id) != nil
}

// The live revocation source of one worker. A stop of the run, a signal or the
// host probe revokes. A missing probe counts as revoked.
@(private)
Turn_Probe :: struct {
	job:   ^Job,
	host:  httpturns.Revoke,
	// Durable host probe (clock or boot loss). Nil for the standalone scheduler.
	extra: httpturns.Revoke,
}

@(private)
turn_revoked :: proc(ctx: rawptr) -> bool {
	p := (^Turn_Probe)(ctx)
	if job_stop_requested(p.job) || host_cancelled(nil) {
		return true
	}
	if p.extra.revoked != nil && p.extra.revoked(p.extra.ctx) {
		return true
	}
	return p.host.revoked == nil || p.host.revoked(p.host.ctx)
}

// The durable counters and host adapters of one dispatched attempt. The
// runhost coordinator fills it from the acknowledged Dispatch only. Every
// counter is nonzero and distinct from the ticket serial where the store keeps
// a separate value. The clock is the host session clock adapter, never the pool
// clock, so a lost clock or a changed boot can never read as a timestamp.
Turn_Bind :: struct {
	slot_generation, attempt_ordinal, dispatch_revision: u64,
	clock:  adapter.Clock,
	revoke: httpturns.Revoke,
}

// True when requests, offers and context cover exactly the agent nodes of the
// plan. Nothing is allocated and nothing runs.
turn_host_check :: proc(plan: ^Plan, turns: []Turn_Request, c: Turn_Context) -> bool {
	return plan != nil && plan.admitted && turn_plan_ok(plan, turns, c)
}

// Prepares the typed state for a durable host. `run_end_ms` is the absolute end
// on the host session clock. The result is an opaque handle that must stay
// untouched until every worker is joined, then be given to turn_host_release.
turn_host_prepare :: proc(plan: ^Plan, run_id, run_end_ms: u64, turns: []Turn_Request, c: Turn_Context, a: mem.Allocator) -> (handle: rawptr, code: Code) {
	if plan == nil || !plan.admitted {
		return nil, .Internal
	}
	tr, pcode := turn_prepare_at(plan, run_id, run_end_ms, turns, c, a)
	if pcode != .None {
		return nil, pcode
	}
	return tr, .None
}

// Releases with the allocator of preparation after every worker was joined.
turn_host_release :: proc(handle: rawptr, a: mem.Allocator) {
	turn_release((^Turn_Run)(handle), a)
}

// Closes the ledger once so no new issue is accepted. Safe to repeat.
turn_host_terminate :: proc(handle: rawptr) {
	if handle != nil {
		_ = httpgrant.ledger_terminate(&(^Turn_Run)(handle).ledger)
	}
}

// Begins one durable agent effect. The pool starts it only after the caller's
// acknowledged Dispatch commit. A refused start owes no join.
effect_pool_begin_turn :: proc(pool: ^Effect_Pool, eff: Effect, handle: rawptr, bind: Turn_Bind) -> (^Job, bool) {
	tr := (^Turn_Run)(handle)
	if pool == nil || pool.rn == nil || tr == nil || len(eff.input) > MAX_JOINED_BYTES {
		return nil, false
	}
	if bind.slot_generation == 0 || bind.attempt_ordinal == 0 || bind.dispatch_revision == 0 || bind.clock.now_ms == nil || bind.revoke.revoked == nil {
		return nil, false
	}
	if turn_node_of(tr, eff.node_id) == nil || tr.pplan == nil {
		return nil, false
	}
	for k in 0 ..< len(pool.rn.jobs) {
		job := &pool.rn.jobs[k]
		if job.used {
			continue
		}
		copy(pool.inputs[k][:], eff.input)
		eff2 := eff
		eff2.input = string(pool.inputs[k][:len(eff.input)])
		pool.binds[k] = bind
		job.grant = nil
		job.command = {}
		job.command_failed = false
		job.turn = tr
		job.bind = &pool.binds[k]
		job.owner = pool.rn
		job.used = true
		job.done = 0
		job.n = 0
		job.status = .Internal
		job.verified = false
		job.usage = {}
		job.interruption, job.watch_epoch = {}, 0
		job.recovery = false
		job.eff = eff2
		if !host_start(&pool.rc, job) {
			job.used = false
			job.verified = false
			job.turn = nil
			job.bind = nil
			return nil, false
		}
		return job, true
	}
	return nil, false
}

when ODIN_TEST {
	// Test-only synthetic settlement. It replaces only the final settle step of
	// httpgrant.dispatch. Admission, manifest, ledger issue, store, pool, join and
	// collector paths stay real. No production build can select it and no stored
	// data names it.
	Turn_Settle :: #type proc(ctx: rawptr, o: httpgrant.Offer, a: httpgrant.Authority, alloc: mem.Allocator) -> httpgrant.Dispatch

	// Reports the checked identity of one attempt just before its issue, so a
	// synthetic broker can attest exactly what the host derived.
	Turn_Observe :: #type proc(ctx: rawptr, id: httpgrant.Identity)

	@(private)
	g_turn_settle: Turn_Settle
	@(private)
	g_turn_observe: Turn_Observe
	@(private)
	g_turn_settle_ctx: rawptr

	// Sets (or with nils clears) the seam. Tests run one native thread at a time.
	turn_test_settle_set :: proc(f: Turn_Settle, ctx: rawptr, observe: Turn_Observe = nil) {
		g_turn_settle, g_turn_observe, g_turn_settle_ctx = f, observe, ctx
	}
}

@(private)
turn_status_of_result :: proc "contextless" (r: httpgrant.Result) -> Status {
	#partial switch r {
	case .Expired:
		return .Timed_Out
	case .Revoked:
		return .Cancelled
	}
	return .Failed
}

// Never maps a stop after the charge to success. Only a published, resolved
// lifecycle with an Ok verdict reaches Ok, and the caller checks the text.
@(private)
turn_status_of_outcome :: proc "contextless" (o: httpgrant.Outcome) -> Status {
	if o.verdict == .Out_Of_Memory {
		return .Out_Of_Memory
	}
	#partial switch o.cause {
	case .Timeout:
		return .Timed_Out
	case .Revoked, .Cancelled, .Sink_Closed:
		return .Cancelled
	}
	return .Failed
}

// One HTTP dispatch on the worker thread. Issues one grant for the logical
// attempt, dispatches it once, and settles the job once. The ticket serial maps
// to every checked nonzero ID, so a later ticket is a different attempt. The
// actual prompt and identity are resolved here and never taken from the
// template.
@(private)
turn_job :: proc(job: ^Job, a: mem.Allocator) {
	job.usage = {}
	rn := job.owner
	tr := (^Turn_Run)(job.turn)
	eff := job.eff
	t := eff.ticket
	node := turn_node_of(tr, eff.node_id)
	// tr.pplan is immutable after turn_prepare_at, so a durable pool never
	// writes the shared Runner.plan while a sibling worker reads it.
	plan := tr.pplan if tr != nil && tr.pplan != nil else rn.plan
	if node == nil || plan == nil || t.serial == 0 || t.run_id != rn.run_id || int(t.step) >= plan.n_steps {
		job_complete(job, .Internal, nil)
		return
	}
	if job_stop_requested(job) || host_cancelled(nil) {
		job_complete(job, .Cancelled, nil)
		return
	}
	idbuf: [20]u8
	node_index := plan.steps[t.step].node
	serial := u64(t.serial)
	// The durable host supplies the three store counters. The standalone
	// scheduler has no store, so its serial names every one of them.
	bind := (^Turn_Bind)(job.bind)
	generation, ordinal, revision := serial, serial, serial
	if bind != nil {
		generation, ordinal, revision = bind.slot_generation, bind.attempt_ordinal, bind.dispatch_revision
	}
	id := httpgrant.Identity {
		run               = t.run_id,
		plan              = tr.plan,
		owner_epoch       = tr.owner_epoch,
		execution         = tr.execution,
		step              = u64(t.step) + 1,
		node              = u64(node_index) + 1,
		execution_index   = t.serial,
		step_index        = t.step,
		node_index        = u32(node_index),
		slot_generation   = generation,
		attempt_ordinal   = ordinal,
		dispatch_revision = revision,
		serial            = serial,
	}
	names := httpgrant.Names{execution = decimal(idbuf[:], t.run_id), step = eff.step_id, node = eff.node_id}
	request := node.req.request
	request.attempt = httpgrant.attempt_of(id)
	request.prompt = eff.input
	authority := node.req.authority
	authority.request = request
	offer := httpgrant.Offer {
		identity  = id,
		names     = names,
		request   = request,
		authority = authority,
		launcher  = node.req.launcher,
		workspace = node.req.workspace,
		limits    = node.req.limits,
	}
	probe := Turn_Probe{job = job, host = tr.revoke}
	clock := adapter.Clock{ctx = rn.host.ctx, now_ms = rn.host.now_ms}
	if bind != nil {
		probe.extra = bind.revoke
		clock = bind.clock
	}
	trusted := httpgrant.Authority {
		broker = tr.broker,
		handle = node.handle,
		revoke = {ctx = &probe, revoked = turn_revoked},
		clock  = clock,
	}
	when ODIN_TEST {
		if g_turn_observe != nil {
			g_turn_observe(g_turn_settle_ctx, id)
		}
	}
	_, issued, _ := httpgrant.issue(&tr.ledger, offer, trusted)
	if issued != .Ok {
		job_complete(job, turn_status_of_result(issued), nil)
		return
	}
	d: httpgrant.Dispatch
	when ODIN_TEST {
		if g_turn_settle != nil {
			d = g_turn_settle(g_turn_settle_ctx, offer, trusted, a)
		} else {
			d = httpgrant.dispatch(&tr.ledger, offer, trusted, tr.progress, a)
		}
	} else {
		d = httpgrant.dispatch(&tr.ledger, offer, trusted, tr.progress, a)
	}
	defer httpgrant.release(&d, a)
	if d.result != .Settled {
		job_complete(job, turn_status_of_result(d.result), nil)
		return
	}
	text := bytes_of(d.text)
	if !d.outcome.published || d.outcome.unresolved || d.outcome.verdict != .Ok || !text_valid(text) {
		job_complete(job, turn_status_of_outcome(d.outcome), nil)
		return
	}
	// The usage sample is written before the job is published, so it is read
	// only after the join. A missing field stays missing and is never zeroed.
	job.usage = Usage_Snapshot{valid = true, ticket = t, route = .Http_Turn, usage = d.usage}
	job_complete(job, .Ok, text)
}
