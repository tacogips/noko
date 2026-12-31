package adapter

// Effect shell (design.md section 7). The only place that calls the driver, the
// sink, the cancel poll, the clock and agent.run_turn. Every decision it acts on
// is the return value of a machine procedure.
//
// One Run lives on the stack of run_step. It is lent to Miko as the handle of a
// wrapper driver. The adapter never calls an allocator: Miko allocates from `a`.

import "core:mem"
import "core:time"
import "core:strings"
import "core:unicode/utf8"
import agent "../../vendor/miko/agent"

// The pinned Miko client deadline code. ACP and Pi RPC use the same value.
CURSOR_TIMEOUT_CODE :: i64(-1001)
WARNING_TEXT :: "agent warning"
DENIED_TEXT :: "permission request denied"

// What the shell keeps of one driver error. The message is never retained.
@(private)
Diag :: struct {
	kind:      agent.Error_Kind,
	code:      i64,
	unknown:   bool,
	retryable: bool,
}

// A copied observation, separate from the success-only outcome evidence.
Watch_Interruption :: enum u8 {Unavailable, Interrupted_No_Tools}

@(private)
Interruption_Hook :: struct {
	driver: agent.Driver,
	observe: proc(rawptr) -> Watch_Interruption,
}

@(private)
interruption_driver_matches :: proc(hook: Interruption_Hook, driver: agent.Driver) -> bool {
	return hook.observe != nil && hook.driver.open != nil && hook.driver.prompt != nil &&
	       hook.driver.close != nil && hook.driver.open == driver.open && hook.driver.prompt == driver.prompt &&
	       hook.driver.close == driver.close && hook.driver.ctx == driver.ctx
}

@(private)
Run :: struct {
	m:            Machine,
	inner:        agent.Driver,
	route:        Route,
	entry:        Entry,
	stop_deferred: bool,
	inner_handle: rawptr,
	inner_open_ran: bool,
	inner_close_ran: bool,
	normal_close: bool,
	interruption_hook: Interruption_Hook,
	interruption_armed: bool,
	interruption: Watch_Interruption,
	core_sink:    agent.Event_Sink, // Miko's sink, valid during the wrapped prompt
	host_sink:    agent.Event_Sink,
	host_cancel:  agent.Cancel,
	clock:        Clock,
	origin:       time.Tick,
	deadline_ms:  u64,
	open_diag:    Diag,
	prompt_diag:  Diag,
	prompt_stop:  Stop_Class,
	close_diag:   Diag,
	on_start:     Start_Sink,
	start_fired:  bool,
	access:       agent.Access_Level,
	tools_started: u32, // Miko's count, from a prompt that succeeded
}

// agent.run_turn, or a stand-in in tests.
@(private)
Core_Proc :: #type proc(
	driver: agent.Driver,
	config: agent.Session_Config,
	input: agent.Turn_Input,
	sink: agent.Event_Sink,
	cancel: agent.Cancel,
	a: mem.Allocator,
) -> agent.Outcome

@(private)
diag_of :: proc(e: agent.Agent_Error) -> Diag {
	return Diag{kind = e.kind, code = e.code, unknown = e.unknown_outcome, retryable = e.retryable}
}

// The error handed back to Miko carries no message, so nothing from the driver
// is copied into the outcome.
@(private)
plain_error :: proc(e: agent.Agent_Error) -> agent.Agent_Error {
	return agent.Agent_Error{kind = e.kind, code = e.code, unknown_outcome = e.unknown_outcome, retryable = e.retryable}
}

@(private)
read_clock :: proc(r: ^Run) -> u64 {
	if r.clock.now_ms != nil {
		return r.clock.now_ms(r.clock.ctx)
	}
	return u64(time.duration_milliseconds(time.tick_since(r.origin)))
}

// --- wrapper driver ----------------------------------------------------------------

@(private = "file")
wrap_open :: proc(
	ctx: rawptr,
	config: agent.Session_Config,
	cancel: agent.Cancel,
	scratch: mem.Allocator,
) -> (
	handle: rawptr,
	err: agent.Agent_Error,
) {
	r := (^Run)(ctx)
	if !machine_open_start(&r.m) {
		return nil, agent.Agent_Error{kind = .Internal}
	}
	if r.route == .Codex && wrap_cancel(ctx) {
        machine_open_done(&r.m, .Cancelled)
        return nil, agent.Agent_Error{kind = .Cancelled}
    }
	r.inner_open_ran = true
	inner_handle, inner_err := r.inner.open(r.inner.ctx, config, cancel, scratch)
	if inner_err.kind == .None && inner_handle == nil {
		// A success without a handle cannot be closed or prompted.
		inner_err = agent.Agent_Error{kind = .Protocol}
	}
	if r.route == .Codex && inner_err.kind != .None { r.stop_deferred = true }
	r.open_diag = diag_of(inner_err)
	machine_open_done(&r.m, inner_err.kind)
	if inner_err.kind != .None {
		return nil, plain_error(inner_err)
	}
	r.inner_handle = inner_handle
	r.interruption_armed = interruption_driver_matches(r.interruption_hook, r.inner)
	return rawptr(r), {}
}

@(private = "file")
wrap_prompt :: proc(
	handle: rawptr,
	input: agent.Turn_Input,
	attempt: u32,
	sink: agent.Event_Sink,
	cancel: agent.Cancel,
	scratch: mem.Allocator,
) -> (
	result: agent.Turn_Result,
	err: agent.Agent_Error,
) {
	r := (^Run)(handle)
	if !machine_prompt_start(&r.m) {
		return {}, agent.Agent_Error{kind = .Internal}
	}
	r.core_sink = sink
	inner_sink := agent.Event_Sink{ctx = r, emit = wrap_inner_emit, protect = wrap_inner_protect}
	inner_result, inner_err := r.inner.prompt(r.inner_handle, input, attempt, inner_sink, cancel, scratch)
	if r.interruption_armed && attempt == 1 && inner_err.kind == .Cancelled &&
	   !inner_err.unknown_outcome && !inner_err.retryable {
		r.interruption = r.interruption_hook.observe(r.inner_handle)
	}
	// A prompt that succeeded is never failed by a deadline that passed later.
	expired := false
	if inner_err.kind != .None && !machine_stopping(&r.m) {
		expired = deadline_expired(r.deadline_ms, read_clock(r))
	}
	// An owned client can exhaust its budget before the adapter clock sample.
	if local_expiry(r.entry, r.route, inner_err.kind, inner_err.code) {
		expired = true
	}
	if r.route == .Codex { r.stop_deferred = true }
	r.prompt_diag = diag_of(inner_err)
	if inner_err.kind == .None { r.prompt_stop = classify_stop(inner_result.stop_reason) }
	machine_prompt_done(&r.m, inner_err.kind, expired)
	if inner_err.kind != .None {
		return {}, plain_error(inner_err)
	}
	r.tools_started = inner_result.tools.started
	return inner_result, {}
}

@(private = "file")
inner_close :: proc(r: ^Run, scratch: mem.Allocator) -> agent.Agent_Error {
	r.inner_close_ran = true
	e := r.inner.close(r.inner_handle, scratch)
	r.inner_handle = nil
	when #config(NOKO_USAGE_CLOSE_FAULT, false) {
		if e.kind == .None {
			e = agent.Agent_Error{kind = .CloseTimeout, code = 9}
		}
	}
	r.close_diag = diag_of(e)
	machine_close_done(&r.m, e.kind)
	return plain_error(e)
}

@(private = "file")
wrap_close :: proc(handle: rawptr, scratch: mem.Allocator) -> agent.Agent_Error {
	r := (^Run)(handle)
	if !machine_close_start(&r.m) {
		return agent.Agent_Error{kind = .Internal}
	}
	r.normal_close = true
	return inner_close(r, scratch)
}

// --- wrapper sinks and cancel ----------------------------------------------------------

// Between the inner driver and Miko's core. A refused event is not forwarded.
@(private = "file")
wrap_inner_emit :: proc(ctx: rawptr, event: agent.Event) -> bool {
	r := (^Run)(ctx)
	// At a tool level Miko keeps the turn alive after a denial, so the machine
	// charges it as a warning. The original event is still forwarded.
	kind := event.kind
	if kind == .PermissionDenied && r.access != .Locked {
		kind = .Warning
	}
	if !machine_event(&r.m, kind, u64(len(event.text))) {
		return false
	}
	if !r.start_fired {
		r.start_fired = true
		if r.on_start.started != nil {
			r.on_start.started(r.on_start.ctx)
		}
	}
	if r.core_sink.emit == nil {
		return true
	}
	return r.core_sink.emit(r.core_sink.ctx, event)
}

// Forwards a private value to Miko's core unchanged so that it is redacted
// from every later event and from the result.
@(private = "file")
wrap_inner_protect :: proc(ctx: rawptr, value: string) -> bool {
	r := (^Run)(ctx)
	if r.core_sink.protect == nil {
		return true
	}
	return r.core_sink.protect(r.core_sink.ctx, value)
}

// Between Miko's core and the caller's sink. Free text from the driver is
// replaced by a fixed literal.
@(private = "file")
wrap_host_emit :: proc(ctx: rawptr, event: agent.Event) -> bool {
	r := (^Run)(ctx)
	out := event
	#partial switch out.kind {
	case .Warning:
		out.text = WARNING_TEXT
	case .PermissionDenied:
		out.text = DENIED_TEXT
	}
	accepted := true
	if r.host_sink.emit != nil {
		accepted = r.host_sink.emit(r.host_sink.ctx, out)
	}
	machine_delivered(&r.m, accepted)
	return accepted
}

// Polled by Miko and, through it, by the inner driver. True once any cause is
// recorded. The clock is read only while the deadline is live.
@(private = "file")
wrap_cancel :: proc(ctx: rawptr) -> bool {
	r := (^Run)(ctx)
	if machine_stopping(&r.m) {
		return true
	}
	if r.route == .Codex && r.stop_deferred { return false }
	if r.host_cancel.requested != nil && r.host_cancel.requested(r.host_cancel.ctx) {
		machine_cancel(&r.m, .Host_Cancel)
		return true
	}
	if machine_deadline_live(&r.m) {
		machine_clock(&r.m, deadline_expired(r.deadline_ms, read_clock(r)))
	}
	return machine_stopping(&r.m)
}

// Cleanup does not depend on Miko being correct. Scratch memory for the inner
// close comes from the stack, so the adapter still allocates nothing.
@(private = "file")
leak_close :: proc(r: ^Run) {
	machine_leak(&r.m)
	buf: [4096]byte
	arena: mem.Arena
	mem.arena_init(&arena, buf[:])
	scratch := mem.arena_allocator(&arena)
	if machine_close_start(&r.m) {
		inner_close(r, scratch)
		return
	}
	if r.inner_handle != nil {
		r.inner_close_ran = true
		e := r.inner.close(r.inner_handle, scratch)
		r.inner_handle = nil
		r.close_diag = diag_of(e)
	}
}

// --- entry points -----------------------------------------------------------------

// Runs one authorized worker step through `driver`. The caller releases the
// result with free_step_outcome(outcome, a). See design.md sections 5 to 7.
run_step :: proc(
	driver: agent.Driver,
	step: Step,
	auth: ^Authorization,
	launch: Launch,
	limits: Limits,
	clock: Clock,
	sink: agent.Event_Sink,
	cancel: agent.Cancel,
	a: mem.Allocator,
) -> Step_Outcome {
	return run_step_core(agent.run_turn, driver, step, auth, launch, limits, clock, sink, cancel, a)
}

@(private)
run_step_core :: proc(
	core: Core_Proc,
	driver: agent.Driver,
	step: Step,
	auth: ^Authorization,
	launch: Launch,
	limits: Limits,
	clock: Clock,
	sink: agent.Event_Sink,
	cancel: agent.Cancel,
	a: mem.Allocator,
	configure: proc(rawptr, u64) = nil,
	configure_ctx: rawptr = nil,
	entry := Entry.Plain,
	vendor_event: ^Call_Vendor_Event = nil,
	interruption_hook: Interruption_Hook = {},
	interruption: ^Watch_Interruption = nil,
) -> Step_Outcome {
	if interruption != nil {interruption^ = .Unavailable}
	r: Run
	r.inner = driver
	r.route = step.route
	r.entry = entry
	r.access = step.access
	r.host_sink = sink
	r.host_cancel = cancel
	r.on_start = launch.on_start
	r.clock = clock
	if interruption != nil && step.route == .Codex && core == agent.run_turn {
		r.interruption_hook = interruption_hook
	}
	if clock.now_ms == nil {
		r.origin = time.tick_now()
	}
	resolved, _ := resolve_limits(limits)
	r.m = machine_init(resolved.max_stream_bytes, resolved.max_events)

	// Reserve before any callback (design.md section 5, checks 1 and 2). The clock
	// and the cancel poll belong to the caller and may re-enter this procedure with
	// the same Authorization. The caller's value therefore leaves .Fresh before
	// either runs, and the machine works on a private copy of the pre-admission
	// state. A value that was not fresh is only read, never written, and a
	// duplicate invokes neither callback.
	machine_auth := auth.state
	was_fresh := machine_auth == .Fresh
	if was_fresh {
		auth.state = .In_Flight
	}

	preflight := Reason.None
	if was_fresh {
		// The clock is read once, after the reservation; the deadline never moves.
		r.deadline_ms = limits.absolute_deadline_ms
        if r.deadline_ms == 0 { r.deadline_ms = deadline_at(read_clock(&r), resolved.deadline_ms) }
		preflight = entry_reason(entry, driver, step, auth, launch, limits, cancel)
	}

	out: agent.Outcome
	if machine_admit(&r.m, &machine_auth, preflight) {
		if configure != nil {
			now := read_clock(&r)
			remaining: u64
			if now < r.deadline_ms { remaining = r.deadline_ms - now }
			configure(configure_ctx, remaining)
		}
		wrapped := agent.Driver{ctx = &r, open = wrap_open, prompt = wrap_prompt, close = wrap_close}
		out = core(
			wrapped,
			session_config(step, launch, auth, entry == .HTTP),
			make_turn_input(step),
			agent.Event_Sink{ctx = &r, emit = wrap_host_emit},
			agent.Cancel{ctx = &r, requested = wrap_cancel},
			a,
		)
		if r.m.held {
			leak_close(&r)
		}
		// Cancellation seen before return wins over a finished turn (as in Riela).
		if step.route != .Codex && !machine_stopping(&r.m) && cancel.requested != nil && cancel.requested(cancel.ctx) {
			machine_cancel(&r.m, .Host_Cancel)
		}
	}

	report := Core_Report {
		err_kind     = out.err.kind,
		attempts     = out.attempts,
		stop         = classify_stop(out.result.stop_reason),
		result_bytes = u64(len(out.result.result_text)),
		result_cap   = resolved.max_result_bytes,
		result_utf8  = utf8.valid_string(out.result.result_text),
	}
	// Miko's ACP result may be empty. The adapter never publishes an empty answer.
	if (step.route == .Antigravity || step.route == .Cursor || is_protocol_route(step.route) || is_http_route(step.route)) && report.err_kind == .None && len(out.result.result_text) == 0 {
		report.err_kind = .EmptyResponse
	}
	reason := r.m.reason
	if r.m.phase != .Done {
		reason = machine_finish(&r.m, &machine_auth, report)
	}
	if step.route == .Codex && reason == .Driver_Cancelled && r.prompt_diag.kind == .Cancelled && !r.prompt_diag.unknown {
		reason = .Cancelled
	}
	if step.route == .Codex && reason == .None && cancel.requested != nil && cancel.requested(cancel.ctx) {
		reason = .Cancelled
	}
	if was_fresh {
		// A refused finish must not leave the value reusable. A duplicate wrote nothing.
		auth.state = .Spent
	}

	if vendor_event != nil {
		vendor_event^ = {}
		id := out.result.vendor_session_id
		if reason == .None {
			if len(id) == 0 || len(id) > len(vendor_event.bytes) || strings.contains(out.result.result_text,id) {
				reason = .Contract_Violation
				if len(out.result.result_text) != 0 {
					mem.zero_explicit(raw_data(out.result.result_text),len(out.result.result_text))
				}
			} else {
				vendor_event.length = u16(copy(vendor_event.bytes[:],id))
			}
		}
		if len(id) != 0 {mem.zero_explicit(raw_data(id),len(id))}
	}
	o := build_outcome(&r, reason, report, out)
	// Copy the facts before agent.free_outcome. A turn that never reached the core
	// stays uncaptured, so a zero value is never read as a completed turn.
	if r.m.counts.opens > 0 || out.attempts > 0 || out.err.kind != .None {
		o.miko = Miko_Facts {
			captured        = true,
			attempts        = out.attempts,
			primary         = out.err.kind,
			close           = out.close_error.kind,
			primary_unknown = out.err.unknown_outcome,
			close_unknown   = out.close_error.unknown_outcome,
			stop            = report.stop,
			cause           = Stop_Cause(r.m.cause),
		}
	}
	if reason == .None {
		o.result_text = out.result.result_text
		o.usage = out.result.usage
		out.result.result_text = ""
		o.miko.published = o.miko.captured
	}
	agent.free_outcome(&out, a)
	if interruption != nil && interruption_checked(&r, &o) {
		interruption^ = r.interruption
	}
	return o
}

@(private)
interruption_checked :: proc(r: ^Run, o: ^Step_Outcome) -> bool {
	return r.interruption == .Interrupted_No_Tools && r.normal_close && r.inner_close_ran &&
	       r.inner_open_ran && o.counts.opens == 1 && o.counts.prompts == 1 && o.counts.closes == 1 &&
	       .No_Violation in o.evidence && o.miko.captured && o.miko.attempts == 1 && o.miko.cause == .Host_Cancel &&
	       o.miko.primary == .Cancelled && o.turn_kind == .Cancelled && o.reason == .Cancelled &&
	       o.turn_ran && !o.turn_completed && !o.miko.published && !o.tools_ran &&
	       !o.unknown_outcome && !o.retry_safe && !r.prompt_diag.retryable && !o.cleanup_failed &&
	       o.miko.close == .None && o.cleanup_kind == .None && o.cleanup == .Succeeded &&
	       !o.miko.primary_unknown && !o.miko.close_unknown && !r.close_diag.unknown && !r.close_diag.retryable
}

// The plan handed to Miko. An HTTP session also carries the granted provider and
// base, which admission proved owned, equal to the route and nonempty.
@(private = "file")
session_config :: proc(step: Step, launch: Launch, auth: ^Authorization, http: bool) -> agent.Session_Config {
	config := make_session_config(step, launch)
	if http {
		config.provider_name = auth.http.provider
		config.base_url = auth.http.base
	}
	return config
}

@(private = "file")
build_outcome :: proc(r: ^Run, reason: Reason, report: Core_Report, out: agent.Outcome) -> Step_Outcome {
	o := Step_Outcome {
		reason         = reason,
		category       = reason_category(reason),
		stop           = r.prompt_stop if r.route == .Codex && r.m.counts.prompts > 0 else report.stop,
		turn_completed = machine_turn_completed(&r.m),
		cleanup_failed = machine_cleanup_failed(&r.m),
		evidence       = machine_evidence(&r.m),
		counts         = r.m.counts,
	}
	o.turn_ran = r.m.counts.prompts > 0
	o.turn_kind = r.prompt_diag.kind
	o.cleanup_kind = r.close_diag.kind
	o.cleanup_code = r.close_diag.code
	if r.inner_close_ran {
		o.cleanup = .Succeeded if r.close_diag.kind == .None else .Failed
	} else if r.inner_open_ran {
		o.cleanup = .Unobserved
	}
	first := r.open_diag
	if first.kind == .None {
		first = r.prompt_diag
	}
	// Diagnostic kind rule 1 (design.md section 6): a cause-less driver .Cancelled
	// over Miko's own .OutOfMemory reports the allocation failure, so that the
	// reason never contradicts miko_kind.
	switch {
	case first.kind == .Cancelled && out.err.kind == .OutOfMemory:
		o.miko_kind, o.code = out.err.kind, out.err.code
	case first.kind != .None:
		o.miko_kind, o.code = first.kind, first.code
	case out.err.kind != .None:
		o.miko_kind, o.code = out.err.kind, out.err.code
	case r.close_diag.kind != .None:
		o.miko_kind, o.code = r.close_diag.kind, r.close_diag.code
	}
	outcome_flags(r, reason, out, &o, first)
	// A tool that started is work that may have happened. Miko marks a failed
	// turn whose tool started as unknown, which the second term covers.
	o.tools_ran = r.tools_started > 0 || (r.access != .Locked && r.prompt_diag.unknown)
	if o.tools_ran && reason != .None {
		o.unknown_outcome, o.retry_safe = true, false
	}
	return o
}

@(private = "file")
outcome_flags :: proc(r: ^Run, reason: Reason, out: agent.Outcome, o: ^Step_Outcome, first: Diag) {
	if reason == .None {
		return
	}
	if r.route == .Antigravity || r.route == .Cursor || is_protocol_route(r.route) {
		// Uncertainty and retry advice come from the pure decision the replay drives.
		o.unknown_outcome, o.retry_safe = acp_flags(
			reason, r.m.counts.prompts, r.prompt_diag.kind, r.prompt_diag.unknown, out.err.unknown_outcome,
		)
		return
	}
	if r.m.counts.prompts > 0 {
		driver_unknown := out.err.unknown_outcome
		if r.prompt_diag.kind != .None {
			driver_unknown = r.prompt_diag.unknown
		}
		o.unknown_outcome = reason == .Unverified || reason == .Contract_Violation || driver_unknown
	}
	// Advice to the host only. The adapter never retries.
	o.retry_safe = reason == .Transport_Failed && first.retryable && !first.unknown && r.m.counts.events == 0
}
