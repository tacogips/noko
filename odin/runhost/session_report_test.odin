#+test
package runhost

// Pure grammar and rendering of the session report actions. The expected
// bytes are written here by hand from the pinned Rust serialization. The
// event, import, gate and backend inputs are controlled values. The native
// journal persists none of them, so these cases are not native CLI evidence.

import sr "../sessionreport"
import "core:strings"
import "core:testing"

@(test)
report_parse_accepts_any_option_order :: proc(t: ^testing.T) {
	req, kind := parse_report_args({"export", "--output", "json", "--store=/s", "7"})
	testing.expect_value(t, kind, Report_Parse.Ok)
	testing.expect(t, req.id == 7 && req.root == "/s" && req.action == .Export)
	req, kind = parse_report_args({"monitor", "--max-output-age-seconds", "1", "--store", "/s", "--max-output-age-seconds=9", "--output=text", "--workflow", "w", "--timeout-seconds", "300"})
	testing.expect_value(t, kind, Report_Parse.Ok)
	testing.expect(t, req.has_age && req.max_age_s == 9 && req.text && req.has_workflow && req.workflow == "w")
	_, kind = parse_report_args({"logs", "--store", "/nonexistent", "--help"})
	testing.expect_value(t, kind, Report_Parse.Help)
}

@(test)
report_parse_refuses_usage_and_unsupported :: proc(t: ^testing.T) {
	usage := [][]string{
		{"export"}, {"export", "7"}, {"export", "7", "--store"}, {"export", "7", "--store="},
		{"export", "7", "8", "--store", "/s"}, {"export", "07", "--store", "/s"}, {"export", "0", "--store", "/s"},
		{"export", "7", "--store", "/s", "--store", "/s"}, {"export", "7", "--store", "--output", "json"},
		{"export", "7", "--store", "relative"}, {"export", "7", "--store", "/s", "--output", "text"},
		{"export", "7", "--store", "/s", "--workflow", "w"}, {"logs", "7", "--store", "/s", "--help=true"},
		{"monitor", "7", "--store", "/s"}, {"monitor", "--store", "/s", "--workflow="},
		{"monitor", "--store", "/s", "--event-root", "/e"}, {"monitor", "--store", "/s", "--session-store", "/e"},
		{"monitor", "--store", "/s", "--timeout-seconds", "0"}, {"monitor", "--store", "/s", "--timeout-seconds", "301"},
		{"monitor", "--store", "/s", "--max-output-age-seconds", "-1"},
		{"monitor", "--store", "/s", "--max-output-age-seconds", "9223372036854775808"},
	}
	for args in usage {
		_, kind := parse_report_args(args)
		testing.expectf(t, kind == .Usage, "%v gave %v", args, kind)
	}
	for option in ([]string{"--message-json", "--message-file", "--prompt-variant", "--continue-session", "--resume-step-exec", "--follow"}) {
		_, kind := parse_report_args({"logs", "7", "--store", "/s", option})
		testing.expect_value(t, kind, Report_Parse.Unsupported)
	}
	for option in ([]string{"--scope", "--working-dir", "--scheduler-max-silence-seconds", "--event-source", "--require-app", "--app-profile"}) {
		_, kind := parse_report_args({"monitor", "--store", "/s", option, "x"})
		testing.expect_value(t, kind, Report_Parse.Unsupported)
	}
}

@(private = "file")
rendered :: proc(t: ^testing.T, req: Report_Args, runs: []Report_Run, now_ns: i64, want: string, loc := #caller_location) {
	text, ok := session_report_render(req, runs, now_ns, context.allocator)
	defer delete(text)
	testing.expect(t, ok, loc = loc)
	testing.expect_value(t, string(text), want, loc = loc)
}

@(test)
report_export_matches_historical_bytes :: proc(t: ^testing.T) {
	execs := []Report_Execution{{step_id = "a", status = .Completed}, {step_id = "b\"\n", status = .Failed}, {step_id = "b", status = .Running}}
	runs := []Report_Run{{id = 7, workflow_id = "w", status = .Failed, executions = execs}}
	rendered(t, {action = .Export}, runs, 0,
		`{"executions":[{"status":"completed","stepId":"a"},{"status":"failed","stepId":"b\"\n"},{"status":"running","stepId":"b"}],"parentSessionId":null,"rootSessionId":"7","sessionId":"7","status":"failed","workflowId":"w"}` + "\n")
}

@(test)
report_logs_keep_each_present_value :: proc(t: ^testing.T) {
	execs := []Report_Execution{
		{has_events = true, events = "null"}, {events = `"absent"`}, {has_events = true, events = "[]"},
		{has_events = true, events = "[[1],[1]]"}, {has_events = true, events = "[[1],[1]]"}, {has_events = true, events = "3"},
	}
	runs := []Report_Run{{id = 1, workflow_id = "w", executions = execs}}
	rendered(t, {action = .Logs}, runs, 0, `{"logs":[null,[],[[1],[1]],[[1],[1]],3]}` + "\n")
}

// 2001-09-09T01:46:40Z is Unix second 1000000000.
@(private = "file")
NOW_NS :: i64(1_000_000_010) * 1_000_000_000

@(test)
report_monitor_age_boundary_and_missing_events :: proc(t: ^testing.T) {
	execs := []Report_Execution{
		{status = .Completed, has_events = true, events = `"2001-09-09T01:46:40Z"`, gate_id = "g2", backend = "old"},
		{status = .Failed, has_events = true, events = `[{"timestamp":5,"observedAt":"2001-09-09T03:46:45+02:00"},{"at":"not a time"},null]`, gate_id = "g1", imported = true},
		{status = .Completed, gate_id = "g2"},
		{status = .Running},
	}
	runs := []Report_Run{{id = 2, workflow_id = "w", status = .Running, executions = execs}}
	entry :: proc(age, stale: string) -> string {
		return strings.concatenate({`{"progress":{"activeBackend":"old","gateVisitCounts":{"g2":2},"latestBackendEventAgeMs":`, age,
			`,"newExecutionCount":3,"parentSessionId":null,"sessionId":"2","status":"running","workflowId":"w"},"sessionId":"2","stale":`, stale,
			`,"workflowId":"w"}`}, context.temp_allocator)
	}
	// The latest instant is five seconds old. Equality with the bound is fresh.
	for c in ([]struct {bound: u64, stale: string}{{5, "false"}, {4, "true"}}) {
		want := strings.concatenate({`{"sessions":[`, entry("5000", c.stale), "]}\n"}, context.temp_allocator)
		rendered(t, {action = .Monitor, has_age = true, max_age_s = c.bound}, runs, NOW_NS, want)
	}
	// A future event has age zero.
	rendered(t, {action = .Monitor, text = true}, runs, 0, strings.concatenate({entry("0", "false"), "\n"}, context.temp_allocator))

	bare := []Report_Run{{id = 3, workflow_id = "w", status = .Completed}}
	quiet := `{"progress":{"latestBackendEventAgeMs":null,"newExecutionCount":0,"parentSessionId":null,"sessionId":"3","status":"completed","workflowId":"w"},"sessionId":"3","stale":`
	rendered(t, {action = .Monitor, text = true}, bare, NOW_NS, strings.concatenate({quiet, `false,"workflowId":"w"}`, "\n"}, context.temp_allocator))
	rendered(t, {action = .Monitor, text = true, has_age = true}, bare, NOW_NS, strings.concatenate({quiet, `true,"workflowId":"w"}`, "\n"}, context.temp_allocator))
	rendered(t, {action = .Monitor, text = true}, nil, NOW_NS, "")
	rendered(t, {action = .Monitor}, nil, NOW_NS, `{"sessions":[]}` + "\n")

	// Undecodable metadata refuses the whole report.
	broken := []Report_Run{{id = 4, workflow_id = "w", status = sr.Session_Status.Running, executions = {{has_events = true, events = "{"}}}}
	text, ok := session_report_render({action = .Monitor}, broken, NOW_NS, context.allocator)
	testing.expect(t, !ok && text == nil)
}
