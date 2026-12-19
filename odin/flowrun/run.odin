package flowrun

// Reusable runner (design.md "Ownership and execution"). One coordinator calls
// the scheduler in machine.odin; workers (started through Host) never touch
// it. They only fill a Job record and publish it with a release store.
//
// Ownership:
//   * The caller owns the plan, grant, host context and allocator through
//     `run` and until every worker has been joined, which `run` guarantees
//     before it returns.
//   * `run` allocates one non-moving Runner and one final output buffer from
//     `a`, both before any effect. A failed allocation is out_of_memory with no
//     effect and nothing leaked. The Runner is zeroed and freed before return.
//   * The Run_Result owns its output (when code is None). Release it with
//     run_result_release, which is idempotent.
//   * An Effect borrows its input (the Runner's text buffers or the plan pool).
//     The input stays valid until the job is joined, even after revocation.
//   * A completion carries its ticket and borrowed bytes that are valid only
//     through settlement; accepted data is copied before the job is released.

import "base:intrinsics"
import "core:mem"
import codexturn "../codexturn"
import agentusage "../agentusage"
import agent "../../vendor/miko/agent"

Status :: enum u8 {
	Ok,
	Failed,
	Cancelled,
	Timed_Out,
	Out_Of_Memory,
	Internal,
}

// Immutable descriptor of one dispatch. Strings point into the plan pool and
// the Runner buffers and are borrowed until the job is joined.
Effect :: struct {
	ticket:  Ticket,
	kind:    Node_Kind,
	step_id: string,
	node_id: string,
	input:   string,
}

// Trusted caller authority. Never read from workflow data.
Grant :: struct {
	executable:  string,
	working_dir: string,
	home:        string,
	model:       string,
}

Completion :: struct {
	ticket: Ticket,
	status: Status,
	data:   []u8, // borrowed; valid through settlement only
	// Codex route evidence carried from the job (zero for other routes).
	cx_code:    codexturn.Code,
	// Final-turn usage carried from the job (both routes; zero otherwise).
	usage:      agent.Usage,
	has_usage:  bool,
}

// A stable per-dispatch record owned by the Runner. The worker may write
// `out`, `n` and `status` and then publish them with job_complete; nothing else.
Job :: struct {
	owner:  ^Runner,
	used:   bool, // coordinator only
	eff:    Effect,
	done:   u32, // atomic: 0 running, 1 published
	status: Status,
	n:      int,
	out:    [MAX_TEXT_BYTES]u8,
	handle: rawptr, // host owned (thread record)
	// Evidence written by the worker before job_complete.
	cx_code:    codexturn.Code,
	usage:      agent.Usage,
	has_usage:  bool,
}

Host :: struct {
	ctx:       rawptr,
	// Begin one agent effect asynchronously. False means it never started.
	// The host must publish with job_complete exactly once when it did start.
	start:     proc(ctx: rawptr, job: ^Job) -> bool,
	// Block until the worker behind this job has fully returned. Called once
	// per started job, from the coordinator only.
	join:      proc(ctx: rawptr, job: ^Job),
	// Sleep at most ms. May be nil.
	wait:      proc(ctx: rawptr, ms: u64),
	now_ms:    proc(ctx: rawptr) -> u64, // monotonic
	cancelled: proc(ctx: rawptr) -> bool, // external cancellation
}

Run_Config :: struct {
	run_id:      u64, // nonzero, fresh across runs sharing a completion channel
	max_steps:   u32, // 1..256
	deadline_ms: u64, // 1..86_399_000 (1..300_000 on the Codex route)
	grant:       ^Grant, // required when the plan has an agent step
	codex:       ^codexturn.Profile, // mutually exclusive with grant
}

Run_Result :: struct {
	code:    Code,
	term:    Term,
	used:   u32,
	output: []u8, // owned, full capacity; valid prefix is `len`
	len:    int,
	a:      mem.Allocator,
	// Codex route: first frozen failure code.
	fx_code: Code,
	// Typed per-turn usage ledger (agentusage design). Sealed rows survive
	// a later failure; render emits one line per sealed success in order.
	acct: agentusage.Ledger,
	acct_max_serial: u32,
}

result_bytes :: proc(r: ^Run_Result) -> []u8 {
	if r.output == nil {
		return nil
	}
	return r.output[:r.len]
}

// Idempotent. Zeroes and frees the output with the allocator that made it.
run_result_release :: proc(r: ^Run_Result) {
	if r.output != nil {
		mem.zero_explicit(raw_data(r.output), len(r.output))
		delete(r.output, r.a)
	}
	r^ = {}
}

Runner :: struct {
	plan:      ^Plan,
	sched:     Sched,
	host:      Host,
	grant:     ^Grant,
	run_id:    u64,
	start_ms:  u64,
	budget_ms: u64,
	stop:      u32, // atomic: workers must abandon their effect
	jobs:      [MAX_CONCURRENCY]Job,
	slots:     [MAX_ITEMS][MAX_TEXT_BYTES]u8,
	slot_len:  [MAX_ITEMS]int,
	cur:       [2][MAX_JOINED_BYTES]u8, // alternating text buffers
	cur_idx:   int,
	cur_len:   int,
	wave_src:  u32, // step whose fanout declares the live wave
	final:     []u8, // owned by the caller on success
	final_len: int,
	codex_profile: ^codexturn.Profile,
	acct:          agentusage.Ledger,
	acct_cand:     agentusage.Ledger, // prevalidated candidate, published on acceptance
	acct_max:      u32,
	fx_code:       codexturn.Code,
	fx_has:        bool,
}

// --- Typed usage accounting (agentusage design, host contract) -------------
// Coordinator-only. One reservation per accepted agent dispatch, made before
// launch; one candidate seal prevalidated before settlement and committed
// only when the scheduler accepts the same ticket. No callback intervenes.

@(private)
acct_key :: proc(rn: ^Runner, t: Ticket) -> agentusage.Key {
	provider := agentusage.Provider.Claude_Code
	transport := agentusage.Transport.Claude_Stream
	if rn.codex_profile != nil {
		provider = .Codex
		transport = .Codex_App_Server
	}
	return agentusage.Key {
		run        = rn.run_id,
		generation = u64(t.serial), // fresh serial per attempt: generation follows it
		route_id   = 1, // one pinned route per invocation (grant/profile fixed)
		serial     = t.serial,
		step       = t.step,
		wave       = t.wave,
		item       = t.item,
		provider   = provider,
		transport  = transport,
	}
}

// Candidate seal for one agent ticket at the next ordinal. Stores the
// candidate in rn.acct_cand; the caller commits it only if settlement is
// accepted. False leaves rn.acct unchanged.
@(private)
acct_candidate :: proc(rn: ^Runner, t: Ticket, disp: agentusage.Disposition, final_mode: agentusage.Final_Mode, u: agent.Usage) -> bool {
	eff_mode := final_mode
	if disp == .Unknown {
		eff_mode = .Discard
	}
	snap, st := agentusage.snapshot(&rn.acct, t.serial)
	if st != .Applied || snap.phase != .Open {
		return false
	}
	cand := rn.acct
	rcpt := agentusage.Receipt{sequence = snap.sequence + 1, epoch = snap.epoch, disposition = disp, mode = eff_mode, usage = u}
	if agentusage.finish(&cand, acct_key(rn, t), rcpt) != .Applied {
		return false
	}
	rn.acct_cand = cand
	return true
}

@(private)
acct_commit :: proc(rn: ^Runner, t: Ticket) {
	rn.acct = rn.acct_cand
	if t.serial > rn.acct_max {
		rn.acct_max = t.serial
	}
}

// Seal every still-open reservation Unknown/Discard (coordinator stop).
// Workers never touch the ledger, so this is safe before physical drain.
@(private)
acct_close_open :: proc(rn: ^Runner) {
	for serial in u32(1) ..= rn.acct_max {
		snap, st := agentusage.snapshot(&rn.acct, serial)
		if st != .Applied || snap.phase != .Open {
			continue
		}
		key := acct_key(rn, Ticket{run_id = rn.run_id, serial = serial, step = snap.key.step, wave = snap.key.wave, item = snap.key.item})
		_ = agentusage.finish(&rn.acct, key, agentusage.Receipt{
			sequence = snap.sequence + 1, epoch = snap.epoch,
			disposition = .Unknown, mode = .Discard,
		})
	}
}

// Worker side: copy the outcome into the job and publish it. A result larger
// than one text is never published.
job_complete :: proc(job: ^Job, status: Status, data: []u8) {
	st := status
	n := len(data)
	if n > MAX_TEXT_BYTES {
		st, n = .Failed, 0
	}
	if n > 0 {
		copy(job.out[:n], data[:n])
	}
	job.n = n
	job.status = st
	intrinsics.atomic_store_explicit(&job.done, 1, .Release)
}

job_stop_requested :: proc(job: ^Job) -> bool {
	return intrinsics.atomic_load_explicit(&job.owner.stop, .Acquire) != 0
}

@(private)
signal_stop :: proc(rn: ^Runner) {
	intrinsics.atomic_store_explicit(&rn.stop, 1, .Release)
}

@(private)
terminal :: proc(rn: ^Runner) -> bool {
	return rn.sched.phase == .Terminal
}

// One linearizing sample: cancellation first, then expiry. A clock that moved
// backwards counts as expiry.
@(private)
boundary :: proc(rn: ^Runner) {
	if terminal(rn) {
		return
	}
	if rn.host.cancelled != nil && rn.host.cancelled(rn.host.ctx) {
		sched_stop(&rn.sched, .Cancelled)
		signal_stop(rn)
		return
	}
	_, ok := remaining_ms(rn.start_ms, rn.host.now_ms(rn.host.ctx), rn.budget_ms)
	if !ok {
		sched_stop(&rn.sched, .Timeout)
		signal_stop(rn)
	}
}

// Remaining time for a worker at dispatch. No renewal for a later node.
runner_remaining :: proc(rn: ^Runner) -> (u64, bool) {
	return remaining_ms(rn.start_ms, rn.host.now_ms(rn.host.ctx), rn.budget_ms)
}

@(private)
emit :: proc(dst: []u8, pos: ^int, b: u8) -> bool {
	if pos^ >= len(dst) {
		return false
	}
	dst[pos^] = b
	pos^ += 1
	return true
}

// Compact JSON array of n child texts. The capacity is checked before every
// append, so the worst case of 196 633 bytes either fits or fails cleanly.
join_array :: proc(slots: ^[MAX_ITEMS][MAX_TEXT_BYTES]u8, lens: ^[MAX_ITEMS]int, n: int, dst: []u8) -> (size: int, ok: bool) {
	hex := "0123456789abcdef"
	pos := 0
	emit(dst, &pos, '[') or_return
	for i in 0 ..< n {
		if i > 0 {
			emit(dst, &pos, ',') or_return
		}
		emit(dst, &pos, '"') or_return
		for k in 0 ..< lens[i] {
			b := slots[i][k]
			switch {
			case b == '"' || b == '\\':
				emit(dst, &pos, '\\') or_return
				emit(dst, &pos, b) or_return
			case b < 0x20:
				emit(dst, &pos, '\\') or_return
				emit(dst, &pos, 'u') or_return
				emit(dst, &pos, '0') or_return
				emit(dst, &pos, '0') or_return
				emit(dst, &pos, hex[b >> 4]) or_return
				emit(dst, &pos, hex[b & 15]) or_return
			case:
				emit(dst, &pos, b) or_return
			}
		}
		emit(dst, &pos, '"') or_return
	}
	emit(dst, &pos, ']') or_return
	return pos, true
}

// Settle one completion. Rejects everything that is not exactly one live
// ticket before touching its payload: wrong run, fabricated index, duplicate,
// late (after terminal) and out-of-order all leave the Runner unchanged.
@(private)
settle :: proc(rn: ^Runner, c: Completion) -> bool {
	t := c.ticket
	if terminal(rn) || !sched_is_live(&rn.sched, t) {
		return false
	}
	status := c.status
	kind := plan_node_kind(rn.plan, t.step)
	if status == .Ok && kind == .Agent && !text_valid(c.data) {
		status = .Failed
	}
	limit := MAX_JOINED_BYTES
	if t.wave != 0 {
		limit = MAX_TEXT_BYTES
	}
	if status == .Ok && len(c.data) > limit {
		status = .Failed
	}
	// Prevalidate the usage seal before it can commit. An accounting
	// failure on an otherwise verified turn withholds the output and
	// settles as a plain failure (never reissued); unsuccessful turns use
	// Discard on the present Miko paths.
	acct_ok := true
	if kind == .Agent {
		disp: agentusage.Disposition
		mode: agentusage.Final_Mode
		switch status {
		case .Ok:        disp, mode = .Success, .Replace
		case .Cancelled: disp, mode = .Cancelled, .Discard
		case .Timed_Out: disp, mode = .Timed_Out, .Discard
		case .Out_Of_Memory, .Internal: disp, mode = .Unknown, .Discard
		case .Failed:    disp, mode = .Failed, .Discard
		}
		acct_ok = acct_candidate(rn, t, disp, mode, c.usage)
		if !acct_ok && status == .Ok {
			status = .Failed
			acct_ok = acct_candidate(rn, t, .Unknown, .Discard, agent.Usage{})
		}
		_ = acct_ok
	}
	if kind == .Agent && rn.codex_profile != nil {
		if status != .Ok && !rn.fx_has {
			// A validation rejection above (invalid/oversized data) or a
			// host completion without Codex evidence has cx_code == None;
			// never latch None, or the final mapping would overwrite a
			// failed workflow's code to None (exit 0). Map it explicitly.
			codex_code := c.cx_code
			if codex_code == .None {
				codex_code = .Unverified
			}
			rn.fx_code = codex_code
			rn.fx_has = true
		}
	}
	if status != .Ok {
		cause: Term
		switch status {
		case .Ok, .Failed:   cause = .Failed
		case .Cancelled:     cause = .Cancelled
		case .Timed_Out:     cause = .Timeout
		case .Out_Of_Memory: cause = .Out_Of_Memory
		case .Internal:      cause = .Internal
		}
		accepted := sched_settle_fail(&rn.sched, t, cause)
		if accepted {
			if kind == .Agent && acct_ok {
				acct_commit(rn, t)
			}
			signal_stop(rn) // reach every sibling
		}
		return accepted
	}

	if t.wave != 0 {
		wn := int(rn.sched.wave.n)
		before := rn.sched.joins
		if !sched_settle_success(&rn.sched, t, Route{}) {
			return false
		}
		if kind == .Agent && acct_ok {
			acct_commit(rn, t)
		}
		copy(rn.slots[t.item][:len(c.data)], c.data)
		rn.slot_len[t.item] = len(c.data)
		if rn.sched.joins != before {
			next := 1 - rn.cur_idx
			n, ok := join_array(&rn.slots, &rn.slot_len, wn, rn.cur[next][:])
			if !ok {
				sched_stop(&rn.sched, .Internal)
				signal_stop(rn)
				return true
			}
			rn.cur_idx, rn.cur_len = next, n
		}
		return true
	}

	route := plan_route(rn.plan, t.step, c.data)
	if !sched_settle_success(&rn.sched, t, route) {
		return false
	}
	if kind == .Agent && acct_ok {
		acct_commit(rn, t)
	}
	switch route.kind {
	case .Sink:
		copy(rn.final[:len(c.data)], c.data)
		rn.final_len = len(c.data)
	case .Local:
		next := 1 - rn.cur_idx
		copy(rn.cur[next][:len(c.data)], c.data)
		rn.cur_idx, rn.cur_len = next, len(c.data)
	case .Fanout:
		rn.wave_src = t.step
		rn.slot_len = {}
	}
	if terminal(rn) {
		signal_stop(rn)
	}
	return true
}

@(private)
free_job :: proc(rn: ^Runner) -> ^Job {
	for k in 0 ..< len(rn.jobs) {
		if !rn.jobs[k].used {
			return &rn.jobs[k]
		}
	}
	return nil
}

@(private)
bytes_of :: proc(s: string) -> []u8 {
	return transmute([]u8)s
}

// Carry out one issued ticket. Literal, pass and fail are local to the
// coordinator; only an agent crosses the Host boundary, once.
@(private)
dispatch :: proc(rn: ^Runner, t: Ticket) {
	p := rn.plan
	kind := plan_node_kind(p, t.step)
	input: string
	if t.wave == 0 {
		input = string(rn.cur[rn.cur_idx][:rn.cur_len])
	} else {
		input = plan_item(p, rn.wave_src, t.item)
	}
	switch kind {
	case .Literal:
		_ = settle(rn, Completion{ticket = t, status = .Ok, data = bytes_of(plan_literal(p, t.step))})
	case .Pass:
		_ = settle(rn, Completion{ticket = t, status = .Ok, data = bytes_of(input)})
	case .Fail:
		_ = settle(rn, Completion{ticket = t, status = .Failed})
	case .Agent:
		job := free_job(rn)
		if job == nil {
			_ = sched_settle_fail(&rn.sched, t, .Internal)
			signal_stop(rn)
			return
		}
		job.owner = rn
		job.used = true
		job.done = 0
		job.n = 0
		job.status = .Internal
		job.cx_code = .None
		job.usage = {}
		job.has_usage = false
		job.eff = Effect {
			ticket  = t,
			kind    = kind,
			step_id = plan_step_id(p, t.step),
			node_id = plan_node_id(p, t.step),
			input   = input,
		}
		// Reserve the usage row before launch (agentusage design). A
		// reservation refusal consumes the ticket without launching.
		if rst := agentusage.reserve(&rn.acct, acct_key(rn, t)); rst != .Applied && rst != .Duplicate {
			job.used = false
			_ = sched_settle_fail(&rn.sched, t, .Internal)
			signal_stop(rn)
			return
		}
		if t.serial > rn.acct_max {
			rn.acct_max = t.serial
		}
		if rn.host.start == nil || !rn.host.start(rn.host.ctx, job) {
			// The ticket is consumed and never retried. Seal the
			// reservation Unknown/Discard on that same acceptance.
			job.used = false
			if acct_candidate(rn, t, .Unknown, .Discard, agent.Usage{}) &&
			   sched_settle_fail(&rn.sched, t, .Internal) {
				acct_commit(rn, t)
			}
			signal_stop(rn)
		}
	}
}

@(private)
issue_ready :: proc(rn: ^Runner) -> bool {
	progressed := false
	for {
		boundary(rn)
		if terminal(rn) {
			return progressed
		}
		t, ok := sched_issue(&rn.sched)
		if !ok {
			if terminal(rn) {
				signal_stop(rn)
			}
			return progressed
		}
		progressed = true
		dispatch(rn, t)
		if terminal(rn) {
			return progressed
		}
	}
}

// Observe finished jobs without blocking on the first launched. When several
// are ready, the lower input index goes first.
@(private)
reap :: proc(rn: ^Runner) -> bool {
	any := false
	for {
		best := -1
		for k in 0 ..< len(rn.jobs) {
			j := &rn.jobs[k]
			if j.used && intrinsics.atomic_load_explicit(&j.done, .Acquire) == 1 {
				if best < 0 || j.eff.ticket.item < rn.jobs[best].eff.ticket.item {
					best = k
				}
			}
		}
		if best < 0 {
			return any
		}
		boundary(rn)
		if terminal(rn) {
			return any
		}
		j := &rn.jobs[best]
		if rn.host.join != nil {
			rn.host.join(rn.host.ctx, j)
		}
		j.used = false
		any = true
		_ = settle(rn, Completion{ticket = j.eff.ticket, status = j.status, data = j.out[:j.n], cx_code = j.cx_code, usage = j.usage, has_usage = j.has_usage})
		if terminal(rn) {
			return any
		}
	}
}

@(private)
jobs_in_flight :: proc(rn: ^Runner) -> bool {
	for k in 0 ..< len(rn.jobs) {
		if rn.jobs[k].used {
			return true
		}
	}
	return false
}

@(private)
runner_loop :: proc(rn: ^Runner) {
	for !terminal(rn) {
		boundary(rn)
		if terminal(rn) {
			break
		}
		progressed := issue_ready(rn)
		if terminal(rn) {
			break
		}
		if reap(rn) {
			progressed = true
		}
		if terminal(rn) || progressed {
			continue
		}
		if !jobs_in_flight(rn) {
			// Nothing can ever complete: a scheduler or host defect.
			sched_stop(&rn.sched, .Internal)
			break
		}
		if rn.host.wait != nil {
			rn.host.wait(rn.host.ctx, 2)
		}
	}
}

// Revoked jobs are still physically owned: join every one before release.
// Outstanding usage reservations close Unknown/Discard first.
@(private)
drain :: proc(rn: ^Runner) {
	signal_stop(rn)
	acct_close_open(rn)
	for k in 0 ..< len(rn.jobs) {
		j := &rn.jobs[k]
		if j.used {
			if rn.host.join != nil {
				rn.host.join(rn.host.ctx, j)
			}
			j.used = false
		}
	}
}

// Run an admitted plan to a terminal state. Never retries, never launches
// after the first terminal decision, and joins every worker before returning.
run :: proc(plan: ^Plan, cfg: Run_Config, host: Host, a: mem.Allocator) -> (res: Run_Result) {
	res.a = a
	if plan == nil || !plan.admitted || cfg.run_id == 0 || host.now_ms == nil {
		res.code = .Internal
		return
	}
	if cfg.deadline_ms < 1 || cfg.deadline_ms > MAX_DEADLINE_MS {
		res.code = .Usage
		return
	}
	if cfg.grant != nil && cfg.codex != nil {
		res.code = .Usage
		return
	}
	if cfg.codex != nil {
		if cfg.deadline_ms > 300_000 {
			res.code = .Usage
			return
		}
		// Full authority (static + Darwin filesystem: canonical paths,
		// regular executable, private homes, alias identities) is checked
		// for the whole invocation before any scheduler effect, including
		// agents on untaken routes and literal-only plans (design.md
		// failure order item 1). codexturn.run re-checks per dispatch.
		if codexturn.preflight(cfg.codex^, .Text, codexturn.MAX_RESULT_BYTES_WORKFLOW) != .None {
			res.code = .Denied
			return
		}
	}
	sched, admitted := sched_init(plan, cfg.run_id, cfg.max_steps)
	if !admitted {
		res.code = .Usage
		return
	}
	// Authority is checked for the whole plan before the first effect.
	if plan.agents > 0 && cfg.grant == nil && cfg.codex == nil {
		res.code = .Denied
		return
	}
	if g := cfg.grant; g != nil {
		if !abs_path_ok(g.executable, MAX_PATH_BYTES) ||
		   !abs_path_ok(g.working_dir, MAX_WORKDIR_BYTES) ||
		   !abs_path_ok(g.home, MAX_HOME_BYTES) ||
		   (len(g.model) != 0 && !model_ok(g.model)) {
			res.code = .Usage
			return
		}
	}
	rn, err := new(Runner, a)
	if err != nil {
		res.code = .Out_Of_Memory
		return
	}
	final, ferr := make([]u8, MAX_JOINED_BYTES, a)
	if ferr != nil {
		free(rn, a)
		res.code = .Out_Of_Memory
		return
	}
	rn.plan, rn.sched, rn.host, rn.grant = plan, sched, host, cfg.grant
	rn.codex_profile = cfg.codex
	_ = agentusage.init(&rn.acct, cfg.run_id)
	rn.run_id, rn.budget_ms, rn.final = cfg.run_id, cfg.deadline_ms, final
	rn.start_ms = host.now_ms(host.ctx)

	runner_loop(rn)
	drain(rn)

	res.term = rn.sched.cause
	res.code = term_code(rn.sched.cause)
	res.used = rn.sched.used
	res.acct = rn.acct
	res.acct_max_serial = rn.acct_max
	if rn.fx_has && rn.sched.cause != .Succeeded {
		res.fx_code = map_codex_code(rn.fx_code)
		// Scheduler boundary causes keep their own codes. A None mapping
		// must never overwrite a failed workflow's code to None (exit 0).
		#partial switch rn.sched.cause {
		case .Cancelled, .Timeout, .Step_Limit:
		case:
			if res.fx_code != .None {
				res.code = res.fx_code
			}
		}
	}
	if rn.sched.cause == .Succeeded {
		res.output, res.len = rn.final, rn.final_len
	} else {
		mem.zero_explicit(raw_data(final), len(final))
		delete(final, a)
	}
	mem.zero_explicit(rn, size_of(Runner))
	free(rn, a)
	return
}

// Map a frozen Codex turn code to the workflow CLI code (design item 7).
map_codex_code :: proc "contextless" (c: codexturn.Code) -> Code {
	switch c {
	case .None: return .None
	case .Usage: return .Usage
	case .Denied, .Denied_Worker: return .Denied
	case .Invalid_Prompt: return .Invalid_Prompt
	case .Prompt_Too_Large: return .Prompt_Too_Large
	case .Io: return .Io
	case .Cancelled: return .Cancelled
	case .Timeout: return .Timeout
	case .Protocol: return .Protocol
	case .Ambiguous: return .Ambiguous
	case .Limit: return .Limit
	case .Unverified: return .Unverified
	case .Provider_Error: return .Provider_Error
	case .Cleanup_Failed: return .Cleanup_Failed
	case .Out_Of_Memory: return .Out_Of_Memory
	case .Failed: return .Failed
	case .Internal: return .Internal
	case .Write_Failed: return .Write_Failed
	}
	return .Internal
}
