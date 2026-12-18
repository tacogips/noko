#+build darwin
package codexturn

// Darwin host: filesystem preflight, cancellation monitor, and the single
// synchronous worker.execute call (design.md items 1-6). No driver parameter
// exists: worker.execute's closed switch selects the pinned Codex driver.

import "base:intrinsics"
import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:thread"
import "core:time"
import "core:unicode/utf8"
import policy "../agentpolicy"
import worker "../agentpolicy/worker"
import agent "../../vendor/miko/agent"

foreign import libc "system:c"

@(private) S_IFMT :: 0o170000
@(private) S_IFREG :: 0o100000
@(private) S_IFDIR :: 0o040000
@(private) F_OK :: 0
@(private) X_OK :: 1
@(private) W_OK :: 2
@(private) STAT_BYTES :: 144

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "__error")
	c_errno :: proc() -> ^c.int ---
	@(private, link_name = "stat")
	c_stat :: proc(path: cstring, buf: rawptr) -> c.int ---
	@(private, link_name = "access")
	c_access :: proc(path: cstring, mode: c.int) -> c.int ---
	@(private, link_name = "realpath")
	c_realpath :: proc(path: cstring, buf: rawptr) -> cstring ---
}

@(private)
Stat_Info :: struct {
	dev:  u32,
	ino:  u64,
	mode: u16,
}

@(private)
stat_info :: proc(path: string, buf: []u8, info: ^Stat_Info) -> bool {
	if len(path) >= len(buf) {
		return false
	}
	copy(buf, path)
	buf[len(path)] = 0
	st: [STAT_BYTES]u8
	if c_stat(cstring(raw_data(buf)), raw_data(st[:])) != 0 {
		return false
	}
	// Darwin: st_dev u32 @0, st_mode u16 @4, st_ino u64 @8 (little endian).
	info.dev = u32(st[0]) | u32(st[1]) << 8 | u32(st[2]) << 16 | u32(st[3]) << 24
	info.mode = u16(st[4]) | u16(st[5]) << 8
	ino: u64
	for i in 0 ..< 8 {
		ino |= u64(st[8 + i]) << (8 * uint(i))
	}
	info.ino = ino
	return true
}

@(private)
canonical_ok :: proc(path: string, buf: []u8) -> bool {
	if len(path) >= len(buf) {
		return false
	}
	copy(buf, path)
	buf[len(path)] = 0
	resolved: [1024]u8
	if c_realpath(cstring(raw_data(buf)), raw_data(resolved[:])) == nil {
		return false
	}
	n := 0
	for n < len(resolved) && resolved[n] != 0 {
		n += 1
	}
	return string(resolved[:n]) == path
}

@(private)
access_ok :: proc(path: string, buf: []u8, mode: c.int) -> bool {
	if len(path) >= len(buf) {
		return false
	}
	copy(buf, path)
	buf[len(path)] = 0
	return c_access(cstring(raw_data(buf)), mode) == 0
}

// preflight: static checks plus bounded Darwin filesystem checks. Issues no
// grant and creates no child. Denial here means zero worker entries.
preflight :: proc(p: Profile, mode: policy.Output_Mode, result_cap: u64) -> Code {
	if c := preflight_static(p, mode, result_cap); c != .None {
		return c
	}
	buf: [1024]u8
	exe_info, cwd_info, home_info, chome_info: Stat_Info
	if !stat_info(p.executable, buf[:], &exe_info) || exe_info.mode & S_IFMT != S_IFREG {
		return .Denied
	}
	if !access_ok(p.executable, buf[:], X_OK) || !canonical_ok(p.executable, buf[:]) {
		return .Denied
	}
	if !stat_info(p.cwd, buf[:], &cwd_info) || cwd_info.mode & S_IFMT != S_IFDIR {
		return .Denied
	}
	if !access_ok(p.cwd, buf[:], X_OK) || !canonical_ok(p.cwd, buf[:]) {
		return .Denied
	}
	if !stat_info(p.home, buf[:], &home_info) || home_info.mode & S_IFMT != S_IFDIR {
		return .Denied
	}
	if !access_ok(p.home, buf[:], X_OK | W_OK) || !canonical_ok(p.home, buf[:]) {
		return .Denied
	}
	if !stat_info(p.codex_home, buf[:], &chome_info) || chome_info.mode & S_IFMT != S_IFDIR {
		return .Denied
	}
	if !access_ok(p.codex_home, buf[:], X_OK | W_OK) || !canonical_ok(p.codex_home, buf[:]) {
		return .Denied
	}
	// Distinct directory identities (aliases rejected) and disjoint homes.
	if home_info.dev == chome_info.dev && home_info.ino == chome_info.ino {
		return .Denied
	}
	if (home_info.dev == cwd_info.dev && home_info.ino == cwd_info.ino) ||
	   (chome_info.dev == cwd_info.dev && chome_info.ino == cwd_info.ino) {
		return .Denied
	}
	return .None
}

// --- cancellation monitor ---------------------------------------------------

@(private)
Call :: struct {
	control:   ^policy.Control,
	hooks:     Hooks,
	done:      u32, // atomic
	ready:     u32, // atomic
	timed_out: u32, // atomic: outer deadline latched by monitor
	start_ms:  u64,
	budget_ms: u64,
	has_clock: bool,
}

@(private)
clock_expired :: proc(start_ms, budget_ms, now_ms: u64) -> bool {
	return now_ms < start_ms || now_ms - start_ms >= budget_ms
}

@(private)
monitor_main :: proc(t: ^thread.Thread) {
	call := (^Call)(t.data)
	intrinsics.atomic_store_explicit(&call.ready, 1, .Release)
	for intrinsics.atomic_load_explicit(&call.done, .Acquire) == 0 {
		if call.hooks.revoked != nil && call.hooks.revoked(call.hooks.ctx) {
			policy.control_revoke(call.control)
		} else if call.hooks.cancelled != nil && call.hooks.cancelled(call.hooks.ctx) {
			policy.control_cancel(call.control)
		} else if call.has_clock && call.hooks.now_ms != nil &&
		   clock_expired(call.start_ms, call.budget_ms, call.hooks.now_ms(call.hooks.ctx)) {
			// Latch outer timeout separately before requesting cancellation.
			intrinsics.atomic_store_explicit(&call.timed_out, 1, .Release)
			policy.control_cancel(call.control)
		}
		time.sleep(5 * time.Millisecond)
	}
}

@(private)
Sink_Ctx :: struct {
	state:     ^State,
	hooks:     Hooks,
	start_ms:  u64,
	budget_ms: u64,
	has_clock: bool,
}

@(private)
sink_emit :: proc(ctx: rawptr, record: worker.Progress) -> bool {
	sc := (^Sink_Ctx)(ctx)
	// Sample outer stop at progress (Revoked > Cancelled > Timeout).
	if stop := sample_stop(sc.hooks, sc.start_ms, sc.budget_ms, sc.has_clock); stop != .None {
		_ = state_stop(sc.state, record.ticket, stop)
		return false
	}
	if !state_observe(sc.state, record.ticket, record.ordinal, record.kind, record.bytes, true) {
		return false
	}
	if sc.hooks.sink != nil {
		fwd := worker_progress{record.ticket, record.ordinal, record.kind, record.bytes}
		if !sc.hooks.sink(sc.hooks.sink_ctx, fwd) {
			_ = state_observe(sc.state, record.ticket, sc.state.events + 1, record.kind, 0, false)
			return false
		}
	}
	return true
}

// sample_stop: Revoked > Cancelled > Timeout (Lean sampleStopPriority).
// Timeout uses guarded subtraction: regression or elapsed >= budget expires.
// With no clock reader, timeout is never sampled here (monitor/worker
// deadlines still apply inside worker.execute).
@(private)
sample_stop :: proc(hooks: Hooks, start_ms, budget_ms: u64, has_clock: bool) -> policy.Stop_Cause {
	if hooks.revoked != nil && hooks.revoked(hooks.ctx) {
		return .Revoked
	}
	if hooks.cancelled != nil && hooks.cancelled(hooks.ctx) {
		return .Cancelled
	}
	if has_clock && hooks.now_ms != nil && clock_expired(start_ms, budget_ms, hooks.now_ms(hooks.ctx)) {
		return .Timeout
	}
	return .None
}

@(private)
remaining_at :: proc(hooks: Hooks, start_ms, budget_ms: u64, has_clock: bool) -> (u64, bool) {
	if has_clock && hooks.now_ms != nil {
		now := hooks.now_ms(hooks.ctx)
		if clock_expired(start_ms, budget_ms, now) {
			return 0, false
		}
		return budget_ms - (now - start_ms), true
	}
	return budget_ms, budget_ms > 0
}

// run: at most one worker entry, one child, one terminal decision. Admission
// is repeated for typed callers; every return path after begin seals exactly
// one terminal (finish, enter-seal, or seal). Pre-begin failures (allocation
// of the assembly buffer) return their code directly with zero entries.
run :: proc(p: Profile, input: Input, hooks: Hooks, a: mem.Allocator) -> (res: Result) {
	res.a = a
	res.ticket = input.ticket
	st := state_init(input.ticket)
	// Outer budget starts at entry; preflight/monitor time is deducted
	// below via Hooks.now_ms sampling (all production callers supply it).
	has_clock := hooks.now_ms != nil
	start_ms: u64
	if has_clock {
		start_ms = hooks.now_ms(hooks.ctx)
	}

	// Assembly buffer first (checked): allocation failure is pre-begin.
	assembly, aerr := make([]u8, MAX_PROMPT_BYTES, a)
	if aerr != nil {
		res.code = .Out_Of_Memory
		return
	}
	defer {
		mem.zero_explicit(raw_data(assembly), len(assembly))
		delete(assembly, a)
	}

	pre := preflight(p, input.mode, input.result_cap)
	if pre != .None {
		_ = state_begin(&st, input.ticket, false, pre)
		res.code = st.code
		return
	}
	if input.remaining_ms == 0 || input.remaining_ms > MAX_DEADLINE_MS {
		_ = state_begin(&st, input.ticket, false, .Timeout)
		res.code = st.code
		return
	}
	if _, ok := remaining_at(hooks, start_ms, input.remaining_ms, has_clock); !ok {
		_ = state_begin(&st, input.ticket, false, .Timeout)
		res.code = st.code
		return
	}
	prompt_text, acode := assemble(input.prompt, input.prior_serial, input.has_prior, assembly)
	if acode != .None {
		_ = state_begin(&st, input.ticket, false, acode)
		res.code = st.code
		return
	}
	_ = state_begin(&st, input.ticket, true, .None)
	if stop := sample_stop(hooks, start_ms, input.remaining_ms, has_clock); stop != .None {
		_ = state_stop(&st, input.ticket, stop)
		res.code = st.code
		return
	}

	control := policy.Control{ticket = input.ticket}

	// Monitor before entry; creation failure prevents launch. The monitor
	// samples the same outer budget and latches timeout independently.
	// Started before resolve/grant so its startup time is deducted below
	// from the worker deadline before the route is issued (changing
	// limits after grant_issue would make the worker re-resolve Stale).
	call := Call{control = &control, hooks = hooks, start_ms = start_ms, budget_ms = input.remaining_ms, has_clock = has_clock}
	th := thread.create(monitor_main)
	if th == nil {
		_ = state_seal(&st, input.ticket, .Internal)
		res.code = st.code
		return
	}
	th.data = &call
	thread.start(th)
	ready := false
	for _ in 0 ..< 1000 {
		if intrinsics.atomic_load_explicit(&call.ready, .Acquire) != 0 {
			ready = true
			break
		}
		time.sleep(1 * time.Millisecond)
	}
	if !ready {
		intrinsics.atomic_store_explicit(&call.done, 1, .Release)
		thread.join(th)
		thread.destroy(th)
		_ = state_seal(&st, input.ticket, .Internal)
		res.code = st.code
		return
	}
	defer {
		intrinsics.atomic_store_explicit(&call.done, 1, .Release)
		thread.join(th)
		thread.destroy(th)
	}

	// Deduct preflight/resolve/monitor-startup time from the worker budget
	// BEFORE issuing the route, so limits match the granted route exactly.
	remaining_now, rem_ok := remaining_at(hooks, start_ms, input.remaining_ms, has_clock)
	if !rem_ok {
		_ = state_stop(&st, input.ticket, .Timeout)
		res.code = st.code
		return
	}

	limits := policy.Limits{
		deadline_ms  = remaining_now,
		stream_bytes = MAX_STREAM_BYTES,
		result_bytes = input.result_cap,
		events       = MAX_EVENTS,
	}
	ceilings := policy.Limits{
		deadline_ms  = input.remaining_ms,
		stream_bytes = MAX_STREAM_BYTES,
		result_bytes = input.result_cap,
		events       = MAX_EVENTS,
	}
	mk_request :: proc(t: policy.Ticket, prompt, model: string, mode: policy.Output_Mode) -> policy.Request {
		return policy.Request{
			attempt     = t.attempt,
			vendor      = "codex",
			model       = model,
			prompt      = prompt,
			workspace_id = 1,
			operation   = .Turn,
			output      = mode,
			decision    = .Unspecified,
			tools       = .NoTools,
			permission  = .Deny_All,
			features    = 0,
		}
	}
	actual := mk_request(input.ticket, prompt_text, p.model, input.mode)
	placeholder := mk_request(input.ticket, "x", p.model, input.mode)
	launcher_obj := policy.Launcher{
		id = 1, revision = 1, vendor = "codex", model = p.model,
		executable = p.executable, restricted_profile = true,
		operations = {.Turn}, outputs = {input.mode}, ceilings = ceilings,
	}
	workspace_obj := policy.Workspace{
		id = 1, revision = 1, launcher_id = 1,
		cwd = p.cwd, home = p.home, codex_home = p.codex_home,
		isolated = true, allow_launch = true, allow_read = true,
		operations = {.Turn}, outputs = {input.mode}, ceilings = ceilings,
	}
	mk_policy :: proc(req: policy.Request, p: Profile, mode: policy.Output_Mode, ceilings: policy.Limits) -> policy.Policy {
		return policy.Policy{
			consent = true, revision = 1, request = req,
			launcher_id = 1, launcher_revision = 1, workspace_revision = 1,
			executable = p.executable, cwd = p.cwd, home = p.home, codex_home = p.codex_home,
			operations = {.Turn}, outputs = {mode}, ceilings = ceilings,
		}
	}
	// Static validation only with a placeholder; discard that route.
	if _, why := policy.resolve(placeholder, mk_policy(placeholder, p, input.mode, ceilings), launcher_obj, workspace_obj, limits); why != .None {
		_ = state_seal(&st, input.ticket, .Denied)
		res.code = st.code
		return
	}
	route, why := policy.resolve(actual, mk_policy(actual, p, input.mode, ceilings), launcher_obj, workspace_obj, limits)
	if why != .None {
		_ = state_seal(&st, input.ticket, .Denied)
		res.code = st.code
		return
	}
	grant: policy.Grant
	if policy.grant_issue(&grant, route, input.ticket.serial) != .Ok {
		_ = state_seal(&st, input.ticket, .Internal)
		res.code = st.code
		return
	}
	ps := sample_stop(hooks, start_ms, input.remaining_ms, has_clock)
	if !state_enter(&st, input.ticket, ps) {
		// Pending stop sealed Done inside enter; any other refusal is a
		// setup fault sealed here. Exactly one terminal either way.
		if st.phase == .Ready {
			_ = state_seal(&st, input.ticket, .Internal)
		}
		res.code = st.code
		return
	}

	sc := Sink_Ctx{state = &st, hooks = hooks, start_ms = start_ms, budget_ms = input.remaining_ms, has_clock = has_clock}
	outcome := worker.execute(actual, mk_policy(actual, p, input.mode, ceilings), launcher_obj, workspace_obj, limits, &grant, &control, worker.Progress_Sink{ctx = &sc, emit = sink_emit}, a)
	defer worker.release(&outcome, a)

	// Post-return stop sample (final_stop): Stopping cannot publish.
	final_stop := sample_stop(hooks, start_ms, input.remaining_ms, has_clock)
	if final_stop == .None && intrinsics.atomic_load_explicit(&call.timed_out, .Acquire) != 0 {
		final_stop = .Timeout
	}

	lc := outcome.receipt.lifecycle
	usage_present := card(outcome.receipt.usage.present) > 0
	// Receipt identity: worker ticket, lifecycle ticket, and validity.
	receipt_matches := outcome.admission == .Ok &&
		outcome.receipt.ticket == input.ticket && lc.ticket == input.ticket &&
		ticket_valid(outcome.receipt.ticket) && ticket_valid(lc.ticket)
	// Output shape + text re-verification (design item 5) before finish.
	output_shape_ok := false
	text_recheck := false
	if input.mode == .Approved {
		output_shape_ok = outcome.approved_present && len(outcome.text) == 0
		text_recheck = len(outcome.text) == 0
	} else {
		text_recheck = !outcome.approved_present &&
			len(outcome.text) >= 1 && u64(len(outcome.text)) <= input.result_cap &&
			utf8.valid_string(outcome.text) && !strings.contains(outcome.text, "\x00") &&
			len(strings.trim_space(outcome.text)) > 0
		output_shape_ok = text_recheck
	}
	facts := Finish_Facts{
		returned        = true,
		receipt_present = outcome.admission == .Ok,
		receipt_matches = receipt_matches,
		admission_ok    = outcome.admission == .Ok,
		vendor_codex    = outcome.receipt.vendor == .Codex,
		spent           = grant.state == .Spent,
		done_lifecycle  = lc.phase == .Done,
		charged         = lc.charged,
		attempts        = outcome.receipt.attempts,
		cause           = lc.cause,
		primary         = lc.primary,
		close           = lc.close,
		cleanup_ok      = !lc.cleanup_failed && lc.close == .None,
		verdict_ok      = lc.verdict == .Ok,
		verdict         = lc.verdict,
		published       = lc.published,
		end_turn        = outcome.receipt.stop_class == .End_Turn,
		stop_class      = outcome.receipt.stop_class,
		final_stop      = final_stop,
		output_valid    = outcome.receipt.output_valid && text_recheck,
		output_shape_ok = output_shape_ok,
		usage_valid     = outcome.receipt.usage_valid,
		usage_present   = usage_present,
		usage_committed = lc.usage_committed,
		unknown_outcome = outcome.receipt.unknown_outcome,
		unresolved      = lc.unresolved,
		out_of_memory   = lc.verdict == .Out_Of_Memory,
	}
	_ = state_finish(&st, input.ticket, facts)
	res.code = st.code
	res.receipt = Receipt_Facts{
		present         = facts.receipt_present,
		admission_ok    = facts.admission_ok,
		vendor_codex    = facts.vendor_codex,
		charged         = lc.charged,
		attempts        = outcome.receipt.attempts,
		primary         = lc.primary,
		close           = lc.close,
		cause           = lc.cause,
		verdict_ok      = facts.verdict_ok,
		cleanup_ok      = facts.cleanup_ok,
		unknown_outcome = outcome.receipt.unknown_outcome,
		// Conservative unresolved (design item 6 / Lean finish): a charged
		// dispatch rejected here is unresolved even if worker said false.
		unresolved      = lc.charged && (res.code != .None || outcome.receipt.unknown_outcome || !facts.receipt_matches || lc.unresolved),
		stop_end_turn   = facts.end_turn,
		published       = lc.published,
		usage_committed = lc.usage_committed,
		events          = lc.events,
		bytes           = lc.bytes,
	}
	if res.code == .None {
		res.usage = outcome.receipt.usage
		res.usage_present = usage_present
		if input.mode == .Approved {
			res.approved = outcome.approved
			res.approved_present = outcome.approved_present
		} else {
			// Transfer ownership of the already-allocated worker text
			// (allocated from `a`): no post-finish allocation can fail
			// and corrupt the sealed result. Clear outcome.text so the
			// deferred worker.release does not free it.
			res.text = outcome.text
			outcome.text = ""
		}
	}
	return
}

// format_usage renders the one bounded --usage line (design.md). Missing
// fields print "?"; the pinned driver emits no price, so cost_usd is "?"
// unless a normalized sample actually carries it.
format_usage :: proc(buf: []u8, serial: u64, u: agent.Usage) -> string {
	field :: proc(buf: []u8, present: bool, v: u64) -> string {
		if !present {
			return "?"
		}
		return fmt.bprintf(buf, "%d", v)
	}
	// Each field needs its own scratch slice of buf via sequential offsets:
	// format into fixed slots then join. Simpler: build with bprintf %v style
	// using helper strings carved from separate regions.
	_ = field
	ib: [24]u8
	ob: [24]u8
	cb: [24]u8
	tb: [24]u8
	rb: [24]u8
	wb: [24]u8
	kb: [40]u8
	fu :: proc(dst: []u8, present: bool, v: u64) -> string {
		if !present {
			return "?"
		}
		return fmt.bprintf(dst, "%d", v)
	}
	input_s := fu(ib[:], .Input in u.present, u.input_tokens)
	output_s := fu(ob[:], .Output in u.present, u.output_tokens)
	cached_s := fu(cb[:], .Cached_Input in u.present, u.cached_input_tokens)
	total_s := fu(tb[:], .Total in u.present, u.total_tokens)
	reason_s := fu(rb[:], .Reasoning_Output in u.present, u.reasoning_output_tokens)
	window_s := fu(wb[:], .Context_Window in u.present, u.context_window)
	cost_s := "?"
	if .Cost_USD in u.present {
		cost_s = fmt.bprintf(kb[:], "%v", u.cost_usd)
	}
	return fmt.bprintf(buf,
		"noko: codex usage serial=%d input=%s output=%s cached=%s total=%s reasoning=%s window=%s cost_usd=%s\n",
		serial, input_s, output_s, cached_s, total_s, reason_s, window_s, cost_s)
}
