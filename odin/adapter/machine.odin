package adapter

// Pure state machine of the effect shell (design.md section 7).
//
// No I/O, no clock, no allocation, no callbacks and no Miko calls: only plain
// values and Miko's enum types. run.odin acts on the value each procedure
// returns, and replay drives these same procedures from Quint traces.
//
// Close obligation. The phase that holds the inner handle owns the obligation
// to close it: Ready, Prompting, Prompted and Closing hold it. machine_close_start
// moves Ready or Prompted to Closing and does not change `closes`. Only
// machine_close_done releases the handle, increments `closes` and moves to
// Closed, whatever the close returned. Closed is Lean's `released`.
//
// An illegal call changes nothing except the `faults` counter (as in Miko's
// machine). A nonzero `faults` clears Evidence.No_Violation.

import agent "../../vendor/miko/agent"

Phase :: enum u8 {
	Idle,
	Admitted,
	Opening,
	Ready,
	Prompting,
	Prompted,
	Closing,
	Closed,
	Done,
}

Cause :: enum u8 {
	None,
	Host_Cancel,
	Sink_Closed,
	Deadline,
	Output_Limit,
	Event_Limit,
	Permission_Denied,
}

// What agent.run_turn reported, read once after it returns.
Core_Report :: struct {
	err_kind:     agent.Error_Kind,
	attempts:     u32,
	stop:         Stop_Class,
	result_bytes: u64,
	result_cap:   u64,
	result_utf8:  bool,
}

// The scalar summary classify reads. admission == .None means checks passed.
Facts :: struct {
	admission:             Reason,
	violation:             bool,
	cause:                 Cause,
	inner_err, core_err:   agent.Error_Kind,
	attempts:              u32,
	opened, prompt_ok:     bool,
	close_ran:             bool,
	close_err:             agent.Error_Kind,
	stop:                  Stop_Class,
	result_bytes:          u64,
	result_cap:            u64,
	result_utf8:           bool,
}

Machine :: struct {
	phase:            Phase,
	cause:            Cause,
	admission:        Reason, // .None until a refusal is recorded
	admitted:         bool,
	held:             bool,
	ever_held:        bool,
	opened:           bool,
	prompt_ok:        bool,
	close_ran:        bool,
	violation:        bool, // leak or an event outside Prompting
	inner_err:        agent.Error_Kind, // first error of the wrapped open or prompt
	close_err:        agent.Error_Kind,
	core:             Core_Report, // recorded by machine_finish
	reason:           Reason, // meaningful only in Done
	faults:           u32,
	counts:           Counts,
	max_stream_bytes: u64,
	max_events:       u32,
}

sat_inc :: proc(c: u32) -> u32 {
	if c == max(u32) {
		return c
	}
	return c + 1
}

// T1. For used <= cap: accepts iff n <= cap - used. The sum is formed only after
// the test, so no intermediate passes max(u64).
budget_accept :: proc(used, n, limit: u64) -> (new_used: u64, ok: bool) {
	if used > limit || n > limit - used {
		return used, false
	}
	return used + n, true
}

// T3. Saturating deadline and expiry test.
deadline_at :: proc(start_ms, budget_ms: u64) -> u64 {
	if budget_ms > max(u64) - start_ms {
		return max(u64)
	}
	return start_ms + budget_ms
}

deadline_expired :: proc(deadline_ms, now_ms: u64) -> bool {
	return now_ms >= deadline_ms
}

machine_init :: proc(max_stream_bytes: u64, max_events: u32) -> Machine {
	return Machine{max_stream_bytes = max_stream_bytes, max_events = max_events}
}

// True only when a failed prompt proves that the client's own budget expired.
// The ACP, Pi RPC and Cursor drivers of the pinned Miko report that as Transport
// with CURSOR_TIMEOUT_CODE and never forward a peer code there. Only the
// adapter-owned entry that built one of those drivers may supply the fact.
// Plain (Claude, Codex, injected) and HTTP drivers can carry any code. Recheck
// this rule whenever the Miko pin changes.
@(private)
local_expiry :: proc "contextless" (entry: Entry, route: Route, kind: agent.Error_Kind, code: i64) -> bool {
	if kind != .Transport || code != CURSOR_TIMEOUT_CODE {
		return false
	}
	switch entry {
	case .Antigravity:
		return route == .Antigravity
	case .Protocol:
		return is_protocol_route(route)
	case .Cursor:
		return route == .Cursor
	case .Plain, .HTTP:
		return false
	}
	return false
}

// The subset of reasons that admission may produce. machine_admit refuses any
// other value, so an admission refusal can never be read as success.
is_admission_reason :: proc(r: Reason) -> bool {
	#partial switch r {
	case .Duplicate_Dispatch, .Authorization_Mismatch, .Unsupported_Route, .Permission_Required,
	     .Permission_Escalation, .Tools_Unavailable, .Unsupported_Feature, .Environment_Not_Allowed,
	     .Invalid_Driver, .Invalid_Identity, .Invalid_Prompt, .Invalid_Model, .Invalid_Executable,
	     .Invalid_Working_Dir, .Invalid_Environment, .Invalid_Limits, .Cancelled:
		return true
	}
	return false
}

@(private)
fault :: proc(m: ^Machine) {
	m.faults = sat_inc(m.faults)
}

// Checks 1 and 2. `preflight` is the result of checks 3 to 18 (.None passes).
// Returns true when the shell may call the driver. A duplicate goes straight to
// Done with the authorization unchanged. A refusal spends the authorization once
// machine_finish runs.
machine_admit :: proc(m: ^Machine, auth: ^Auth_State, preflight: Reason) -> bool {
	if m.phase != .Idle {
		fault(m)
		return false
	}
	if auth^ != .Fresh {
		m.admission = .Duplicate_Dispatch
		m.phase = .Done
		m.reason = classify(machine_facts(m))
		return false
	}
	if preflight != .None && !is_admission_reason(preflight) {
		fault(m)
		return false
	}
	auth^ = .In_Flight
	if preflight != .None {
		m.admission = preflight
		m.phase = .Closed
		return false
	}
	m.admitted = true
	m.phase = .Admitted
	return true
}

// First cause wins. No effect in Idle or Done.
machine_cancel :: proc(m: ^Machine, cause: Cause) {
	if m.cause == .None && cause != .None && m.phase != .Idle && m.phase != .Done {
		m.cause = cause
	}
}

machine_stopping :: proc(m: ^Machine) -> bool {
	return m.cause != .None
}

// The deadline is live from admission until the wrapped prompt returns (S10).
machine_deadline_live :: proc(m: ^Machine) -> bool {
	#partial switch m.phase {
	case .Admitted, .Opening, .Ready, .Prompting:
		return true
	}
	return false
}

// The cancel wrapper read the clock. Inert outside the live window.
machine_clock :: proc(m: ^Machine, expired: bool) {
	if expired && machine_deadline_live(m) {
		machine_cancel(m, .Deadline)
	}
}

machine_open_start :: proc(m: ^Machine) -> bool {
	if m.phase != .Admitted || m.counts.opens != 0 {
		fault(m)
		return false
	}
	if m.cause != .None {
		m.phase = .Closed
		return false
	}
	m.counts.opens = 1
	m.phase = .Opening
	return true
}

machine_open_done :: proc(m: ^Machine, kind: agent.Error_Kind) {
	if m.phase != .Opening {
		fault(m)
		return
	}
	if kind == .None {
		m.phase = .Ready
		m.held = true
		m.ever_held = true
		m.opened = true
		return
	}
	if m.inner_err == .None {
		m.inner_err = kind
	}
	m.phase = .Closed
}

machine_prompt_start :: proc(m: ^Machine) -> bool {
	if m.phase != .Ready || !m.held || m.counts.prompts != 0 {
		fault(m)
		return false
	}
	if m.cause != .None {
		m.phase = .Prompted
		return false
	}
	m.counts.prompts = 1
	m.phase = .Prompting
	return true
}

// One driver event before Miko sees it. True admits it. Every kind is charged
// its text length, including the final ResponseSnapshot.
machine_event :: proc(m: ^Machine, kind: agent.Event_Kind, bytes: u64) -> bool {
	if m.phase != .Prompting {
		m.violation = true
		m.counts.late_events = sat_inc(m.counts.late_events)
		return false
	}
	if m.cause != .None {
		m.counts.late_events = sat_inc(m.counts.late_events)
		return false
	}
	if kind == .PermissionDenied {
		m.cause = .Permission_Denied
		return false
	}
	if m.counts.events >= m.max_events {
		m.cause = .Event_Limit
		return false
	}
	used, ok := budget_accept(m.counts.stream_bytes, bytes, m.max_stream_bytes)
	if !ok {
		m.cause = .Output_Limit
		return false
	}
	m.counts.events += 1
	m.counts.stream_bytes = used
	return true
}

// The host-side sink delivered (or the caller refused) one event.
machine_delivered :: proc(m: ^Machine, accepted: bool) {
	m.counts.delivered = sat_inc(m.counts.delivered)
	if !accepted {
		machine_cancel(m, .Sink_Closed)
	}
}

// The wrapped prompt returned. `deadline_expired` is read by the shell only when
// the prompt failed and no cause was recorded, so a prompt that succeeded is never
// failed by a deadline that passed afterwards.
machine_prompt_done :: proc(m: ^Machine, kind: agent.Error_Kind, expired: bool) {
	if m.phase != .Prompting {
		fault(m)
		return
	}
	if kind == .None {
		m.prompt_ok = true
	} else {
		if m.inner_err == .None {
			m.inner_err = kind
		}
		if expired && m.cause == .None {
			m.cause = .Deadline
		}
	}
	m.phase = .Prompted
}

machine_close_start :: proc(m: ^Machine) -> bool {
	if !m.held || m.counts.closes != 0 || (m.phase != .Ready && m.phase != .Prompted) {
		fault(m)
		return false
	}
	m.phase = .Closing
	return true
}

machine_close_done :: proc(m: ^Machine, kind: agent.Error_Kind) {
	if m.phase != .Closing {
		fault(m)
		return
	}
	m.held = false
	m.counts.closes += 1
	m.close_ran = true
	m.close_err = kind
	m.phase = .Closed
}

// agent.run_turn returned while a handle was still held.
machine_leak :: proc(m: ^Machine) {
	m.violation = true
}

machine_facts :: proc(m: ^Machine) -> Facts {
	return Facts{
		admission    = m.admission,
		violation    = m.violation || m.faults != 0,
		cause        = m.cause,
		inner_err    = m.inner_err,
		core_err     = m.core.err_kind,
		attempts     = m.core.attempts,
		opened       = m.opened,
		prompt_ok    = m.prompt_ok,
		close_ran    = m.close_ran,
		close_err    = m.close_err,
		stop         = m.core.stop,
		result_bytes = m.core.result_bytes,
		result_cap   = m.core.result_cap,
		result_utf8  = m.core.result_utf8,
	}
}

// Records the report, computes the reason and moves to Done, spending the
// authorization. Legal from Admitted or Closed with no handle held. An illegal
// call changes nothing except `faults` and still returns a non-success reason.
machine_finish :: proc(m: ^Machine, auth: ^Auth_State, core: Core_Report) -> Reason {
	if m.held || (m.phase != .Admitted && m.phase != .Closed) {
		fault(m)
		scratch := m^
		scratch.core = core
		r := classify(machine_facts(&scratch))
		if r == .None {
			return .Contract_Violation
		}
		return r
	}
	m.core = core
	m.reason = classify(machine_facts(m))
	m.phase = .Done
	auth^ = .Spent
	return m.reason
}

// The inner driver's prompt returned .None, whatever Miko did afterwards. A
// cancelled or unverified step can have completed work behind it (review R3).
machine_turn_completed :: proc(m: ^Machine) -> bool {
	return m.prompt_ok
}

// The wrapped close returned an error, whatever the reason.
machine_cleanup_failed :: proc(m: ^Machine) -> bool {
	return m.close_err != .None
}

machine_evidence :: proc(m: ^Machine) -> bit_set[Evidence;u16] {
	e: bit_set[Evidence;u16]
	if m.admitted {
		e += {.Admitted}
	}
	if m.opened {
		e += {.Opened}
	}
	if m.prompt_ok && m.inner_err == .None {
		e += {.Prompt_Ok}
	}
	if m.close_ran && m.close_err == .None {
		e += {.Closed_Ok}
	}
	if m.core.err_kind == .None && m.core.attempts == 1 {
		e += {.Core_Ok}
	}
	if m.core.stop == .Completed {
		e += {.Stop_Ok}
	}
	if m.core.result_utf8 && m.core.result_bytes <= m.core.result_cap {
		e += {.Result_Ok}
	}
	if m.faults == 0 && !m.violation {
		e += {.No_Violation}
	}
	if m.cause == .None {
		e += {.No_Cause}
	}
	return e
}

// The inductive invariant (Lean `Inv`) plus S3, S4 and S6 for Done.
machine_safe :: proc(m: ^Machine) -> bool {
	c := m.counts
	if c.opens > 1 || c.prompts > c.opens || c.closes > c.opens {
		return false
	}
	if !m.admitted && c.opens != 0 {
		return false
	}
	if m.phase == .Admitted && (!m.admitted || m.ever_held || c.opens != 0) {
		return false
	}
	if m.held && !(m.ever_held && c.closes == 0) {
		return false
	}
	if m.ever_held && !(m.held || c.closes == 1) {
		return false
	}
	if c.closes == 1 && !m.ever_held {
		return false
	}
	if m.ever_held && c.opens != 1 {
		return false
	}
	if m.held && !(m.phase == .Ready || m.phase == .Prompting || m.phase == .Prompted || m.phase == .Closing) {
		return false
	}
	if m.phase == .Idle && (c.opens != 0 || m.ever_held || m.admitted || m.held) {
		return false
	}
	if m.phase == .Prompting && c.prompts != 1 {
		return false
	}
	if c.events > m.max_events || c.stream_bytes > m.max_stream_bytes {
		return false
	}
	if m.phase == .Opening && (m.ever_held || c.opens != 1 || c.closes != 0 || m.held || c.prompts != 0) {
		return false
	}
	if m.phase == .Closing && !(m.held && m.ever_held && c.opens == 1 && c.closes == 0) {
		return false
	}
	if m.phase == .Done {
		if m.held {
			return false
		}
		want_closes: u32 = 1 if m.ever_held else 0
		if c.closes != want_closes {
			return false
		}
		if m.reason == .None && machine_evidence(m) != ALL_EVIDENCE {
			return false
		}
		if m.cause != .None && m.reason == .None {
			return false
		}
	}
	return true
}

// --- decision list -------------------------------------------------------------

kind_reason :: proc(k: agent.Error_Kind) -> Reason {
	switch k {
	case .None:
		return .Contract_Violation
	case .UnsupportedProtocolVersion, .InvalidParams, .EnvNotProvided, .EnvConflict:
		return .Driver_Rejected
	case .UnsupportedCapability, .InterruptUnsupported:
		return .Capability_Blocked
	case .Cancelled:
		return .Driver_Cancelled
	case .CloseTimeout:
		return .Cleanup_Failed
	case .Process:
		return .Process_Failed
	case .Transport:
		return .Transport_Failed
	case .Codex, .Protocol:
		return .Protocol_Failed
	case .Internal:
		return .Driver_Internal
	case .OutOfMemory:
		return .Out_Of_Memory
	case .EmptyResponse:
		return .Empty_Response
	}
	return .Contract_Violation
}

cause_reason :: proc(c: Cause) -> Reason {
	switch c {
	case .None:
		return .Contract_Violation
	case .Host_Cancel:
		return .Cancelled
	case .Sink_Closed:
		return .Sink_Closed
	case .Deadline:
		return .Timed_Out
	case .Output_Limit, .Event_Limit:
		return .Output_Exceeded
	case .Permission_Denied:
		return .Permission_Denied
	}
	return .Contract_Violation
}

stop_reason_of :: proc(s: Stop_Class) -> Reason {
	switch s {
	case .Completed:
		return .Contract_Violation
	case .Truncated:
		return .Truncated
	case .Refused:
		return .Refused
	case .Tool:
		return .Tool_Stop
	case .Absent, .Unrecognized:
		return .Unverified
	}
	return .Unverified
}

// Total pure decision list D1 to D10. The first matching row wins. .None is
// returned only when every Evidence bit holds (T4).
classify :: proc(f: Facts) -> Reason {
	if f.admission != .None { // D1
		if is_admission_reason(f.admission) {
			return f.admission
		}
		return .Contract_Violation
	}
	if f.violation { // D2
		return .Contract_Violation
	}
	if f.cause != .None { // D3
		return cause_reason(f.cause)
	}
	if f.inner_err == .Cancelled && f.core_err == .OutOfMemory { // D4a (F6)
		// Miko's core refused an event it could not buffer, with no cause recorded,
		// and the driver reacted with .Cancelled. A local allocation failure is not
		// a provider cancellation. Any other driver error keeps its own mapping.
		return .Out_Of_Memory
	}
	if f.inner_err != .None { // D4
		return kind_reason(f.inner_err)
	}
	if f.core_err != .None { // D5
		return kind_reason(f.core_err)
	}
	if f.close_ran && f.close_err != .None { // D6
		return .Cleanup_Failed
	}
	if f.stop != .Completed { // D7
		return stop_reason_of(f.stop)
	}
	if f.result_bytes > f.result_cap { // D8
		return .Output_Exceeded
	}
	if !f.result_utf8 { // D8
		return .Invalid_Result
	}
	if f.opened && f.prompt_ok && f.close_ran && f.attempts == 1 { // D9
		return .None
	}
	return .Contract_Violation // D10
}

// Uncertainty and retry advice of one finished Antigravity (ACP) turn. Pure.
// `prompt_unknown` is Miko's exposure evidence: its first positive prompt write
// latched exposure and no verified terminal followed. That is an input, never
// recomputed here. A turn that never reached the prompt callback is known. A
// shutdown failure that replaced a finished turn leaves exposure unknowable.
// Retry is never advertised for ACP, a known refusal included.
acp_flags :: proc(
	reason: Reason,
	prompts: u32,
	prompt_kind: agent.Error_Kind,
	prompt_unknown, core_unknown: bool,
) -> (
	unknown_outcome, retry_safe: bool,
) {
	if reason == .None || prompts == 0 {
		return false, false
	}
	driver_unknown := core_unknown
	if prompt_kind != .None {
		driver_unknown = prompt_unknown
	}
	unknown_outcome = reason == .Unverified || reason == .Contract_Violation || driver_unknown || prompt_kind == .CloseTimeout
	return unknown_outcome, false
}

// Exact byte comparison of Miko's stop reason (design.md section 6).
classify_stop :: proc(s: string) -> Stop_Class {
	switch s {
	case "":
		return .Absent
	case "end_turn", "stop_sequence":
		return .Completed
	case "max_tokens":
		return .Truncated
	case "refusal":
		return .Refused
	case "tool_use", "pause_turn":
		return .Tool
	}
	return .Unrecognized
}
