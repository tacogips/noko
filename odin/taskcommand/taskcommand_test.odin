#+test
package taskcommand

import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:testing"

@(test)
every_guard_of_a_decision_refuses :: proc(t: ^testing.T) {
	good := Facts{
		needs_decision = true, version = 3, expected = 3, fence = 2, superseded_by_fence = 2,
		reconciled = true, latest = true, accept_clear = true,
	}
	testing.expect_value(t, decide(.Accept, good), Verdict{effect = .Succeed, version = 4, fence = 2})
	testing.expect_value(t, decide(.Reject, good), Verdict{effect = .Fail, version = 4, fence = 2})
	testing.expect_value(t, decide(.Rerun, good), Verdict{effect = .Schedule, version = 4, fence = 2})
	testing.expect_value(t, decide(.Cancel, good), Verdict{effect = .Cancel_Request, version = 3, fence = 2})

	refused :: proc(t: ^testing.T, choice: Choice, f: Facts, want: Refusal, loc := #caller_location) {
		testing.expect_value(t, decide(choice, f), Verdict{refusal = want, version = f.version, fence = f.fence}, loc = loc)
	}
	f := good
	f.needs_decision = false
	refused(t, .Reject, f, .Not_Deciding)
	f = good
	f.expected = 2
	refused(t, .Reject, f, .Version_Conflict)
	refused(t, .Cancel, f, .Version_Conflict)
	f = good
	f.superseded_by_fence = 1
	refused(t, .Rerun, f, .Superseded_Attempt)
	f = good
	f.latest = false
	refused(t, .Rerun, f, .Superseded_Attempt)
	f = good
	f.reconciled = false
	refused(t, .Rerun, f, .Superseded_Attempt)
	f = good
	f.busy = true
	refused(t, .Reject, f, .Attempt_Busy)
	f = good
	f.reserved = true
	refused(t, .Reject, f, .Reservation_Pending)
	f = good
	f.cancel_pending = true
	refused(t, .Reject, f, .Cancellation_Pending)
	refused(t, .Cancel, f, .Cancellation_Pending)
	f = good
	f.accept_clear = false
	refused(t, .Accept, f, .Completion_Unmet)
	testing.expect_value(t, decide(.Reject, f).effect, Effect.Fail)
	f = good
	f.version, f.expected = MAX_COUNTER, u64(MAX_COUNTER)
	refused(t, .Rerun, f, .Version_Overflow)
}

@(test)
arguments_follow_the_historical_grammar :: proc(t: ^testing.T) {
	command, _, ok := parse({"list", "--limit", "2", "--output", "json", "--limit", "+1"})
	testing.expect(t, ok)
	testing.expect_value(t, command.values[.Limit], "+1")
	command, _, ok = parse({"decide", "--accept", "task-1", "--accept", "--expected-version", "3"})
	testing.expect(t, ok)
	testing.expect_value(t, command.id, "task-1")
	choice, one := chosen(command)
	testing.expect(t, one && choice == .Accept)
	command, _, ok = parse({"decide", "task-1", "--accept", "--reject"})
	testing.expect(t, ok)
	_, one = chosen(command)
	testing.expect(t, !one)

	refused :: proc(t: ^testing.T, args: []string, want: string, loc := #caller_location) {
		_, usage, accepted := parse(args)
		got := strings.concatenate({usage.before, usage.option, usage.after}, context.temp_allocator)
		testing.expect(t, !accepted, loc = loc)
		testing.expect_value(t, got, want, loc = loc)
	}
	refused(t, {"list", "task-1"}, "incorrect task identifier arguments")
	refused(t, {"show"}, "incorrect task identifier arguments")
	refused(t, {"show", "a", "b"}, "unexpected task argument")
	refused(t, {"show", "a", "--reason", "x"}, "unknown option --reason")
	refused(t, {"show", "a", "--limit", "1"}, "unknown option --limit")
	refused(t, {"show", "a", "--output", "json"}, "--output is not supported by task commands")
	refused(t, {"list", "--scope", "x"}, "--scope is not supported by task commands")
	refused(t, {"list", "--state"}, "--state requires a value")
	refused(t, {"list", "--state", "--intent"}, "--state requires a value")
	refused(t, {"list", "--output", "xml"}, "invalid task output format")
	refused(t, {"list", "--limit", "0"}, "--limit requires a positive integer")
	refused(t, {"list", "--limit", "18446744073709551616"}, "--limit requires a positive integer")
	free_all(context.temp_allocator)
}

@(test)
json_and_schema_are_strict :: proc(t: ^testing.T) {
	storage: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&storage) == nil)
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)

	value, ok := json_parse(`{ "z": [1.50, "é\u0001\/"], "a": {"c": null, "b": true} }`, arena)
	testing.expect(t, ok)
	testing.expect_value(t, json_text(value, false, arena), `{"z":[1.50,"é\u0001/"],"a":{"c":null,"b":true}}`)
	testing.expect_value(t, json_text(value, true, arena), `{"a":{"b":true,"c":null},"z":[1.50,"é\u0001/"]}`)
	for bad in ([]string{"", "{", `{"a":1,"a":2}`, "01", "1 2", `"\ud800"`, "[1,]", "nul"}) {
		_, accepted := json_parse(bad, arena)
		testing.expectf(t, !accepted, "accepted %q", bad)
	}

	judge :: proc(schema, answer: string, arena := context.allocator) -> Schema_Result {
		s, _ := json_parse(schema, arena)
		v, _ := json_parse(answer, arena)
		return schema_validate(s, v, arena)
	}
	object := `{"type":"object","required":["ok"],"properties":{"ok":{"type":"boolean"}},"additionalProperties":false}`
	testing.expect_value(t, judge(object, `{"ok":true}`, arena), Schema_Result.Accepted)
	testing.expect_value(t, judge(object, `{"ok":1}`, arena), Schema_Result.Rejected)
	testing.expect_value(t, judge(object, `{"ok":true,"more":1}`, arena), Schema_Result.Rejected)
	testing.expect_value(t, judge(object, `{}`, arena), Schema_Result.Rejected)
	testing.expect_value(t, judge(`{"pattern":"a"}`, `{}`, arena), Schema_Result.Unsupported)
	testing.expect_value(t, judge(`{"properties":{"x":{"$ref":"#"}}}`, `{}`, arena), Schema_Result.Unsupported)
}

@(test)
answer_schemas_follow_the_historical_subset :: proc(t: ^testing.T) {
	storage: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&storage) == nil)
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)

	Case :: struct {
		schema, answer: string,
		want:           Schema_Result,
	}
	for c in ([]Case{
		{`{"const":1}`, `1.0`, .Accepted},
		{`{"const":1}`, `1e0`, .Accepted},
		{`{"enum":[0]}`, `-0`, .Accepted},
		{`{"const":9007199254740993}`, `9007199254740992`, .Rejected},
		{`{"type":"integer"}`, `1.5e1`, .Accepted},
		{`{"type":"integer"}`, `1.5`, .Rejected},
		{`{"minimum":0.1}`, `0.10000000000000000001`, .Accepted},
		{`{"maximum":0.1}`, `0.10000000000000000001`, .Rejected},
		{`{"exclusiveMinimum":1}`, `1.0`, .Rejected},
		{`{"exclusiveMaximum":-1}`, `-1.5`, .Accepted},
		{`{"multipleOf":0.1}`, `0.3`, .Accepted},
		{`{"multipleOf":0.2}`, `0.3`, .Rejected},
		{`{"multipleOf":0}`, `1`, .Unsupported},
		{`{"type":["string","null"]}`, `null`, .Accepted},
		{`{"type":["string","null"]}`, `1`, .Rejected},
		{`{"type":["string","string"]}`, `"a"`, .Unsupported},
		{`{"$ref":"#/$defs/a~1b","$defs":{"a/b":{"type":"string"}}}`, `"x"`, .Accepted},
		{`{"$ref":"#/$defs/a~1b","$defs":{"a/b":{"type":"string"}}}`, `1`, .Rejected},
		{`{"$ref":"#/$defs/a~2"}`, `1`, .Unsupported},
		{`{"$ref":"other.json"}`, `1`, .Unsupported},
		{`{"$defs":{"a":{"$ref":"#/$defs/a"}}}`, `1`, .Unsupported},
		{`{"anyOf":[{"type":"string"},{"type":"number"}]}`, `1`, .Accepted},
		{`{"oneOf":[{"type":"integer"},{"type":"number"}]}`, `1`, .Rejected},
		{`{"allOf":[{"type":"string"},{"minLength":2}]}`, `"a"`, .Rejected},
		{`{"not":{"type":"string"}}`, `"a"`, .Rejected},
		{`{"if":{"type":"string"},"then":{"minLength":2},"else":{"minimum":5}}`, `4`, .Rejected},
		{`{"dependentRequired":{"a":["b"]}}`, `{"a":1}`, .Rejected},
		{`{"dependentSchemas":{"a":{"required":["b"]}}}`, `{"a":1,"b":2}`, .Accepted},
		{`{"propertyNames":{"maxLength":1}}`, `{"ab":1}`, .Rejected},
		{`{"maxProperties":1}`, `{"a":1,"b":2}`, .Rejected},
		{`{"prefixItems":[{"type":"string"}],"items":{"type":"number"}}`, `["a",1]`, .Accepted},
		{`{"prefixItems":[{"type":"string"}],"items":false}`, `["a",1]`, .Rejected},
		{`{"uniqueItems":true}`, `[1,1.0]`, .Rejected},
		{`{"contains":{"type":"string"},"maxContains":1}`, `["a","b"]`, .Rejected},
		{`{"contains":{"type":"string"},"minContains":0}`, `[1]`, .Accepted},
		{`{"patternProperties":{}}`, `{}`, .Unsupported},
		{`{"format":"date"}`, `"x"`, .Unsupported},
	}) {
		schema, ok := json_parse(c.schema, arena)
		testing.expectf(t, ok, "schema %s", c.schema)
		answer, parsed := json_parse(c.answer, arena)
		testing.expectf(t, parsed, "answer %s", c.answer)
		testing.expectf(t, schema_validate(schema, answer, arena) == c.want, "%s over %s is not %v", c.schema, c.answer, c.want)
	}
}

@(test)
every_guard_of_an_answer_refuses :: proc(t: ^testing.T) {
	good := Answer_Facts{sealed = true, listed = true, matches = 1, linked = true, waiting = true, version = 4, fence = 2}
	testing.expect_value(t, decide_answer(good), Verdict{effect = .Schedule, version = 5, fence = 2})

	refused :: proc(t: ^testing.T, f: Answer_Facts, want: Refusal, loc := #caller_location) {
		testing.expect_value(t, decide_answer(f), Verdict{refusal = want, version = f.version, fence = f.fence}, loc = loc)
	}
	f := good
	f.sealed = false
	refused(t, f, .Handover_Unavailable)
	f = good
	f.listed = false
	refused(t, f, .Questions_Missing)
	f = good
	f.matches = 0
	refused(t, f, .Question_Unknown)
	f.matches = 2
	refused(t, f, .Question_Duplicate)
	f = good
	f.schema = .Rejected
	refused(t, f, .Answer_Mismatch)
	f.schema = .Unsupported
	refused(t, f, .Schema_Unsupported)
	f = good
	f.linked = false
	refused(t, f, .Version_Conflict)
	f = good
	f.waiting = false
	refused(t, f, .Version_Conflict)
	f = good
	f.version = MAX_COUNTER
	refused(t, f, .Version_Overflow)
}

@(private = "file")
TYPED_TASK :: `{"fence":2,"unknown":1,"id":"t","intentId":"i","dependsOn":[],"title":"a","instruction":"b","completion":{"gates":[{"id":"g","stepId":"s","required":true}],"verification":[{"name":"v"}],"acceptance":[],"requiresHumanAccept":true},"guard":{"onViolation":"fail"},"director":{"deterministic":{"rerunOnAdapterFailure":true,"rerunOnNodeTimeout":true,"rerunOnInactivity":true,"recoverOnGateRejection":true,"handoverOnInactivity":false},"humanEscalation":{"escalateOnGuardViolation":true}},"trigger":{"kind":"manual"},"state":"needsDecision","version":3}`

@(test)
typed_records_keep_only_known_fields :: proc(t: ^testing.T) {
	storage: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&storage) == nil)
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)

	stored, ok := json_parse(TYPED_TASK, arena)
	testing.expect(t, ok)
	typed, decoded := decode_record(stored, .Task, arena)
	testing.expect(t, decoded)
	text := json_text(typed, false, arena)
	testing.expect(t, strings.has_prefix(text, `{"id":"t","intentId":"i","dependsOn":[],`))
	testing.expect(t, strings.has_suffix(text, `"state":"needsDecision","version":3,"fence":2}`))
	testing.expect(t, !strings.contains(text, "unknown"))

	Change :: struct {
		from, to: string,
	}
	for change in ([]Change{
		{`"title":"a",`, ``},
		{`"version":3`, `"version":3.0`},
		{`"version":3`, `"version":"3"`},
		{`"state":"needsDecision"`, `"state":"later"`},
		{`"kind":"manual"`, `"kind":"other"`},
		{`"required":true`, `"required":1`},
		{`"onViolation":"fail"`, `"onViolation":"ignore"`},
	}) {
		altered, _ := strings.replace(TYPED_TASK, change.from, change.to, 1, arena)
		value, parsed := json_parse(altered, arena)
		testing.expect(t, parsed)
		_, accepted := decode_record(value, .Task, arena)
		testing.expectf(t, !accepted, "accepted %q", change.to)
	}
}

@(test)
acceptance_requires_every_recorded_fact :: proc(t: ^testing.T) {
	storage: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&storage) == nil)
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)

	stored, _ := json_parse(TYPED_TASK, arena)
	task, _ := decode_record(stored, .Task, arena)
	PASSED :: `{"sessionStatus":"completed","gateResults":[{"gateId":"g","stepId":"s","stepExecutionId":"e","decision":"accepted","severityCounts":{"high":0,"medium":0,"low":0},"blockingFindings":[],"residualRisks":[],"diagnostics":[]}]}`
	outcome, ok := json_parse(PASSED, arena)
	testing.expect(t, ok)
	input := Acceptance_Input{
		task_id = "t", task = task, outcome = outcome,
		evidence = {`{"kind":"verification","payload":{"id":"v","outcome":"passed"}}`},
	}
	testing.expect(t, acceptance_clear(input, arena))

	failed := input
	failed.evidence = {input.evidence[0], `{"kind":"verification","payload":{"id":"v","outcome":"failed"}}`}
	testing.expect(t, !acceptance_clear(failed, arena))
	missing := input
	missing.evidence = nil
	testing.expect(t, !acceptance_clear(missing, arena))
	open := input
	open.findings = {{"f", `{"severity":"high","status":"open","gateId":"other"}`}}
	testing.expect(t, !acceptance_clear(open, arena))
	open.findings = {{"f", `{"severity":"high","status":"resolved","gateId":"g"}`}}
	testing.expect(t, acceptance_clear(open, arena))
	ungated := input
	ungated.outcome, _ = json_parse(`{"sessionStatus":"completed","gateResults":[]}`, arena)
	testing.expect(t, !acceptance_clear(ungated, arena))

	// Historical absence still requires a full, current, correctly identified outcome.
	edit :: proc(t: ^testing.T, text, from, to: string, arena: mem.Allocator) -> string {
		changed, replaced := strings.replace(text, from, to, 1, arena)
		testing.expect(t, replaced)
		return changed
	}
	check :: proc(t: ^testing.T, input: Acceptance_Input, want: bool, label: string) {
		storage: virtual.Arena
		if err := virtual.arena_init_growing(&storage); err != nil {
			testing.expectf(t, false, "arena: %v", err)
			return
		}
		defer virtual.arena_destroy(&storage)
		clear := acceptance_clear(input, virtual.arena_allocator(&storage))
		testing.expectf(t, clear == want, "%s: clearance %v", label, clear)
		facts := Facts{
			needs_decision = true, version = 3, expected = 3, fence = 2, superseded_by_fence = 2,
			reconciled = true, latest = true, accept_clear = clear,
		}
		expected := Verdict{refusal = .Completion_Unmet, version = 3, fence = 2}
		if want {expected = {effect = .Succeed, version = 4, fence = 2}}
		testing.expectf(t, decide(.Accept, facts) == expected, "%s: unexpected decision", label)
	}
	Change :: struct { from, to: string, }
	for change in ([]Change{
		{`"stepId":"s"`, `"stepId":"other"`},
		{`"stepId":"s"`, `"stepId":""`},
		{`"stepExecutionId":"e"`, `"stepExecutionId":""`},
		{`"gateId":"g"`, `"gateId":""`},
		{`"blockingFindings":[]`, `"blockingFindings":[],"blockingFindingCount":1`},
		{`"blockingFindings":[]`, `"blockingFindings":[],"blockingFindingCount":-1`},
		{`"blockingFindings":[]`, `"blockingFindings":[],"blockingFindingCount":"0"`},
		{`"decision":"accepted"`, `"decision":"needs_work"`},
		{`"decision":"accepted"`, `"decision":"skipped"`},
	}) {
		changed := input
		changed.outcome, ok = json_parse(edit(t, PASSED, change.from, change.to, arena), arena)
		testing.expect(t, ok)
		check(t, changed, false, change.to)
	}
	for field in ([]Change{{`"id":"g"`, `"id":""`}, {`"stepId":"s"`, `"stepId":""`}}) {
		declared := input
		// Supply an empty declaration via the typed representation to test the guard itself.
		raw, parsed := json_parse(edit(t, TYPED_TASK, field.from, field.to, arena), arena)
		testing.expect(t, parsed)
		declared.task = raw
		check(t, declared, false, field.from)
	}
	VERIFIED :: `{"kind":"verification","payload":{"id":"v","outcome":"passed"}}`
	RECORD :: `{"kind":"gate","payload":{"gateId":"g","stepId":"s","stepExecutionId":"e","decision":"accepted","blockingFindingCount":0}}`
	compact := input
	compact.evidence = {VERIFIED, RECORD}
	check(t, compact, true, "compact pass")
	ungated.evidence = compact.evidence
	check(t, ungated, false, "record without outcome")

	// A sound unrelated id neither overwrites g nor satisfies an additional required gate.
	other := edit(t, RECORD, `"gateId":"g"`, `"gateId":"h"`, arena)
	compact.evidence = {VERIFIED, RECORD, other}
	check(t, compact, true, "unrelated record")
	two := compact
	raw, parsed := json_parse(edit(t, TYPED_TASK, `"required":true}]`,
		`"required":true},{"id":"h","stepId":"s","required":true}]`, arena), arena)
	testing.expect(t, parsed)
	two.task, ok = decode_record(raw, .Task, arena)
	testing.expect(t, ok)
	check(t, two, false, "second required gate absent from outcome")
	result, found := json_get(outcome, "gateResults")
	testing.expect(t, found && len(result.items) == 1)
	second_text := edit(t, json_text(result.items[0], false, arena), `"gateId":"g"`, `"gateId":"h"`, arena)
	second, second_ok := json_parse(second_text, arena)
	testing.expect(t, second_ok)
	two_results := [2]Json{result.items[0], second}
	// This parsed outcome has gateResults at index 1.
	two_members := [2]Json{outcome.items[0], {kind = .Array, items = two_results[:]}}
	two.outcome.items = two_members[:]
	check(t, two, true, "two current required gates")

	rejected := result.items[0]
	reject_text := edit(t, json_text(rejected, false, arena), `"decision":"accepted"`, `"decision":"rejected"`, arena)
	rejected, ok = json_parse(reject_text, arena)
	testing.expect(t, ok)
	two_results = {result.items[0], rejected}
	two.task = task
	check(t, two, false, "later rejected outcome")
	two_results = {rejected, result.items[0]}
	check(t, two, true, "later accepted outcome")

	// Malformed optional history does not affect a task without a required gate.
	no_gate := input
	no_gate.task, ok = json_parse(edit(t, TYPED_TASK, `"required":true`, `"required":false`, arena), arena)
	testing.expect(t, ok)
	no_gate.evidence = {VERIFIED, `{"kind":"gate","payload":{}}`}
	check(t, no_gate, true, "no required gate")

	guarded_text, _ := strings.replace(TYPED_TASK, `"onViolation":"fail"`, `"onViolation":"fail","budget":{"maxTotalTokens":10}`, 1, arena)
	guarded_value, _ := json_parse(guarded_text, arena)
	guarded := input
	guarded.task, _ = decode_record(guarded_value, .Task, arena)
	testing.expect(t, !acceptance_clear(guarded, arena))
	usage, _ := json_parse(`{"executionId":"e","tokens":9}`, arena)
	guarded.current = {loaded = true, status = "completed", executions = {usage}}
	testing.expect(t, acceptance_clear(guarded, arena))
	spent, _ := json_parse(`{"executionId":"e","tokens":10}`, arena)
	guarded.current.executions = {spent}
	testing.expect(t, !acceptance_clear(guarded, arena))
}

@(test)
continuations_require_the_admitted_suffix :: proc(t: ^testing.T) {
	storage: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&storage) == nil)
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)

	PACKET :: `{"version":1,"contract":{"guardPolicy":{"onViolation":"fail"},"resumeStepId":"b","variables":{},"metadata":{},"remainingSteps":["b","c"],"continuation":{"schema":1,"metadata":{}}},"sinks":[],"digest":"","taskId":"t","fromAttemptId":"a","fromSessionId":"s","reason":{"kind":"operatorMove"},"workflow":{"workflowId":"w"}}`
	packet, ok := json_parse(PACKET, arena)
	testing.expect(t, ok)
	testing.expect(t, continuation_packet_ok(packet, arena))
	workflow, parsed := json_parse(`{"id":"w","nodes":[],"steps":[{"id":"a","nodeId":"a","transitions":[{"toStepId":"b"}]},{"id":"b","nodeId":"b","transitions":[{"toStepId":"c"}]},{"id":"c","nodeId":"c"}]}`, arena)
	testing.expect(t, parsed)
	testing.expect(t, continuation_graph_ok(workflow, packet, arena))

	Change :: struct {
		from, to: string,
	}
	for change in ([]Change{
		{`"variables":{}`, `"variables":{"a":1}`},
		{`"metadata":{},"remainingSteps"`, `"metadata":{"other":1},"remainingSteps"`},
		{`"schema":1`, `"schema":2`},
		{`"sinks":[]`, `"sinks":[{"kind":"store"}]`},
		{`"reason":{"kind":"operatorMove"}`, `"reason":{"kind":"other"}`},
		{`"workflowId":"w"`, `"workflowId":"w","extra":1`},
		{`"onViolation":"fail"`, `"onViolation":"fail","extra":1`},
	}) {
		altered, _ := strings.replace(PACKET, change.from, change.to, 1, arena)
		value, valid := json_parse(altered, arena)
		testing.expect(t, valid)
		testing.expectf(t, !continuation_packet_ok(value, arena), "accepted %q", change.to)
	}
	shorter, _ := strings.replace(PACKET, `"remainingSteps":["b","c"]`, `"remainingSteps":["b"]`, 1, arena)
	truncated, _ := json_parse(shorter, arena)
	testing.expect(t, !continuation_graph_ok(workflow, truncated, arena))
}

@(test)
compact_gates_and_history_guards_bind_the_latest_record :: proc(t: ^testing.T) {
	storage: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&storage) == nil)
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)

	VERIFIED :: `{"kind":"verification","payload":{"id":"v","outcome":"passed"}}`
	COMPACT :: `{"kind":"gate","payload":{"gateId":"g","stepId":"s","stepExecutionId":"e","decision":"accepted","blockingFindingCount":0}}`
	REJECTED :: `{"kind":"gate","payload":{"gateId":"g","stepId":"s","stepExecutionId":"r","decision":"rejected","severityCounts":{"high":1,"medium":0,"low":0},"blockingFindings":[{"id":"A","severity":"high","message":"m"}],"residualRisks":[],"diagnostics":[]}}`
	JUDGED :: `{"executionId":"e","stepId":"s","status":"completed","acceptedOutput":{"payload":{"loopGate":{"acceptance":{"met":true}}}}}`
	PASSED :: `{"sessionStatus":"completed","gateResults":[{"gateId":"g","stepId":"s","stepExecutionId":"e","decision":"accepted","severityCounts":{"high":0,"medium":0,"low":0},"blockingFindings":[],"residualRisks":[],"diagnostics":[]}]}`

	parsed :: proc(t: ^testing.T, text: string, arena := context.allocator, loc := #caller_location) -> Json {
		value, ok := json_parse(text, arena)
		testing.expect(t, ok, loc = loc)
		return value
	}
	typed_task :: proc(t: ^testing.T, from, to: string, arena := context.allocator, loc := #caller_location) -> Json {
		text, _ := strings.replace(TYPED_TASK, from, to, 1, arena)
		testing.expect(t, strings.contains(text, to), loc = loc)
		value, parsed_ok := json_parse(text, arena)
		testing.expect(t, parsed_ok, loc = loc)
		task, ok := decode_record(value, .Task, arena)
		testing.expect(t, ok, loc = loc)
		return task
	}

	// Declared acceptance needs the gate record of the latest accepted output.
	input := Acceptance_Input{
		task_id = "t",
		task = typed_task(t, `"acceptance":[]`, `"acceptance":[{"id":"c","statement":"s","gateIds":["g"]}]`, arena),
		outcome = parsed(t, PASSED, arena),
		evidence = {VERIFIED, COMPACT},
		current = {loaded = true, status = "completed", executions = {parsed(t, JUDGED, arena)}},
	}
	testing.expect(t, acceptance_clear(input, arena))

	ungated := input
	ungated.evidence = {VERIFIED}
	testing.expect(t, !acceptance_clear(ungated, arena))

	Change :: struct {
		from, to: string,
	}
	for change in ([]Change{
		{`"stepExecutionId":"e"`, `"stepExecutionId":"old"`},
		{`"stepId":"s"`, `"stepId":"other"`},
		{`"blockingFindingCount":0`, `"blockingFindingCount":1`},
		{`"blockingFindingCount":0`, `"blockingFindingCount":0,"acceptance":{"met":false}`},
	}) {
		altered, _ := strings.replace(COMPACT, change.from, change.to, 1, arena)
		changed := input
		changed.evidence = {VERIFIED, altered}
		testing.expectf(t, !acceptance_clear(changed, arena), "accepted %q", change.to)
	}
	corrupt := input
	corrupt.evidence = {VERIFIED, COMPACT, `{"kind":"gate","payload":{}}`}
	testing.expect(t, !acceptance_clear(corrupt, arena))

	unmet, _ := strings.replace(JUDGED, `"met":true`, `"met":false`, 1, arena)
	rejected := input
	rejected.current.executions = {parsed(t, unmet, arena)}
	testing.expect(t, !acceptance_clear(rejected, arena))
	newer, _ := strings.replace(JUDGED, `"executionId":"e"`, `"executionId":"f"`, 1, arena)
	stale := input
	stale.current.executions = {parsed(t, JUDGED, arena), parsed(t, newer, arena)}
	testing.expect(t, !acceptance_clear(stale, arena))

	// The latest rejection blocks the required gate even when convergence has room.
	other, _ := strings.replace(REJECTED, `"id":"A"`, `"id":"B"`, 1, arena)
	converging := input
	converging.task = typed_task(t, `"onViolation":"fail"`, `"onViolation":"fail","convergence":{"maxRepeatedFindingRounds":2}`, arena)
	histories := [3][]string{{REJECTED, other}, {REJECTED, REJECTED}, {REJECTED, COMPACT, REJECTED}}
	for history in histories {
		rows: [4]string
		rows[0] = VERIFIED
		copy(rows[1:], history)
		converging.evidence = rows[:1 + len(history)]
		testing.expect(t, !acceptance_clear(converging, arena))
	}

	// Keep those histories on optional g while a separate required gate passes.
	converging.task = typed_task(t, `"required":true}]`,
		`"required":false},{"id":"h","stepId":"check","required":true}]`, arena)
	guard_text, _ := strings.replace(json_text(converging.task, false, arena), `"onViolation":"fail"`,
		`"onViolation":"fail","convergence":{"maxRepeatedFindingRounds":2}`, 1, arena)
	converging.task = parsed(t, guard_text, arena)
	outcome_h, _ := strings.replace(PASSED, `"gateId":"g","stepId":"s"`, `"gateId":"h","stepId":"check"`, 1, arena)
	record_h, _ := strings.replace(COMPACT, `"gateId":"g","stepId":"s"`, `"gateId":"h","stepId":"check"`, 1, arena)
	converging.outcome = parsed(t, outcome_h, arena)
	for history, i in histories {
		rows: [5]string
		rows[0], rows[1] = VERIFIED, record_h
		copy(rows[2:], history)
		converging.evidence = rows[:2 + len(history)]
		testing.expectf(t, acceptance_clear(converging, arena) == (i != 1), "isolated convergence history %d", i)
	}

	// Bad latest records refuse even when an older compact pass remains.
	for suffix in ([]string{
		`{"kind":"gate","payloadRef":{"kind":"external","inline":{}}}`,
		`{"kind":"gate","payload":{"gateId":"","stepId":"s","stepExecutionId":"e","decision":"accepted","blockingFindingCount":0}}`,
		`{"kind":"gate","payload":{"gateId":"g","stepId":"s","stepExecutionId":"e","decision":"skipped","blockingFindingCount":0}}`,
		`{"kind":"gate","payload":{"gateId":"g","stepId":"s","stepExecutionId":"e","decision":"needs_work","blockingFindingCount":0}}`,
	}) {
		changed := input
		changed.evidence = {VERIFIED, COMPACT, suffix}
		testing.expectf(t, !acceptance_clear(changed, arena), "accepted %s", suffix)
	}
	corrupt.evidence = {VERIFIED, COMPACT, `{"kind":"gate","payload":{}}`, COMPACT}
	testing.expect(t, !acceptance_clear(corrupt, arena))
	oom_history(t, input, COMPACT)

	// The attempt budget binds a retryable failed session only.
	budgeted := input
	budgeted.task = typed_task(t, `"onViolation":"fail"`, `"onViolation":"fail","budget":{"maxAttempts":1}`, arena)
	testing.expect(t, acceptance_clear(budgeted, arena))
	budgeted.current.status, budgeted.current.failure_kind = "failed", "adapterFailure"
	testing.expect(t, !acceptance_clear(budgeted, arena))
	budgeted.current.failure_kind = "policyBlocked"
	testing.expect(t, acceptance_clear(budgeted, arena))
}

Ledger_Fault :: struct {
	backing: mem.Allocator,
	fail_at, attempts: int,
}

ledger_fault :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	fault := (^Ledger_Fault)(data)
	// Target the ledger's checked allocations. Shared JSON projection owns its own failure contract.
	if loc.procedure == "recorded" && (mode == .Alloc || mode == .Resize || mode == .Alloc_Non_Zeroed || mode == .Resize_Non_Zeroed) {
		at := fault.attempts
		fault.attempts += 1
		if at == fault.fail_at {return nil, .Out_Of_Memory}
	}
	return fault.backing.procedure(fault.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

oom_history :: proc(t: ^testing.T, base: Acceptance_Input, accepted: string) {
	// The ninth gate grows the dynamic array. Losing it would expose the older passes.
	rows: [10]string
	rows[0] = base.evidence[0]
	for i in 1..<len(rows) {rows[i] = accepted}
	input := base
	input.findings = {{"f", `{"severity":"high","status":"resolved"}`}}
	input.evidence = rows[:]
	run :: proc(t: ^testing.T, input: Acceptance_Input, fail_at: int) -> (bool, int) {
		storage: virtual.Arena
		if err := virtual.arena_init_growing(&storage); err != nil {
			testing.expectf(t, false, "arena: %v", err)
			return false, 0
		}
		defer virtual.arena_destroy(&storage)
		fault := Ledger_Fault{backing = virtual.arena_allocator(&storage), fail_at = fail_at}
		clear := acceptance_clear(input, mem.Allocator{ledger_fault, &fault})
		return clear, fault.attempts
	}
	clear, attempts := run(t, input, -1)
	testing.expect(t, clear && attempts >= 4)
	for at in 0..<attempts {
		admitted, reached := run(t, input, at)
		testing.expectf(t, !admitted && reached > at, "ledger allocation %d was not refused", at)
	}
	rows[len(rows)-1] = `{"kind":"gate","payload":{"gateId":"g","stepId":"s","stepExecutionId":"e","decision":"rejected","blockingFindingCount":0}}`
	clear, attempts = run(t, input, -1)
	testing.expect(t, !clear && attempts >= 4)
	for at in 0..<attempts {
		admitted, reached := run(t, input, at)
		testing.expectf(t, !admitted && reached > at, "ledger allocation %d uncovered an earlier pass", at)
	}
}
