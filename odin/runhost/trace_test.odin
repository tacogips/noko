#+test
#+build darwin
package runhost

import "core:strings"
import "core:testing"
import fr "../flowrun"
import rs "../runstate"
import tm "../telemetry"

@(private = "file")
capture_write :: proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool {
	if stream == .Err {strings.write_string((^strings.Builder)(ctx), data)}
	return true
}

@(private = "file")
fixed_now :: proc(ctx: rawptr) -> u64 {
	return 1_000_000_000
}

@(test)
a_trace_is_opened_by_run_resume_and_continue_only :: proc(t: ^testing.T) {
	text := strings.builder_make()
	defer strings.builder_destroy(&text)
	for op in Operation {
		trace: Trace
		platform := Platform{ctx = &text, write = capture_write}
		trace_start(&trace, {op = op, run_id = 7}, &platform, {noko_endpoint = "http://127.0.0.1:1"})
		wanted := op == .Run || op == .Resume || op == .Continue
		testing.expectf(t, trace.on == wanted, "%v", op)
		testing.expectf(t, (platform.trace == &trace.recorder) == wanted, "%v", op)
		tm.recorder_destroy(&trace.recorder)
	}
	testing.expect_value(t, strings.to_string(text), "")

	Row :: struct {
		env:  tm.Env,
		line: string,
	}
	rows := [?]Row{
		{{}, ""},
		{{noko_endpoint = ""}, ""},
		{{noko_endpoint = "ftp://127.0.0.1:1"}, "noko: traces: NOKO_OTEL_ENDPOINT is not a usable address; continuing without traces\n"},
		{{otel_endpoint = "http://example.test"}, "noko: traces: OTEL_EXPORTER_OTLP_ENDPOINT uses plain http to another machine; use https. Continuing without traces\n"},
		{{noko_endpoint = "http://127.0.0.1:1", buffer_records = "0"}, "noko: traces: NOKO_OTEL_MAX_BUFFER_RECORDS is not a number from 1 to 2147483647; continuing without traces\n"},
	}
	for row in rows {
		strings.builder_reset(&text)
		trace: Trace
		platform := Platform{ctx = &text, write = capture_write}
		trace_start(&trace, {op = .Run, run_id = 7}, &platform, row.env)
		testing.expect(t, !trace.on && platform.trace == nil)
		testing.expect_value(t, strings.to_string(text), row.line)
	}
}

@(test)
the_report_decides_the_root_status :: proc(t: ^testing.T) {
	Row :: struct {
		cause:         rs.Cause,
		status, error: string,
	}
	rows := [?]Row{
		{.None, "none", "none"},
		{.Succeeded, "succeeded", ""},
		{.Failed, "failed", "failed"},
		{.Step_Limit, "step_limit", "step_limit"},
		{.Timeout, "timeout", "timeout"},
		{.Cancelled, "cancelled", "cancelled"},
		{.Stalled, "stalled", "stalled"},
		{.Ambiguous, "ambiguous", "ambiguous"},
		{.Exhausted, "exhausted", "exhausted"},
		{.Internal, "internal", "internal"},
		{.Out_Of_Memory, "out_of_memory", "out_of_memory"},
	}
	testing.expect_value(t, len(rows), len(rs.Cause))
	out := new(Report)
	defer free(out)
	for row in rows {
		out.kind = .View_Report
		out.view.has_terminal = true
		out.view.terminal.cause = row.cause
		status, error := trace_outcome(out)
		testing.expectf(t, status == row.status && error == row.error, "%v: %s %s", row.cause, status, error)
	}
	out.view.has_terminal = false
	status, error := trace_outcome(out)
	testing.expect(t, status == "open" && error == "")

	report_error(out, "denied")
	status, error = trace_outcome(out)
	testing.expect(t, status == "error" && error == "denied")

	out.kind = .Structural_Report
	out.code_len = 0
	status, error = trace_outcome(out)
	testing.expect(t, status == "error" && error == "internal")

	out.kind = .Pending_Cancel
	status, error = trace_outcome(out)
	testing.expect(t, status == "open" && error == "")
}

@(private = "file")
record_of :: proc(op: rs.Operation, serial, step: u32, attempt: u64, outcome := rs.Outcome.None, cause := rs.Cause.None) -> (record: rs.Record) {
	record.event = {op = op, key = {ticket = {serial = serial, step = step}, attempt = attempt}, outcome = outcome}
	record.terminal.cause = cause
	return
}

// Steps: 0 is "seed" (literal), 1 is "a" (agent).
@(private = "file")
TRACED_PLAN :: `{"format":"noko-local-v1","id":"test","entryStepId":"seed","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"a","kind":"agent"}],"steps":[{"id":"seed","nodeId":"seed"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"a"}}]}`

@(test)
committed_records_open_and_close_steps :: proc(t: ^testing.T) {
	plan, code := fr.plan_compile(transmute([]u8)string(TRACED_PLAN), context.allocator)
	if !testing.expect_value(t, code, fr.Code.None) {return}
	defer fr.plan_release(&plan)

	recorder: tm.Recorder
	if !testing.expect(t, tm.recorder_open(&recorder, 32, "run", 7, context.allocator, {now = fixed_now})) {return}
	defer tm.recorder_destroy(&recorder)
	s := new(Session)
	defer free(s)
	s.plan = plan
	s.platform.trace = &recorder

	trace_record(s, record_of(.Reserve, 1, 0, 1))
	testing.expect_value(t, recorder.begun, u64(0))
	trace_record(s, record_of(.Dispatch, 1, 0, 1))
	testing.expect_value(t, recorder.begun, u64(1))
	trace_record(s, record_of(.Poll, 1, 0, 1))
	trace_record(s, record_of(.Park, 1, 0, 1))
	testing.expect_value(t, tm.recorder_len(&recorder), 0)
	trace_record(s, record_of(.Complete, 1, 0, 1, .Success))
	trace_record(s, record_of(.Dispatch, 2, 1, 2))
	trace_record(s, record_of(.Complete, 2, 1, 2, .Failed))
	// The window route reads its own plan.
	s.plan, s.window_plan = nil, plan
	trace_record(s, record_of(.Dispatch, 3, 1, 3))
	trace_record(s, record_of(.Loss, 3, 1, 3, .Lost))
	s.plan, s.window_plan = plan, nil
	trace_record(s, record_of(.Dispatch, 4, 1, 4))
	trace_record(s, record_of(.Prompt_Reject, 4, 1, 4))
	trace_record(s, record_of(.Dispatch, 5, 1, 5))
	trace_record(s, record_of(.Replace_Reserve, 5, 1, 5))
	trace_record(s, record_of(.Dispatch, 6, 1, 6))
	trace_record(s, record_of(.Stop, 0, 0, 0, cause = .Cancelled))
	// Neither a dispatch that ended the run nor an unknown step begins a span.
	trace_record(s, record_of(.Dispatch, 7, 1, 7, cause = .Cancelled))
	trace_record(s, record_of(.Dispatch, 8, 9, 8))
	testing.expect_value(t, recorder.begun, u64(6))
	trace_record(s, record_of(.Dispatch, 9, 0, 9))
	tm.run_end(&recorder, "open", "")

	Row :: struct {
		name, component, status, error: string,
		count:                          u64,
	}
	rows := [?]Row{
		{"step seed", "literal", "success", "", 1},
		{"step a", "agent", "failed", "failed", 2},
		{"step a", "agent", "lost", "lost", 3},
		{"step a", "agent", "rejected", "rejected", 4},
		{"step a", "agent", "replaced", "replaced", 5},
		{"step a", "agent", "stopped", "cancelled", 6},
		{"step seed", "literal", "unknown", "unknown", 9},
		{"noko workflow run", "workflow", "open", "", 7},
	}
	if !testing.expect_value(t, tm.recorder_len(&recorder), len(rows)) {return}
	for row, i in rows {
		span := tm.recorder_at(&recorder, i)
		testing.expectf(t, tm.text_of(&span.name) == row.name, "%d name %s", i, tm.text_of(&span.name))
		testing.expectf(t, tm.text_of(&span.component) == row.component, "%d component", i)
		testing.expectf(t, span.status == row.status && tm.text_of(&span.error) == row.error, "%d status %s", i, span.status)
		testing.expectf(t, span.count == row.count, "%d count %d", i, span.count)
	}

	s.platform.trace = nil
	trace_record(s, record_of(.Dispatch, 10, 0, 10))
}
