package aicli

// Pure transitions of the command (design section 9, Lean `step`).
//
// Any call in a phase not listed refuses: it returns false and changes nothing
// except `faults`, which saturates at 255. Counters are incremented, never
// assigned, so "at most one dispatch" is a fact about the phase order.

import "../adapter"

machine_init :: proc "contextless" () -> Machine {
	return Machine{}
}

@(private)
refuse :: proc "contextless" (m: ^Machine) -> bool {
	if m.faults < 255 {
		m.faults += 1
	}
	return false
}

@(private)
to_report :: proc "contextless" (m: ^Machine, s: Stop) {
	m.phase = .Report
	m.stop = s
}

machine_decide :: proc "contextless" (m: ^Machine, d: Decision) -> bool {
	if m.phase != .Start {
		return refuse(m)
	}
	switch d.kind {
	case .Help:
		m.phase = .Report
		m.stop = .Help
		m.stdout = .Help
	case .Version:
		m.phase = .Report
		m.stop = .Version
		m.stdout = .Version
	case .Usage:
		// R3: a forged usage decision can never carry Help, Version or Completed.
		to_report(m, d.stop if usage_stop(d.stop) else Stop.Internal)
	case .Run:
		if d.request.consent != .Granted {
			to_report(m, .Internal)
		} else {
			switch d.request.source {
			case .Stdin:
				m.phase = .Need_Stdin
				m.consent = .Granted
				m.source = .Stdin
			case .Literal:
				m.phase = .Ready
				m.consent = .Granted
				m.source = .Literal
			case .None:
				to_report(m, .Internal)
			}
		}
	}
	return true
}

machine_stdin :: proc "contextless" (m: ^Machine, status: Stdin_Status, bytes: u64) -> bool {
	if m.phase != .Need_Stdin {
		return refuse(m)
	}
	if status == .Terminal {
		to_report(m, .Stdin_Terminal) // nothing was read
		return true
	}
	m.stdin_reads += 1
	switch status {
	case .Ok:
		if bytes <= MAX_PROMPT_BYTES {
			m.phase = .Ready
		} else {
			to_report(m, .Prompt_Too_Large)
		}
	case .Too_Large:
		to_report(m, .Prompt_Too_Large)
	case .Failed:
		to_report(m, .Stdin_Failed)
	case .Cancelled:
		to_report(m, .Cancelled)
	case .Timed_Out:
		to_report(m, .Timed_Out)
	case .Terminal:
	}
	return true
}

machine_fail :: proc "contextless" (m: ^Machine) -> bool {
	if m.phase != .Need_Stdin && m.phase != .Ready {
		return refuse(m)
	}
	to_report(m, .Internal)
	return true
}

// A protocol launcher grant that does not match the filesystem: reported as a
// usage-class refusal before any prompt is read and before any launch.
machine_host_invalid :: proc "contextless" (m: ^Machine) -> bool {
	if m.phase != .Need_Stdin && m.phase != .Ready {
		return refuse(m)
	}
	to_report(m, .Protocol_Host_Invalid)
	return true
}

// An HTTP binding the host refuses before any prompt is read, any descriptor is
// read or any dial: an invalid endpoint or descriptor is a usage-class refusal
// (exit 2), a valid binding the host does not serve is a policy block (exit 3).
machine_http_refused :: proc "contextless" (m: ^Machine, check: Http_Check) -> bool {
	if m.phase != .Need_Stdin && m.phase != .Ready {
		return refuse(m)
	}
	switch check {
	case .Ok:
		return refuse(m)
	case .Invalid:
		to_report(m, .Http_Host_Invalid)
	case .Blocked:
		to_report(m, .Http_Host_Blocked)
	}
	return true
}

// `go` is true exactly when launches was incremented: the only branch that may
// call adapter.authorize and Host.run. Cancel is checked before the deadline.
machine_dispatch :: proc "contextless" (m: ^Machine, cancelled: bool, budget_ms, elapsed_ms: u64) -> (limit_ms: u64, go: bool) {
	if m.phase != .Ready {
		_ = refuse(m)
		return 0, false
	}
	if cancelled {
		to_report(m, .Cancelled)
		return 0, false
	}
	left, ok := remaining_ms(budget_ms, elapsed_ms)
	if !ok {
		to_report(m, .Timed_Out)
		return 0, false
	}
	m.launches += 1
	m.limit_ms = left
	m.phase = .Running
	return left, true
}

// Section 7.4. The category is recomputed from the reason.
classify :: proc(v: Outcome_View) -> Stop {
	if v.reason == .None {
		if v.evidence_all && v.stop == .Completed && v.turn_completed && !v.cleanup_failed &&
		   !v.unknown_outcome && v.text_bytes > 0 {
			return .Completed
		}
		return .Unverified
	}
	switch adapter.reason_category(v.reason) {
	case .Invalid_Input:
		return .Run_Rejected
	case .Policy_Blocked:
		return .Run_Blocked
	case .Cancelled:
		return .Cancelled
	case .Timeout:
		return .Timed_Out
	case .Provider_Error, .Invalid_Output:
		return .Run_Failed
	case .Internal, .None:
		return .Internal
	}
	return .Internal
}

view_of :: proc "contextless" (o: adapter.Step_Outcome) -> Outcome_View {
	return Outcome_View {
		reason          = o.reason,
		stop            = o.stop,
		evidence_all    = o.evidence == adapter.ALL_EVIDENCE,
		turn_completed  = o.turn_completed,
		cleanup_failed  = o.cleanup_failed,
		unknown_outcome = o.unknown_outcome,
		text_bytes      = u64(len(o.result_text)),
	}
}

// R1: a cancel seen after the adapter returned withholds a completion and
// keeps every other classification (a deadline stays Timed_Out).
machine_outcome :: proc(m: ^Machine, v: Outcome_View, late_cancel: bool) -> bool {
	if m.phase != .Running {
		return refuse(m)
	}
	s := classify(v)
	if late_cancel && s == .Completed {
		s = .Cancelled
	}
	m.reason = v.reason
	m.stop = s
	m.stdout = Stdout_Kind.Result if s == .Completed else Stdout_Kind.None
	m.phase = .Report
	return true
}

machine_written :: proc "contextless" (m: ^Machine, stdout_ok: bool) -> bool {
	if m.phase != .Report {
		return refuse(m)
	}
	if m.stdout != .None && !stdout_ok {
		m.stop = .Output_Failed
	}
	m.phase = .Done
	return true
}

machine_exit :: proc "contextless" (m: ^Machine) -> (code: int, done: bool) {
	if m.phase != .Done {
		return 1, false
	}
	return exit_code(m.stop), true
}
