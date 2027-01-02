#+test
package sessioncli

import "core:encoding/json"
import "core:strings"
import "core:testing"
import tr "../taskreconcile"

@(test)
options_interleave_and_the_last_scalar_wins :: proc(t: ^testing.T) {
	request, failure := parse(.Resume, {"--output", "json", "s1", "--max-steps=2", "--acknowledge-interrupted", "a", "--max-steps", "3", "--acknowledge-interrupted=b"}, context.temp_allocator)
	testing.expect_value(t, failure.code, Failure_Code.None)
	testing.expect_value(t, len(request.positionals), 1)
	testing.expect_value(t, request.value[.Max_Steps], "3")
	testing.expect_value(t, len(request.acknowledged), 2)
}

@(test)
bad_spellings_are_refused :: proc(t: ^testing.T) {
	Case :: struct {
		action: Action,
		args:   []string,
		code:   Failure_Code,
	}
	cases := []Case{
		{.Progress, {"s", "--scope", "user"}, .Unknown_Option},
		{.Progress, {"s", "--scope=user"}, .Unknown_Option},
		{.Progress, {"s", "--session-store=x"}, .Invalid_Option},
		{.Progress, {"s", "--follow=yes"}, .Invalid_Option},
		{.Progress, {"s", "--output="}, .Invalid_Option},
		{.Progress, {"s", "--output"}, .Missing_Value},
		{.Progress, {"s", "--poll-interval", "--follow"}, .Missing_Value},
		{.Step_Runs, {"s", "--follow"}, .Missing_Value},
		{.Step_Runs, {"s", "--output", "text"}, .Unsupported_Output},
		{.Rerun, {"s", "--", "x"}, .Invalid_Arguments},
		{.Rerun, {"s", "-x"}, .Invalid_Arguments},
	}
	for c in cases {
		_, failure := parse(c.action, c.args, context.temp_allocator)
		testing.expectf(t, failure.code == c.code, "%v %v: %v", c.action, c.args, failure.code)
	}
	for args in ([][]string{{"s", "--store", "a", "--profile-dir", "b"}, {"s", "--profile", "p"}, {"s", "--store=a", "--store=b"}}) {
		_, mixed := parse(.Step_Runs, args, context.temp_allocator)
		testing.expectf(t, mixed.code == .Invalid_Arguments, "%v: %v", args, mixed.code)
	}
	_, located := parse(.Resume, {"1", "--profile-dir", "d", "--profile", "p"}, context.temp_allocator)
	testing.expect_value(t, located.code, Failure_Code.None)
	_, help := parse(.Continue, {"-h", "--follow"}, context.temp_allocator)
	testing.expect_value(t, help.code, Failure_Code.None)
}

@(test)
only_an_admitted_finished_session_is_reported :: proc(t: ^testing.T) {
	base := Facts{action = .Resume, found = true, status = .Completed, owner = .Local}
	testing.expect_value(t, decide(base), Decision.Report_Completed)
	f := base
	f.owner = .Other
	testing.expect_value(t, decide(f), Decision.Refuse_Missing)
	f.owner = .Unrecorded
	testing.expect_value(t, decide(f), Decision.Refuse_Missing)
	f = base
	f.retirement = .Messages_Retired
	testing.expect_value(t, decide(f), Decision.Refuse_Messages_Retired)
	f = base
	f.locked = true
	testing.expect_value(t, decide(f), Decision.Refuse_Locked)
	f = base
	f.status = .Failed
	testing.expect_value(t, decide(f), Decision.Refuse_Unavailable)
	f = base
	f.action, f.input = .Continue, .Nonempty
	testing.expect_value(t, decide(f), Decision.Report_Undelivered)
	f.input = .Empty
	testing.expect_value(t, decide(f), Decision.Report_Completed)

	// Every mutation needs its own positive facts.
	live := Facts{action = .Resume, found = true, status = .Failed, owner = .Local, has_workflow = true, revision_match = true}
	testing.expect_value(t, decide(live), Decision.Resume_Session)
	stale := live
	stale.revision_match = false
	testing.expect_value(t, decide(stale), Decision.Refuse_Stale_Revision)
	unknown := live
	unknown.has_interrupted_unknown = true
	testing.expect_value(t, decide(unknown), Decision.Refuse_Interrupted_Ack)
	unknown.acknowledged, unknown.ack_matches = true, true
	testing.expect_value(t, decide(unknown), Decision.Resume_Session)

	orphan := live
	orphan.status, orphan.cancel_interrupted, orphan.is_claimed = .Running, true, true
	testing.expect_value(t, decide(orphan), Decision.Cancel_Interrupted)
	orphan.is_work_owned = true
	testing.expect_value(t, decide(orphan), Decision.Refuse_Not_Interrupted)

	message := live
	message.action, message.input, message.status = .Continue, .Nonempty, .Suspended
	message.continuation_supported = true
	testing.expect_value(t, decide(message), Decision.Continue_Append)
	message.has_pending_conflict = true
	testing.expect_value(t, decide(message), Decision.Refuse_Continue_Pending)
	message.same_continuation_present = true
	testing.expect_value(t, decide(message), Decision.Continue_Deduplicated)

	again := live
	again.action, again.target_step_valid = .Rerun, true
	testing.expect_value(t, decide(again), Decision.Rerun_Session)
	again.status = .Running
	testing.expect_value(t, decide(again), Decision.Refuse_Not_Settled)
	session_decision_cases(t)
}

@(test)
progress_matches_the_historical_digest :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	header_value, header_error := json.parse(transmute([]u8)string(`{"sessionId":"s","rootSessionId":"s","workflowId":"w","status":"running","failureKind":null,"createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:01Z","metadata":{"stepBudget":{"limit":7}}}`), .JSON, true, context.temp_allocator)
	first, first_error := json.parse(transmute([]u8)string(`{"executionId":"a","stepId":"x","nodeId":"n","attempt":1,"status":"completed","startedAt":"2026-01-01T00:00:00Z","inputSnapshot":null,"tokens":0,"cost":0,"durationMs":0,"backend":"fake","metadata":{"gateId":"g","importedFrom":{}}}`), .JSON, true, context.temp_allocator)
	second, second_error := json.parse(transmute([]u8)string(`{"executionId":"b","stepId":"x","nodeId":"n","attempt":2,"status":"running","startedAt":"2026-01-01T00:00:00Z","inputSnapshot":null,"tokens":0,"cost":0,"durationMs":0,"backend":null,"metadata":{"gateId":"g","recentBackendEvents":[{"at":"2026-01-01T00:00:00.500Z"}]}}`), .JSON, true, context.temp_allocator)
	testing.expect(t, header_error == .None && first_error == .None && second_error == .None)
	testing.expect(t, execution_ok(first) && execution_ok(second))
	header, valid := header_of(header_value)
	testing.expect(t, valid)
	now, parsed := tr.parse_rfc3339("2026-01-01T00:00:02Z")
	testing.expect(t, parsed)
	out := strings.builder_make()
	testing.expect(t, write_progress(&out, header, {first, second}, now, context.temp_allocator))
	testing.expect_value(t, strings.to_string(out), `{"activeBackend":"fake","createdAt":"2026-01-01T00:00:00Z","currentStage":null,"currentStep":null,"effectiveStepBudget":7,"failureKind":null,"gateVisitCounts":{"g":2},"latestBackendEventAgeMs":1500,"newExecutionCount":1,"parentSessionId":null,"previousStatus":null,"sessionId":"s","status":"running","updatedAt":"2026-01-01T00:00:01Z","workflowId":"w"}` + "\n")
}

@(test)
terminal_replies_are_exact :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	out := strings.builder_make()
	write_cancelled(&out, "s")
	testing.expect_value(t, strings.to_string(out), "{\"error\":\"session s is cancelled and cannot be resumed; rerun from a step with `noko session rerun s <step-id>`\",\"exitCode\":1,\"sessionId\":\"s\",\"status\":\"cancelled\",\"type\":\"resume_result\"}\n")
	testing.expect(t, !session_id_ok("../s") && !session_id_ok("-s") && !session_id_ok("") && session_id_ok("a.b_c-1"))
}

@(private = "file")
json_of :: proc(text: string) -> json.Value {
	value, err := json.parse(transmute([]u8)text, .JSON, true, context.temp_allocator)
	assert(err == .None)
	return value
}

@(private = "file")
Change :: struct {
	from, to: string,
}

@(test)
corrupt_rows_and_headers_are_rejected :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	row := `{"executionId":"a","stepId":"x","nodeId":"n","attempt":1,"status":"completed","startedAt":"2026-01-01T00:00:00Z","inputSnapshot":null,"tokens":0,"cost":0,"durationMs":0,"metadata":{}}`
	testing.expect(t, execution_ok(json_of(row)))
	row_changes := [?]Change{
		{`"stepId":"x",`, ``},
		{`"completed"`, `"paused"`},
		{`"tokens":0`, `"tokens":"0"`},
		{`2026-01-01T00:00:00Z`, `yesterday`},
		{`,"metadata":{}`, ``},
		{`"metadata":{}`, `"metadata":{},"backend":7`},
	}
	for change in row_changes {
		text, _ := strings.replace(row, change.from, change.to, 1)
		testing.expectf(t, !execution_ok(json_of(text)), "accepted %s", text)
	}

	head_text := `{"sessionId":"s","rootSessionId":"s","workflowId":"w","status":"running","createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:01Z"}`
	_, head_valid := header_of(json_of(head_text))
	testing.expect(t, head_valid)
	head_changes := [?]Change{
		{`"running"`, `"paused"`},
		{`"rootSessionId":"s"`, `"rootSessionId":"../s"`},
		{`"workflowId":"w",`, ``},
		{`"workflowId":"w"`, `"workflowId":"w","parentSessionId":7`},
		{`2026-01-01T00:00:01Z`, `later`},
	}
	for change in head_changes {
		text, _ := strings.replace(head_text, change.from, change.to, 1)
		_, accepted := header_of(json_of(text))
		testing.expectf(t, !accepted, "accepted %s", text)
	}
}

@(test)
persisted_counts_win_and_future_events_have_age_zero :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	header, valid := header_of(json_of(`{"sessionId":"s","rootSessionId":"r","parentSessionId":"p","workflowId":"w","status":"failed","failureKind":{"unknown":"x"},"createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:01Z","metadata":{"currentStage":"s","previousStatus":"running","effectiveStepBudget":3,"stepBudget":{"limit":7},"gateVisitCounts":{"b":{"totalVisits":4},"a":2}}}`))
	testing.expect(t, valid)
	attempt := json_of(`{"status":"completed","backend":"fake","metadata":{"gateId":"ignored","recentBackendEvents":{"timestamp":"2027-01-01T00:00:00Z"}}}`)
	now, now_ok := tr.parse_rfc3339("2026-01-01T00:00:02Z")
	testing.expect(t, now_ok)
	out := strings.builder_make()
	testing.expect(t, write_progress(&out, header, {attempt}, now, context.temp_allocator))
	testing.expect_value(t, strings.to_string(out), `{"activeBackend":null,"createdAt":"2026-01-01T00:00:00Z","currentStage":"s","currentStep":null,"effectiveStepBudget":3,"failureKind":{"unknown":"x"},"gateVisitCounts":{"a":2,"b":4},"latestBackendEventAgeMs":0,"newExecutionCount":1,"parentSessionId":"p","previousStatus":"running","sessionId":"s","status":"failed","updatedAt":"2026-01-01T00:00:01Z","workflowId":"w"}` + "\n")
}

@(private = "file")
Session_Fault :: struct {name: string, apply: proc(f: ^Facts), want: Decision}

@(private = "file")
SESSION_ADMISSION_FAULTS := [6]Session_Fault{
		{"found", proc(f: ^Facts) {f.found = false}, .Refuse_Missing},
		{"other owner", proc(f: ^Facts) {f.owner = .Other}, .Refuse_Missing},
		{"unrecorded owner", proc(f: ^Facts) {f.owner = .Unrecorded}, .Refuse_Missing},
		{"retired session", proc(f: ^Facts) {f.retirement = .Session_Retired}, .Refuse_Retired},
		{"retired messages", proc(f: ^Facts) {f.retirement = .Messages_Retired}, .Refuse_Messages_Retired},
		{"locked", proc(f: ^Facts) {f.locked = true}, .Refuse_Locked},
}

@(private = "file")
session_decision_cases :: proc(t: ^testing.T) {
	admitted := Facts{found = true, owner = .Local, retirement = .Live, status = .Failed,
		revision_match = true, has_workflow = true}
	rerun := admitted
	rerun.action, rerun.target_step_valid = .Rerun, true
	rerun_faults := [?]Session_Fault{
		{"workflow absent", proc(f: ^Facts) {f.has_workflow = false}, .Refuse_Unavailable},
		{"stale revision", proc(f: ^Facts) {f.revision_match = false}, .Refuse_Stale_Revision},
		{"running", proc(f: ^Facts) {f.status = .Running}, .Refuse_Not_Settled},
		{"created", proc(f: ^Facts) {f.status = .Created}, .Refuse_Not_Settled},
		{"unknown step", proc(f: ^Facts) {f.target_step_valid = false}, .Refuse_Unknown_Step},
	}
	session_fault_order(t, rerun, .Rerun_Session, rerun_faults[:], 66)

	cancel := admitted
	cancel.action, cancel.status, cancel.cancel_interrupted = .Resume, .Running, true
	cancel.is_claimed, cancel.has_workflow = true, false
	cancel_faults := [?]Session_Fault{
		{"acknowledged", proc(f: ^Facts) {f.acknowledged = true}, .Refuse_Exclusive_Options},
		{"stale revision", proc(f: ^Facts) {f.revision_match = false}, .Refuse_Stale_Revision},
		{"failed", proc(f: ^Facts) {f.status = .Failed}, .Refuse_Not_Interrupted},
		{"unclaimed", proc(f: ^Facts) {f.is_claimed = false}, .Refuse_Not_Interrupted},
		{"work owned", proc(f: ^Facts) {f.is_work_owned = true}, .Refuse_Not_Interrupted},
		{"fanout child", proc(f: ^Facts) {f.is_fanout_child = true}, .Refuse_Not_Interrupted},
	}
	session_fault_order(t, cancel, .Cancel_Interrupted, cancel_faults[:], 78)

	resume := admitted
	resume.action = .Resume
	resume_faults := [?]Session_Fault{
		{"completed", proc(f: ^Facts) {f.status = .Completed}, .Report_Completed},
		{"cancelled", proc(f: ^Facts) {f.status = .Cancelled}, .Report_Cancelled},
		{"workflow absent", proc(f: ^Facts) {f.has_workflow = false}, .Refuse_Unavailable},
		{"stale revision", proc(f: ^Facts) {f.revision_match = false}, .Refuse_Stale_Revision},
		{"unknown interruption", proc(f: ^Facts) {f.has_interrupted_unknown = true}, .Refuse_Interrupted_Ack},
		{"unmatched acknowledgement", proc(f: ^Facts) {f.acknowledged = true}, .Refuse_Interrupted_Ack},
	}
	session_fault_order(t, resume, .Resume_Session, resume_faults[:], 78)
	resume.action = .Continue
	for input in ([?]Input{.Absent, .Empty}) {
		resume.input = input
		session_fault_order(t, resume, .Resume_Session, resume_faults[:], 78)
	}
	resume.action = .Resume
	resume.acknowledged, resume.ack_matches, resume.has_interrupted_unknown = true, true, true
	testing.expect_value(t, decide(resume), Decision.Resume_Session)

	deliver := admitted
	deliver.action, deliver.input, deliver.status = .Continue, .Nonempty, .Suspended
	deliver.continuation_supported = true
	deliver_faults := [?]Session_Fault{
		{"completed", proc(f: ^Facts) {f.status = .Completed}, .Report_Undelivered},
		{"cancelled", proc(f: ^Facts) {f.status = .Cancelled}, .Report_Undelivered},
		{"workflow absent", proc(f: ^Facts) {f.has_workflow = false}, .Refuse_Unavailable},
		{"stale revision", proc(f: ^Facts) {f.revision_match = false}, .Refuse_Stale_Revision},
		{"failed", proc(f: ^Facts) {f.status = .Failed}, .Refuse_Continue_Unsupported},
		{"created", proc(f: ^Facts) {f.status = .Created}, .Refuse_Continue_Unsupported},
		{"interrupted running", proc(f: ^Facts) {f.status = .Running; f.has_interrupted_unknown = true}, .Refuse_Continue_Unsupported},
		{"already delivered", proc(f: ^Facts) {f.same_continuation_present = true}, .Continue_Deduplicated},
		{"pending conflict", proc(f: ^Facts) {f.has_pending_conflict = true}, .Refuse_Continue_Pending},
		{"unsupported", proc(f: ^Facts) {f.continuation_supported = false}, .Refuse_Continue_Unsupported},
	}
	session_fault_order(t, deliver, .Continue_Append, deliver_faults[:], 136)
	deliver.status = .Running
	testing.expect_value(t, decide(deliver), Decision.Continue_Append)

	read_only_cases(t, admitted)
	session_fact_properties(t, admitted)
}

@(private = "file")
session_fault_order :: proc(t: ^testing.T, base: Facts, want: Decision, action_faults: []Session_Fault, count: int) {
	// lifetime: faults belongs to this call. Fault procedures borrow only the current Facts.
	faults: [16]Session_Fault
	copied := copy(faults[:], SESSION_ADMISSION_FAULTS[:])
	copied += copy(faults[copied:], action_faults)
	testing.expect_value(t, decide(base), want)
	visited := 0
	for first, i in faults[:copied] {
		f := base
		first.apply(&f)
		got := decide(f)
		testing.expectf(t, got == first.want, "%v %v: wanted %v, got %v", base.action, first.name, first.want, got)
		visited += 1
		for second in faults[i + 1:copied] {
			f = base
			second.apply(&f)
			first.apply(&f)
			got = decide(f)
			testing.expectf(t, got == first.want, "%v %v + %v: wanted %v, got %v",
				base.action, first.name, second.name, first.want, got)
			visited += 1
		}
	}
	testing.expect_value(t, visited, count)
}

@(private = "file")
read_only_cases :: proc(t: ^testing.T, base: Facts) {
	visited := 0
	for action in ([?]Action{.Progress, .Step_Runs}) {
		want := Decision.Show_Progress if action == .Progress else Decision.Show_Step_Runs
		for owner in Owner {
			for retirement in Retirement {
				for locked in ([?]bool{false, true}) {
					f := base
					f.action, f.owner, f.retirement, f.locked = action, owner, retirement, locked
					testing.expect_value(t, decide(f), .Refuse_Missing if owner == .Other else want)
					f.found = false
					testing.expect_value(t, decide(f), Decision.Refuse_Missing)
					visited += 2
				}
			}
		}
	}
	testing.expect_value(t, visited, 72)
}

@(private = "file")
session_fact_properties :: proc(t: ^testing.T, base: Facts) {
	visited, refused := 0, 0
	for bits in 0..<8192 {
		f := base
		f.cancel_interrupted = bits & 1 != 0
		f.acknowledged = bits & 2 != 0
		f.revision_match = bits & 4 != 0
		f.has_workflow = bits & 8 != 0
		f.is_claimed = bits & 16 != 0
		f.is_work_owned = bits & 32 != 0
		f.is_fanout_child = bits & 64 != 0
		f.has_interrupted_unknown = bits & 128 != 0
		f.ack_matches = bits & 256 != 0
		f.has_pending_conflict = bits & 512 != 0
		f.same_continuation_present = bits & 1024 != 0
		f.continuation_supported = bits & 2048 != 0
		f.target_step_valid = bits & 4096 != 0
		for action in Action {
			f.action = action
			read_only := action == .Progress || action == .Step_Runs
			for status in Status {
				f.status = status
				for input in Input {
					f.input = input
					d := decide(f)
					valid := !mutates(d) || (f.revision_match && !read_only)
					#partial switch d {
					case .Rerun_Session: valid = valid && status != .Created && status != .Running
					case .Cancel_Interrupted: valid = valid && status == .Running && f.is_claimed
					case .Resume_Session: valid = valid && f.has_workflow
					case .Continue_Append: valid = valid && input == .Nonempty && !f.has_pending_conflict
					}
					if !valid {
						testing.expectf(t, false, "invalid %v with facts %v", d, f)
						return
					}
					visited += 1
				}
			}
			if read_only {continue}
			f.status, f.input = .Failed, .Nonempty
			for fault in SESSION_ADMISSION_FAULTS {
				// lifetime: rejected belongs to this iteration and is borrowed only during apply.
				rejected := f
				fault.apply(&rejected)
				if mutates(decide(rejected)) {
					testing.expectf(t, false, "%v admitted despite %v with facts %v", action, fault.name, rejected)
					return
				}
				refused += 1
			}
		}
	}
	testing.expect_value(t, visited, 737280)
	testing.expect_value(t, refused, 147456)
}

