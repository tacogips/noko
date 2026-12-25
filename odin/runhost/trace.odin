package runhost

// What a committed record means for the trace of a run
// (docs/migration/noko-otlp-traces.md sections 5 and 6.4). The recorder only
// receives step ids, node kinds and constant outcome names: no payload, input,
// plan text or environment value reaches a span. Only the coordinator's thread
// calls trace_record.

import "core:reflect"
import fr "../flowrun"
import rs "../runstate"
import tm "../telemetry"
import te "../telemetry/export"

// One run trace. A local of a CLI entry, which outlives execute.
Trace :: struct {
	config:   tm.Config,
	recorder: tm.Recorder,
	exporter: te.Exporter,
	on:       bool,
}

// The one hook: called with each record after it was committed. Returns
// nothing, so it cannot change the run.
trace_record :: proc(s: ^Session, record: rs.Record) {
	r := s.platform.trace
	if r == nil {return}
	e := record.event
	key := tm.Key{e.key.ticket.serial, e.key.ticket.step, e.key.attempt}
	#partial switch e.op {
	case .Dispatch:
		plan := s.plan if s.plan != nil else s.window_plan
		if record.terminal.cause == .None && plan != nil && int(key.step) < plan.n_steps {
			tm.step_begin(r, key, fr.plan_step_id(plan, key.step), reflect.enum_string(fr.plan_node_kind(plan, key.step)))
		}
	case .Complete, .Loss:
		status := outcome_name(e.outcome)
		tm.step_end(r, key, status, "" if e.outcome == .Success else status)
	case .Prompt_Reject:
		tm.step_end(r, key, "rejected", "rejected")
	case .Replace_Reserve:
		tm.step_end(r, key, "replaced", "replaced")
	}
	// A record that ends the run ends the steps it left open.
	if record.terminal.cause != .None {
		tm.steps_end(r, "stopped", cause_name(record.terminal.cause))
	}
}

// Status and error.type of the root span. error borrows out or is a constant.
trace_outcome :: proc(out: ^Report) -> (status, error: string) {
	switch out.kind {
	case .View_Report:
		if !out.view.has_terminal {return "open", ""}
		cause := out.view.terminal.cause
		status = cause_name(cause)
		return status, "" if cause == .Succeeded else status
	case .Pending_Cancel:
		return "open", ""
	case .None, .Error, .Structural_Report, .Model_Report:
		return "error", report_code(out)
	}
	return "error", report_code(out)
}
