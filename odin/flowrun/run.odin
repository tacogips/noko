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

import "../flowcore"
import "base:intrinsics"
import "core:mem"
import "../adapter"
import "../agentaccess"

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
	// The node's effective level. Zero is Locked.
	access:  agentaccess.Level,
}

// Trusted caller authority. Never read from workflow data.
Grant_Route :: enum u8 {
	Claude_Code, // zero value: the legacy single-provider grant
	Codex,
	Antigravity,
	// Local protocol routes: durable profile grants (model in Grant.model) or
	// standalone launchers (model in Standalone.model). Appended after Antigravity.
	Pi_Rpc,
	Cursor_Acp,
	Kiro_Acp,
	OpenCode_Acp,
	Muse_Acp,
	// Typed HTTP Turn attempts of run_with_turns. Never a Grant route, because
	// grant_valid rejects it. It only labels a usage snapshot. Consumers of the
	// snapshot route must handle it before they accept a turn run collector.
	Http_Turn,
}

// Operator binding of one explicit node to a standalone route and model for
// this invocation. Zero value means none. For the protocol routes the model
// lives only here and Grant.model stays empty. The directory slot `home` holds
// the scratch root. The node ID must match every agent effect before a worker
// starts.
Standalone :: struct {
	active:  bool,
	node_id: string,
	model:   string,
}

// Profile-mode grants set `route` and `child_per_dispatch`; `home` is then the
// validated stable PRIVATE_ROOT parent and every dispatch uses a fresh
// exclusive child of it. The zero values keep the legacy behavior.
Grant :: struct {
	executable:         string,
	working_dir:        string,
	home:               string,
	model:              string,
	route:              Grant_Route,
	effort_medium:      bool, // Claude Code and Codex only
	child_per_dispatch: bool,
	standalone:         Standalone,
}

Completion :: struct {
	ticket: Ticket,
	status: Status,
	data:   []u8, // borrowed; valid through settlement only
	usage:  Usage_Snapshot,
	recovery: bool,
}

when ODIN_OS == .Darwin {
	Codex_Steer :: adapter.Codex_Steer
} else {
	Codex_Steer :: struct {}
}

// A stable per-dispatch record owned by the Runner. The worker may write
// `out`, `n` and `status` and then publish them with job_complete; nothing else.
Job :: struct {
	owner:  ^Runner,
	grant:  ^Grant, // per-job authority when set (effect pool); nil falls back to Runner.grant
	used:   bool, // coordinator only
	eff:    Effect,
	done:   u32, // atomic: 0 running, 1 published
	status: Status,
	n:      int,
	verified: bool, // durable evidence: set only by job_complete on Ok within bounds
	usage:  Usage_Snapshot, // written by the worker before job_complete, read after join
	watch_usage: Usage_Snapshot,
	watch_epoch: u64, // selected dispatch epoch or zero for legacy calls
	interruption: Watched_Interruption, // worker-owned until join
	nonlaunch: bool, // set only when no child was created; a proven nonlaunch is never a loss
	recovery: bool, // set only by a successful recovery substitution
	out:    [MAX_RESULT_BYTES]u8,
	handle: rawptr, // host owned (thread record)
	command: Command_Worker, // set only by effect_pool_begin_command
	command_failed: bool, // the text is the failure report of a command
	turn:   rawptr, // run owned HTTP turn state (turns_darwin.odin), nil for every other job
	bind:   rawptr, // durable host binding of one turn job (pool owned), nil for the standalone scheduler
	// Monitored jobs only. Zero values keep every legacy path unchanged.
	token:       u64, // atomic: fresh nonzero per begin, zero once the slot is joined
	stop_state:  u32, // atomic Job_Stop
	stop_until:  u64, // drain deadline in host ms, written before stop_state
	start_state: u32, // atomic Start_State
	start_sink:  Start_Sink,
	evidence:    Evidence_Sink, // typed event classes only, set before the worker starts
	steer:       Codex_Steer, // lifetime: the caller keeps its context through physical join
	scalars:     Job_Scalars, // written by the worker before job_complete
	step_timeout_ms: u64, // per-effect cap independent of the stream policy
	turn_ms:     u64, // per-attempt deadline below the run budget, zero means none
}

@(private)
Watched_Interruption :: struct {
	class: adapter.Watch_Interruption,
	token, epoch: u64,
	ticket: Ticket,
	route: Grant_Route,
}

// Checked copy for the watch coordinator. The expected identity must come
// from the live dispatch envelope saved before joining this slot.
joined_watch_interruption :: proc(job: ^Job, token, epoch: u64, ticket: Ticket, route: Grant_Route) -> bool {
	if job == nil || job.used || job.handle != nil || token == 0 || epoch == 0 || route != .Codex ||
	   job_token(job) != 0 || intrinsics.atomic_load_explicit(&job.done, .Acquire) != 1 {
		return false
	}
	want := Watched_Interruption{.Interrupted_No_Tools, token, epoch, ticket, route}
	if job.interruption != want || job.eff.ticket != ticket || job.watch_epoch != epoch ||
	   job.grant == nil || job.grant.route != route || job.status != .Cancelled || job.n != 0 || job.verified {
		return false
	}
	facts := job.scalars
	return facts.valid && facts.reason == .Cancelled && facts.cleanup == .Succeeded && facts.turn_ran &&
	       !facts.turn_completed && !facts.refused && !facts.unknown_outcome && !facts.tools_ran && facts.stop == .Absent
}

// Per-job stop. Draining lets the turn run until stop_until, then the cancel
// poll forces. Forced cancels this one attempt only.
Job_Stop :: enum u32 {None, Draining, Forced}

Stop_Source :: enum u8 {None, Job, Pool}

Stop_Result :: enum u8 {Applied, Stale_Token, Not_Running, Bad_Request}

// Sink for the one Started event of a job. It runs on the worker thread and
// must not block. The ctx is host owned and the token names the begin.
Start_Sink :: struct {
	ctx:  rawptr,
	emit: proc(ctx: rawptr, token: u64),
}

// Closed class of one adapter event. Only the class and the byte count of the
// text cross this boundary, never the text, a usage record or a raw event.
Event_Class :: enum u8 {Other, Output, Snapshot, Warning, Usage}

// Sink for typed evidence of a running job. It runs on the worker thread, must
// not block and never retains a borrowed value. The token names the begin, so a
// stale worker or a retired slot emits nothing.
Evidence_Sink :: struct {
	ctx:  rawptr,
	emit: proc(ctx: rawptr, token: u64, class: Event_Class, text_len: u64),
}

Start_State :: enum u32 {Unarmed, Armed, Fired}

Start_Result :: enum u8 {Emitted, Not_Armed, Stale, Repeated}

// Scalar copy of the adapter outcome, kept by value. No text, usage or
// provider data. Valid is false when no adapter step ran.
Job_Scalars :: struct {
	valid:           bool,
	reason:          Reason_Class,
	cleanup:         Cleanup_Class,
	unknown_outcome: bool,
	turn_ran:        bool,
	turn_completed:  bool, // definitive terminal receipt evidence
	stop:            adapter.Stop_Class, // exact closed stop class
	refused:         bool, // checked clean provider refusal, never truncation
	tools_ran:       bool, // a tool started or may have: effects are unknown
}

// Closed classes of the adapter outcome. They keep flowrun consumers free of
// adapter types. Provider refusal and truncation are the overflow class.
Reason_Class :: enum u8 {Completed, Cancelled, Timed_Out, Provider_Refused, Failed, Other}
Cleanup_Class :: enum u8 {Unnecessary, Unobserved, Succeeded, Failed}

reason_class :: proc(r: adapter.Reason) -> Reason_Class {
	#partial switch r {
	case .None: return .Completed
	case .Cancelled, .Driver_Cancelled: return .Cancelled
	case .Timed_Out: return .Timed_Out
	case .Refused, .Truncated: return .Provider_Refused
	case .Process_Failed, .Transport_Failed, .Driver_Rejected, .Protocol_Failed, .Empty_Response,
	     .Permission_Denied, .Capability_Blocked, .Cleanup_Failed, .Output_Exceeded, .Tool_Stop,
	     .Unverified, .Invalid_Result:
		return .Failed
	}
	return .Other
}

cleanup_class :: proc(c: adapter.Cleanup_State) -> Cleanup_Class {
	#partial switch c {
	case .Unnecessary: return .Unnecessary
	case .Unobserved: return .Unobserved
	case .Succeeded: return .Succeeded
	}
	return .Failed
}

scalars_of :: proc(o: ^adapter.Step_Outcome) -> Job_Scalars {
	if o == nil {
		return {}
	}
	return Job_Scalars {
		valid = true,
		reason = reason_class(o.reason),
		cleanup = cleanup_class(o.cleanup),
		unknown_outcome = o.unknown_outcome,
		turn_ran = o.turn_ran,
		turn_completed = o.turn_completed && o.evidence == adapter.ALL_EVIDENCE && !o.cleanup_failed,
		stop = o.stop,
		refused = clean_refusal(o),
		tools_ran = o.tools_ran,
	}
}

// A clean refusal holds every success evidence bit except Stop_Ok, with the
// reason and the stop class both Refused and no doubt about effects or teardown.
@(private)
clean_refusal :: proc(o: ^adapter.Step_Outcome) -> bool {
	return o.reason == .Refused && o.stop == .Refused && o.turn_ran && o.turn_completed &&
	       o.evidence == adapter.ALL_EVIDENCE - {.Stop_Ok} && !o.cleanup_failed &&
	       (o.cleanup == .Unnecessary || o.cleanup == .Succeeded) && !o.unknown_outcome && !o.tools_ran
}

// Arm or disarm the one-shot Started slot for a fresh begin.
job_reset_monitor :: proc(job: ^Job, token: u64, sink: Start_Sink) {
	intrinsics.atomic_store_explicit(&job.stop_state, u32(Job_Stop.None), .Release)
	job.stop_until = 0
	job.scalars = {}
	job.interruption, job.watch_epoch = {}, 0
	job.start_sink = sink
	job.evidence = {}
	job.steer = {}
	armed := Start_State.Unarmed
	if sink.emit != nil {
		armed = .Armed
	}
	intrinsics.atomic_store_explicit(&job.start_state, u32(armed), .Release)
	intrinsics.atomic_store_explicit(&job.token, token, .Release)
}

// Retire the slot identity after the physical join. Any later callback or
// stop with the old token is stale. The fired flag stays readable.
job_retire_monitor :: proc(job: ^Job) {
	intrinsics.atomic_store_explicit(&job.token, 0, .Release)
}

job_token :: proc(job: ^Job) -> u64 {
	if job == nil {
		return 0
	}
	return intrinsics.atomic_load_explicit(&job.token, .Acquire)
}

job_started :: proc(job: ^Job) -> bool {
	return job != nil && intrinsics.atomic_load_explicit(&job.start_state, .Acquire) == u32(Start_State.Fired)
}

// Worker side. Emits at most once and only for the token the worker began with.
job_start_accept :: proc(job: ^Job, token: u64) -> Start_Result {
	if job == nil || token == 0 || intrinsics.atomic_load_explicit(&job.token, .Acquire) != token {
		return .Stale
	}
	old, ok := intrinsics.atomic_compare_exchange_strong_explicit(
		&job.start_state, u32(Start_State.Armed), u32(Start_State.Fired), .Acq_Rel, .Acquire,
	)
	if !ok {
		if old == u32(Start_State.Fired) {
			return .Repeated
		}
		return .Not_Armed
	}
	job.start_sink.emit(job.start_sink.ctx, token)
	return .Emitted
}

// Coordinator side. Stops this attempt only and never touches the pool flag.
// A zero drain forces at once.
job_request_stop :: proc(job: ^Job, token: u64, now_ms, drain_ms: u64) -> Stop_Result {
	if job == nil || token == 0 || now_ms > max(u64) - drain_ms {
		return .Bad_Request
	}
	if !job.used {
		return .Not_Running
	}
	if intrinsics.atomic_load_explicit(&job.token, .Acquire) != token {
		return .Stale_Token
	}
	if intrinsics.atomic_load_explicit(&job.done, .Acquire) == 1 {
		return .Not_Running
	}
	if drain_ms == 0 {
		intrinsics.atomic_store_explicit(&job.stop_state, u32(Job_Stop.Forced), .Release)
		if job.command.stop != nil {job.command.stop(job.command.ctx)}
		return .Applied
	}
	if intrinsics.atomic_load_explicit(&job.stop_state, .Acquire) == u32(Job_Stop.None) {
		job.stop_until = now_ms + drain_ms
		intrinsics.atomic_store_explicit(&job.stop_state, u32(Job_Stop.Draining), .Release)
	}
	return .Applied
}

// Why a job was told to stop. The permanent pool flag wins over a job stop.
job_stop_source :: proc(job: ^Job) -> Stop_Source {
	if job == nil {
		return .None
	}
	if job.owner != nil && intrinsics.atomic_load_explicit(&job.owner.stop, .Acquire) != 0 {
		return .Pool
	}
	if intrinsics.atomic_load_explicit(&job.stop_state, .Acquire) == u32(Job_Stop.Forced) {
		return .Job
	}
	return .None
}

@(private)
job_forced :: proc(job: ^Job) -> bool {
	switch Job_Stop(intrinsics.atomic_load_explicit(&job.stop_state, .Acquire)) {
	case .None:
		return false
	case .Forced:
		return true
	case .Draining:
		rn := job.owner
		if rn == nil || rn.host.now_ms == nil || rn.host.now_ms(rn.host.ctx) < job.stop_until {
			return false
		}
		intrinsics.atomic_store_explicit(&job.stop_state, u32(Job_Stop.Forced), .Release)
		return true
	}
	return false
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
	// now_ms with whether the read succeeded. May be nil: now_ms never fails then.
	sample:    proc(ctx: rawptr) -> (u64, bool),
	cancelled: proc(ctx: rawptr) -> bool, // external cancellation
}

Run_Config :: struct {
	run_id:      u64, // nonzero, fresh across runs sharing a completion channel
	max_steps:   u32, // 1..256
	deadline_ms: u64, // 1..86_399_000
	grant:       ^Grant, // required when the plan has an agent step
	usage:       ^Usage_Collector, // optional caller owned accepted attempt snapshots
}

Run_Result :: struct {
	code:   Code,
	term:   Term,
	used:   u32,
	output: []u8, // owned, full capacity; valid prefix is `len`
	len:    int,
	a:      mem.Allocator,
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
	collector: ^Usage_Collector,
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
	wset:      ^Window_Set, // borrowed, nil unless run_windows opted in
	win:       Window,
	win_res:   []u8, // owned, one text slot per window operand
	win_len:   [WINDOW_MAX_ITEMS]u32,
	win_limit: bool, // the stop was the escaped join ceiling
	turn:      rawptr, // borrowed prepared HTTP turn state, nil unless run_with_turns
}

// Worker side: copy the outcome into the job and publish it. A result larger
// than the limit of its kind and wave is never published.
job_complete :: proc(job: ^Job, status: Status, data: []u8) {
	st := status
	n := len(data)
	if n > job_result_limit(job) {
		st, n = .Failed, 0
	}
	if n > 0 {
		copy(job.out[:n], data[:n])
	}
	job.n = n
	job.status = st
	job.verified = st == .Ok
	intrinsics.atomic_store_explicit(&job.done, 1, .Release)
}

// Verified adapter evidence: the worker published Ok within bounds. Callers
// must still check text validity before treating bytes as successful text.
job_verified :: proc(job: ^Job) -> bool {
	return job != nil && job.verified && job.status == .Ok && job.n >= 0 && job.n <= job_result_limit(job)
}

// Full caller-authority validation used by every host before any effect.
grant_valid :: proc(g: ^Grant) -> bool {
	if g == nil {
		return false
	}
	if u8(g.route) > u8(Grant_Route.Muse_Acp) || !standalone_fields_valid(g) ||
	   (g.route == .Antigravity && (g.effort_medium || len(g.model) == 0)) ||
	   (g.route != .Claude_Code && !g.child_per_dispatch) ||
	   (g.child_per_dispatch && len(g.model) == 0 && len(g.standalone.model) == 0) {
		return false
	}
	model_good := len(g.model) == 0 || grant_model_ok(g)
	if route, protocol := grant_adapter_route(g.route); protocol {
		// The one typed model rule of the five routes, with no effort. The
		// model sits in exactly one slot: Standalone.model when bound,
		// otherwise Grant.model (standalone_fields_valid rejects both).
		model := g.standalone.model if g.standalone.active else g.model
		model_good = !g.effort_medium && adapter.protocol_model_valid(route, model)
	}
	return abs_path_ok(g.executable, MAX_PATH_BYTES) &&
	       abs_path_ok(g.working_dir, MAX_WORKDIR_BYTES) &&
	       abs_path_ok(g.home, MAX_HOME_BYTES) &&
	       model_good
}

job_stop_requested :: proc(job: ^Job) -> bool {
	return intrinsics.atomic_load_explicit(&job.owner.stop, .Acquire) != 0 || job_forced(job)
}

@(private)
signal_stop :: proc(rn: ^Runner) {
	intrinsics.atomic_store_explicit(&rn.stop, 1, .Release)
	for &job in rn.jobs {
		if job.used && job.command.stop != nil {job.command.stop(job.command.ctx)}
	}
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
			window_halt(rn, Window_Stop.Failed)
			signal_stop(rn) // reach every sibling
		}
		return accepted
	}

	if window_owns(rn, t) {
		return window_settle_worker(rn, c)
	}

	if t.wave != 0 {
		wn := int(rn.sched.wave.n)
		before := rn.sched.joins
		if !sched_settle_success(&rn.sched, t, Route{}) {
			return false
		}
		if kind == .Agent {usage_collect(rn.collector, rn.run_id, t, c.usage, c.recovery)}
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
	if route.kind == .Fanout {
		if row, tagged := window_row(rn, t.step); tagged {
			return window_settle_source(rn, c, row)
		}
	}
	if !sched_settle_success(&rn.sched, t, route) {
		return false
	}
	if kind == .Agent {usage_collect(rn.collector, rn.run_id, t, c.usage, c.recovery)}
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
	} else if window_owns(rn, t) {
		input = window_input(rn, t)
	} else {
		input = plan_item(p, rn.wave_src, t.item)
	}
	#partial switch kind {
	case .Literal:
		_ = settle(rn, Completion{ticket = t, status = .Ok, data = bytes_of(plan_literal(p, t.step))})
	case .Pass:
		_ = settle(rn, Completion{ticket = t, status = .Ok, data = bytes_of(input)})
	case .Fail:
		_ = settle(rn, Completion{ticket = t, status = .Failed})
	case:
		// Admission refuses a command or gated step for every standalone run.
		_ = settle(rn, Completion{ticket = t, status = .Internal})
	case .Agent:
		job := free_job(rn)
		if job == nil {
			_ = sched_settle_fail(&rn.sched, t, .Internal)
			signal_stop(rn)
			return
		}
		job.owner = rn
		job.used = true
		intrinsics.atomic_store_explicit(&job.done, 0, .Relaxed)
		job.n = 0
		job.status = .Internal
		job.usage = {}
		job.recovery = false
		job.turn = rn.turn
		job.command = {}
		job.command_failed = false
		job.eff = Effect {
			ticket  = t,
			kind    = kind,
			step_id = plan_step_id(p, t.step),
			node_id = plan_node_id(p, t.step),
			input   = input,
			access  = plan_step_access(p, t.step),
		}
		if rn.host.start == nil || !rn.host.start(rn.host.ctx, job) {
			// The ticket is consumed and never retried.
			job.used = false
			_ = sched_settle_fail(&rn.sched, t, .Internal)
			window_halt(rn, Window_Stop.Internal)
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
		if rn.win.phase == .Running {
			wt, issued := window_next(rn)
			if !issued {
				if terminal(rn) {
					signal_stop(rn)
				}
				return progressed
			}
			progressed = true
			dispatch(rn, wt)
			if terminal(rn) {
				return progressed
			}
			continue
		}
		if window_short(rn) {
			signal_stop(rn)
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
		_ = settle(rn, Completion{ticket = j.eff.ticket, status = j.status, data = j.out[:j.n], usage = j.usage, recovery = j.recovery})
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
@(private)
drain :: proc(rn: ^Runner) {
	signal_stop(rn)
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
	return run_with(plan, nil, cfg, host, a)
}

@(private)
run_with :: proc(plan: ^Plan, set: ^Window_Set, cfg: Run_Config, host: Host, a: mem.Allocator, turn: rawptr = nil) -> (res: Run_Result) {
	res.a = a
	if plan == nil || !plan.admitted || cfg.run_id == 0 || host.now_ms == nil {
		res.code = .Internal
		return
	}
	if cfg.deadline_ms < 1 || cfg.deadline_ms > MAX_DEADLINE_MS {
		res.code = .Usage
		return
	}
	// A typed response outlives this process. Only the durable operator host
	// may run it, so refuse before anything is scheduled.
	for i in 0 ..< min(int(plan.n_steps), len(plan.steps)) {
		if plan.steps[i].has_q {
			res.code = .Invalid_Plan
			return
		}
	}
	sched, admitted := sched_init(plan, cfg.run_id, cfg.max_steps)
	if !admitted {
		res.code = .Usage
		return
	}
	// Authority is checked for the whole plan before the first effect.
	if plan.agents > 0 && cfg.grant == nil && turn == nil {
		res.code = .Denied
		return
	}
	if g := cfg.grant; g != nil {
		if !abs_path_ok(g.executable, MAX_PATH_BYTES) ||
		   !abs_path_ok(g.working_dir, MAX_WORKDIR_BYTES) ||
		   !abs_path_ok(g.home, MAX_HOME_BYTES) ||
		   (len(g.model) != 0 && !grant_model_ok(g)) {
			res.code = .Usage
			return
		}
	}
	if set != nil && !flowcore.window_set_valid(plan, set) {
		res.code = .Internal
		return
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
	if set != nil && !window_reserve(rn, set, a) {
		mem.zero_explicit(raw_data(final), len(final))
		delete(final, a)
		mem.zero_explicit(rn, size_of(Runner))
		free(rn, a)
		res.code = .Out_Of_Memory
		return
	}
	rn.plan, rn.sched, rn.host, rn.grant = plan, sched, host, cfg.grant
	rn.turn = turn
	rn.run_id, rn.budget_ms, rn.final = cfg.run_id, cfg.deadline_ms, final
	if cfg.usage != nil {
		cfg.usage^ = {}
		rn.collector = cfg.usage
	}
	rn.start_ms = host.now_ms(host.ctx)

	runner_loop(rn)
	drain(rn)

	res.term = rn.sched.cause
	res.code = term_code(rn.sched.cause)
	if rn.win_limit && res.term == .Failed {
		res.code = .Limit
	}
	res.used = rn.sched.used
	if rn.sched.cause == .Succeeded {
		res.output, res.len = rn.final, rn.final_len
	} else {
		mem.zero_explicit(raw_data(final), len(final))
		delete(final, a)
	}
	window_free(rn, a)
	mem.zero_explicit(rn, size_of(Runner))
	free(rn, a)
	return
}
