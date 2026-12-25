#+test
package adapter

// Effect shell tests (design.md sections 6, 7 and 10): outcome mapping,
// cancellation, deadline, limits, escalation, violations, duplicates,
// ownership and diagnostics. Drivers are the Probe fake and Miko's scripted
// driver. Nothing contacts a provider.

import "core:mem"
import "core:testing"
import agent "../../vendor/miko/agent"

hello_events := [?]agent.Event{{kind = .TextDelta, text = "Hel"}, {kind = .TextDelta, text = "lo"}}

// --- success -------------------------------------------------------------------------------

@(test)
test_success_with_miko_scripted_driver :: proc(t: ^testing.T) {
	steps := [?]agent.Script_Step {
		{kind = .Emit, event = {kind = .TextDelta, text = "Hel"}},
		{kind = .Emit, event = {kind = .TextDelta, text = "lo"}},
		{kind = .Finish, result = {result_text = "Hello", stop_reason = "end_turn"}},
	}
	script := agent.Script{steps = steps[:]}
	r := valid_req()
	c := Collector{}
	out := run_step(
		agent.scripted_driver(&script),
		r.step,
		&r.auth,
		r.launch,
		Limits{},
		Clock{},
		collector_sink(&c),
		agent.Cancel{},
		context.allocator,
	)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.None)
	testing.expect_value(t, out.category, Category.None)
	testing.expect_value(t, out.evidence, ALL_EVIDENCE)
	testing.expect_value(t, out.result_text, "Hello")
	testing.expect_value(t, out.stop, Stop_Class.Completed)
	testing.expect_value(t, out.counts.opens, u32(1))
	testing.expect_value(t, out.counts.prompts, u32(1))
	testing.expect_value(t, out.counts.closes, u32(1))
	testing.expect_value(t, out.counts.events, u32(2))
	testing.expect_value(t, out.counts.stream_bytes, u64(5))
	testing.expect(t, out.turn_completed && !out.cleanup_failed && !out.unknown_outcome && !out.retry_safe, "flags")
	testing.expect_value(t, r.auth.state, Auth_State.Spent)
	testing.expect_value(t, script.opens, 1)
	testing.expect_value(t, script.prompts, 1)
	testing.expect_value(t, script.closes, 1)
	testing.expect(t, c.events >= 2, "the host sink saw the text")
	testing.expect_value(t, out.miko_kind, agent.Error_Kind.None)
}

@(test)
test_plan_received_by_the_driver :: proc(t: ^testing.T) {
	r := valid_req()
	r.step.model = "claude-test-1"
	r.step.system_prompt = "be brief"
	p := Probe{result = ok_result("ok")}
	out := run_probe(&p, &r)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.None)
	cfg := p.saw_config
	testing.expect_value(t, cfg.vendor, agent.Vendor.ClaudeCode)
	testing.expect_value(t, cfg.protocol_version, agent.AGENT_PROTOCOL_VERSION)
	testing.expect_value(t, cfg.model, "claude-test-1")
	testing.expect_value(t, cfg.system_prompt, "be brief")
	testing.expect_value(t, cfg.working_dir, "/tmp")
	testing.expect_value(t, cfg.executable, "/bin/claude")
	testing.expect_value(t, len(cfg.env), 2)
	testing.expect(t, cfg.arguments == nil && cfg.extra_env == nil, "no arguments, no extra environment")
	testing.expect(t, cfg.base_url == "" && cfg.provider_name == "" && cfg.api_key_env == "", "no provider overrides")
	testing.expect_value(t, cfg.effort, agent.Effort.Unset)
	testing.expect_value(t, cfg.tool_policy, agent.Tool_Policy.NoTools)
	testing.expect_value(t, cfg.permissions, agent.Permission_Mode.None)
	testing.expect(t, !cfg.web_search && !cfg.session_reuse && cfg.vendor_session_id == "", "no search, reuse or resume")
	testing.expect_value(t, cfg.retry.max_attempts, u32(1))
	testing.expect_value(t, cfg.retry.initial_delay_ms, u64(0))
	testing.expect_value(t, cfg.retry.max_delay_ms, u64(0))
	testing.expect_value(t, p.saw_input.prompt, "hello")
	testing.expect(t, p.saw_input.images == nil && p.saw_input.output_schema_json == "", "turn input is the prompt only")
	testing.expect_value(t, p.saw_input.effort_override, agent.Effort.Unset)
}

@(test)
test_usage_is_returned_only_on_success :: proc(t: ^testing.T) {
	r := valid_req()
	res := ok_result("ok")
	res.usage = agent.Usage{present = {.Input}, input_tokens = 3}
	p := Probe{result = res}
	out := run_probe(&p, &r)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.None)
	testing.expect_value(t, out.usage.input_tokens, u64(3))

	r2 := valid_req()
	res2 := ok_result("ok")
	res2.usage = agent.Usage{present = {.Input}, input_tokens = 3}
	res2.stop_reason = "max_tokens"
	p2 := Probe{result = res2}
	out2 := run_probe(&p2, &r2)
	defer free_step_outcome(&out2, context.allocator)
	testing.expect_value(t, out2.reason, Reason.Truncated)
	testing.expect_value(t, out2.usage, agent.Usage{})
	testing.expect_value(t, out2.result_text, "")
}

// --- mapping -----------------------------------------------------------------------------------

@(test)
test_open_failure_maps_every_miko_kind :: proc(t: ^testing.T) {
	for kind in agent.Error_Kind {
		if kind == .None {
			continue
		}
		r := valid_req()
		p := Probe{open_err = agent.Agent_Error{kind = kind, code = 42}}
		out := run_probe(&p, &r)
		want := expected_for_kind(kind)
		testing.expectf(t, out.reason == want, "open %v: got %v, want %v", kind, out.reason, want)
		testing.expect(t, out.reason != .Contract_Violation, "an open failure is not a contract violation")
		testing.expect_value(t, out.category, reason_category(out.reason))
		testing.expect_value(t, out.miko_kind, kind)
		testing.expect_value(t, out.code, i64(42))
		testing.expect_value(t, out.counts.opens, u32(1))
		testing.expect_value(t, out.counts.prompts, u32(0))
		testing.expect_value(t, out.counts.closes, u32(0))
		testing.expect_value(t, p.closes, 0)
		testing.expect(t, .Admitted in out.evidence && .Opened not_in out.evidence, "open evidence")
		testing.expect(t, !out.unknown_outcome && !out.turn_completed, "no prompt started")
		testing.expect_value(t, out.cleanup, Cleanup_State.Unobserved)
		testing.expect(t, !out.turn_ran, "no turn ran")
		free_step_outcome(&out, context.allocator)
	}
}

@(test)
test_prompt_failure_maps_every_miko_kind :: proc(t: ^testing.T) {
	for kind in agent.Error_Kind {
		if kind == .None {
			continue
		}
		r := valid_req()
		p := Probe{prompt_err = agent.Agent_Error{kind = kind, code = 7, retryable = true}}
		out := run_probe(&p, &r)
		want := expected_for_kind(kind)
		testing.expectf(t, out.reason == want, "prompt %v: got %v, want %v", kind, out.reason, want)
		testing.expect_value(t, out.miko_kind, kind)
		testing.expect_value(t, out.code, i64(7))
		testing.expect_value(t, out.counts.opens, u32(1))
		testing.expect_value(t, out.counts.prompts, u32(1))
		testing.expect_value(t, out.counts.closes, u32(1))
		testing.expect_value(t, p.prompts, 1) // no hidden retry
		testing.expect_value(t, p.closes, 1)
		testing.expect(t, !out.turn_completed, "the prompt failed")
		testing.expect(t, out.turn_ran && out.turn_kind == kind, "independent prompt evidence")
		testing.expect_value(t, out.cleanup, Cleanup_State.Succeeded)
		testing.expect_value(t, out.retry_safe, kind == .Transport) // retryable, known, no event accepted
		testing.expect(t, out.result_text == "", "no result on failure")
		free_step_outcome(&out, context.allocator)
	}
}

@(test)
test_unknown_outcome_and_retry_flags :: proc(t: ^testing.T) {
	r := valid_req()
	p := Probe{prompt_err = agent.Agent_Error{kind = .Process, unknown_outcome = true}}
	out := run_probe(&p, &r)
	testing.expect(t, out.unknown_outcome, "the driver said the outcome is unknown")
	testing.expect(t, !out.retry_safe, "never retry-safe after an unknown outcome")
	free_step_outcome(&out, context.allocator)

	r = valid_req()
	p = Probe{prompt_err = agent.Agent_Error{kind = .Transport, retryable = true}}
	out = run_probe(&p, &r)
	testing.expect(t, out.retry_safe && !out.unknown_outcome, "known retryable transport failure before any event")
	free_step_outcome(&out, context.allocator)

	r = valid_req()
	events := [?]agent.Event{{kind = .TextDelta, text = "partial"}}
	p = Probe{events = events[:], prompt_err = agent.Agent_Error{kind = .Transport, retryable = true}}
	out = run_probe(&p, &r)
	testing.expect_value(t, out.reason, Reason.Transport_Failed)
	testing.expect(t, !out.retry_safe, "an accepted event makes a retry unsafe")
	free_step_outcome(&out, context.allocator)

	// An unverified stop is unknown by definition.
	r = valid_req()
	res := ok_result("answer")
	res.stop_reason = ""
	p = Probe{result = res}
	out = run_probe(&p, &r)
	testing.expect_value(t, out.reason, Reason.Unverified)
	testing.expect(t, out.unknown_outcome && out.turn_completed, "completed work behind an unverified step")
	free_step_outcome(&out, context.allocator)
}

@(test)
test_stop_reasons :: proc(t: ^testing.T) {
	Row :: struct {
		stop: string,
		want: Reason,
		cls:  Stop_Class,
	}
	rows := [?]Row {
		{"end_turn", .None, .Completed},
		{"stop_sequence", .None, .Completed},
		{"max_tokens", .Truncated, .Truncated},
		{"refusal", .Refused, .Refused},
		{"tool_use", .Tool_Stop, .Tool},
		{"pause_turn", .Tool_Stop, .Tool},
		{"", .Unverified, .Absent},
		{"mystery", .Unverified, .Unrecognized},
		{"END_TURN", .Unverified, .Unrecognized},
	}
	for row in rows {
		r := valid_req()
		res := agent.Turn_Result{result_text = "answer", stop_reason = row.stop}
		p := Probe{result = res}
		out := run_probe(&p, &r)
		testing.expectf(t, out.reason == row.want, "stop %q: got %v", row.stop, out.reason)
		testing.expect_value(t, out.stop, row.cls)
		if row.want == .None {
			testing.expect_value(t, out.result_text, "answer")
		} else {
			testing.expect(t, out.result_text == "", "an incomplete turn exposes no text")
			testing.expect(t, .Stop_Ok not_in out.evidence, "no Stop_Ok without a recognized completion")
		}
		testing.expect(t, out.turn_completed, "the prompt itself returned")
		free_step_outcome(&out, context.allocator)
	}
}

@(test)
test_result_text_checks :: proc(t: ^testing.T) {
	r := valid_req()
	p := Probe{result = ok_result("  ")}
	out := run_probe(&p, &r)
	testing.expect_value(t, out.reason, Reason.Empty_Response)
	free_step_outcome(&out, context.allocator)

	r = valid_req()
	p = Probe{result = ok_result("\xff\xfe")}
	out = run_probe(&p, &r)
	testing.expect_value(t, out.reason, Reason.Invalid_Result)
	testing.expect_value(t, out.category, Category.Invalid_Output)
	testing.expect(t, out.result_text == "", "invalid text is not exposed")
	free_step_outcome(&out, context.allocator)
}

@(test)
test_close_failure_withholds_a_complete_result :: proc(t: ^testing.T) {
	r := valid_req()
	c := Collector{}
	p := Probe{result = ok_result("answer"), close_err = agent.Agent_Error{kind = .CloseTimeout, code = 9}}
	out := run_probe(&p, &r, collector_sink(&c))
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Cleanup_Failed)
	testing.expect(t, out.cleanup_failed && out.turn_completed, "close failed after a complete turn")
	testing.expect(t, out.result_text == "", "no result without a clean close")
	testing.expect(t, .Closed_Ok not_in out.evidence, "no Closed_Ok")
	testing.expect_value(t, out.counts.closes, u32(1))
	testing.expect_value(t, out.miko_kind, agent.Error_Kind.CloseTimeout)
	testing.expect_value(t, c.warnings, 1) // one warning, with the fixed literal
	testing.expect(t, !c.bad_text, "warning text is the fixed literal")
}

@(test)
test_open_none_with_nil_handle_is_a_protocol_failure :: proc(t: ^testing.T) {
	r := valid_req()
	p := Probe{open_nil = true}
	out := run_probe(&p, &r)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Protocol_Failed)
	testing.expect(t, .Opened not_in out.evidence, "Opened stays clear")
	testing.expect_value(t, out.counts.closes, u32(0))
	testing.expect_value(t, p.closes, 0)
	testing.expect_value(t, p.prompts, 0)
}

// --- cancellation -----------------------------------------------------------------------------

@(test)
test_cancel_before_dispatch :: proc(t: ^testing.T) {
	r := valid_req()
	p := Probe{cancel_flag = true}
	out := run_probe(&p, &r)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Cancelled)
	testing.expect_value(t, out.category, Category.Cancelled)
	testing.expect_value(t, p.opens, 0)
	testing.expect_value(t, r.auth.state, Auth_State.Spent)
}

@(test)
test_cancel_during_open_still_closes :: proc(t: ^testing.T) {
	r := valid_req()
	p := Probe{cancel_in_open = true, result = ok_result("never")}
	out := run_probe(&p, &r)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Cancelled)
	testing.expect_value(t, p.opens, 1)
	testing.expect_value(t, p.prompts, 0) // cancellation propagates: no prompt after the cause
	testing.expect_value(t, p.closes, 1) // join: the opened session is closed
	testing.expect_value(t, out.counts.closes, u32(1))
	testing.expect(t, !out.turn_completed, "no prompt ran")
}

@(test)
test_cancel_after_partial_output :: proc(t: ^testing.T) {
	r := valid_req()
	events := [?]agent.Event {
		{kind = .TextDelta, text = "a"},
		{kind = .TextDelta, text = "b"},
		{kind = .TextDelta, text = "c"},
		{kind = .TextDelta, text = "d"},
	}
	c := Collector{}
	p := Probe{events = events[:], cancel_after = 1, ignore_cancel = true, ignore_refusal = true, result = ok_result("abcd")}
	out := run_probe(&p, &r, collector_sink(&c))
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Cancelled)
	testing.expect_value(t, c.events, 1) // nothing reaches the sink after the cause
	// Event 2 passed the adapter before Miko saw the cancel; events 3 and 4 were late.
	testing.expect_value(t, out.counts.late_events, u32(2))
	testing.expect_value(t, out.counts.events, u32(2))
	testing.expect_value(t, out.counts.closes, u32(1))
	testing.expect(t, out.turn_completed, "the driver's prompt did return success")
	testing.expect(t, out.result_text == "", "a cancelled step exposes no text")
}

@(test)
test_cancel_after_prompt_success_wins :: proc(t: ^testing.T) {
	r := valid_req()
	p := Probe{result = ok_result("done"), cancel_at_end = true}
	out := run_probe(&p, &r)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Cancelled)
	testing.expect_value(t, out.stop, Stop_Class.Absent)
	testing.expect(t, out.turn_completed, "the turn had completed")
	testing.expect_value(t, out.counts.closes, u32(1))
	testing.expect(t, out.result_text == "", "cancellation seen before return wins")
	testing.expect(t, .No_Cause not_in out.evidence, "the cause is recorded")
}

@(test)
test_sink_returning_false_cancels :: proc(t: ^testing.T) {
	r := valid_req()
	c := Collector{refuse_at = 1}
	events := [?]agent.Event{{kind = .TextDelta, text = "a"}, {kind = .TextDelta, text = "b"}}
	p := Probe{events = events[:], result = ok_result("ab")}
	out := run_probe(&p, &r, collector_sink(&c))
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Sink_Closed)
	testing.expect_value(t, out.category, Category.Cancelled)
	testing.expect_value(t, c.events, 1)
	testing.expect_value(t, out.counts.delivered, u32(1))
	testing.expect_value(t, out.counts.closes, u32(1))
}

// --- deadline --------------------------------------------------------------------------------------

@(test)
test_deadline_during_a_delay :: proc(t: ^testing.T) {
	r := valid_req()
	r.limits = Limits{deadline_ms = 100}
	events := [?]agent.Event{{kind = .TextDelta, text = "a"}, {kind = .TextDelta, text = "b"}, {kind = .TextDelta, text = "c"}}
	p := Probe{now = 1000, tick_per_event = 60, events = events[:], result = ok_result("abc")}
	c := Collector{}
	out := run_probe(&p, &r, collector_sink(&c))
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Timed_Out)
	testing.expect_value(t, out.category, Category.Timeout)
	testing.expect_value(t, out.counts.closes, u32(1))
	// Two different things are counted. The caller's poll before event 2 saw 60 ms
	// and the deadline was 100 ms, so machine_event admitted event 2 (`events` is
	// 2). The driver's clock then reached 120 ms, Miko's own poll saw the crossed
	// deadline and refused event 2 before it reached the host: the host saw one.
	// Event 3 never came.
	testing.expect_value(t, out.counts.events, u32(2))
	testing.expect_value(t, p.emitted, 1) // Miko accepted one
	testing.expect_value(t, p.refused, 1) // and refused the one that crossed
	testing.expect_value(t, out.counts.delivered, u32(1))
	// The host sink received exactly "a": no late text, and nothing of the result.
	testing.expect_value(t, c.events, 1)
	testing.expect_value(t, c.text_bytes, 1)
	testing.expect_value(t, string(c.last_text[:c.last_len]), "a")
	testing.expect_value(t, out.result_text, "")
}

@(test)
test_deadline_after_a_successful_prompt_does_not_fail_it :: proc(t: ^testing.T) {
	r := valid_req()
	r.limits = Limits{deadline_ms = 100}
	// The clock jumps past the deadline as the prompt returns and again inside close.
	p := Probe{now = 1000, tick_at_end = 500, tick_in_close = 500, result = ok_result("done")}
	out := run_probe(&p, &r)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.None)
	testing.expect_value(t, out.result_text, "done")
	testing.expect_value(t, out.evidence, ALL_EVIDENCE)
}

@(test)
test_deadline_before_a_failed_prompt_returns :: proc(t: ^testing.T) {
	r := valid_req()
	r.limits = Limits{deadline_ms = 100}
	p := Probe{now = 1000, tick_at_end = 500, prompt_err = agent.Agent_Error{kind = .Process}}
	out := run_probe(&p, &r)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Timed_Out)
	testing.expect_value(t, out.miko_kind, agent.Error_Kind.Process)
	testing.expect_value(t, out.counts.closes, u32(1))
}

// S10, positive case on the production shell. The deadline is observed while the
// prompt runs; the driver ignores the cancellation and later reports success. The
// late success must neither erase the first cause nor expose a successful result.
@(test)
test_late_success_after_a_deadline_is_timed_out_and_withheld :: proc(t: ^testing.T) {
	r := valid_req()
	r.limits = Limits{deadline_ms = 100}
	events := [?]agent.Event{{kind = .TextDelta, text = "a"}, {kind = .TextDelta, text = "b"}}
	p := Probe {
		now            = 1000,
		tick_per_event = 120,
		events         = events[:],
		ignore_cancel  = true,
		ignore_refusal = true,
		result         = ok_result("late success"),
	}
	c := Collector{}
	out := run_probe(&p, &r, collector_sink(&c))
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Timed_Out)
	testing.expect_value(t, out.category, Category.Timeout)
	testing.expect_value(t, out.result_text, "") // withheld
	testing.expect(t, out.turn_completed, "the driver did report success")
	testing.expect(t, .Prompt_Ok in out.evidence, "prompt evidence is kept")
	testing.expect(t, .Closed_Ok in out.evidence, "the handle was closed")
	testing.expect(t, .No_Cause not_in out.evidence, "the first cause is not erased")
	testing.expect_value(t, out.counts.closes, u32(1))
	testing.expect_value(t, c.events, 0) // no late text reached the host sink
	testing.expect_value(t, c.text_bytes, 0)
	testing.expect_value(t, r.auth.state, Auth_State.Spent)
}

// --- limits -------------------------------------------------------------------------------------------

stream_limits :: proc() -> Limits {
	return Limits{max_result_bytes = 10, max_stream_bytes = 20, max_events = 3}
}

@(test)
test_stream_limit_boundaries :: proc(t: ^testing.T) {
	ten := "0123456789"
	r := valid_req()
	r.limits = stream_limits()
	exact := [?]agent.Event{{kind = .TextDelta, text = ten}, {kind = .TextDelta, text = ten}}
	p := Probe{events = exact[:], result = ok_result(ten)}
	out := run_probe(&p, &r)
	testing.expect_value(t, out.reason, Reason.None) // exactly the cap
	testing.expect_value(t, out.counts.stream_bytes, u64(20))
	free_step_outcome(&out, context.allocator)

	r = valid_req()
	r.limits = stream_limits()
	over := [?]agent.Event{{kind = .TextDelta, text = ten}, {kind = .TextDelta, text = ten}, {kind = .TextDelta, text = "x"}}
	p = Probe{events = over[:], result = ok_result(ten)}
	out = run_probe(&p, &r)
	testing.expect_value(t, out.reason, Reason.Output_Exceeded) // cap + 1
	testing.expect_value(t, out.category, Category.Invalid_Output)
	testing.expect(t, out.counts.stream_bytes <= 20, "retained bytes never pass the cap")
	testing.expect_value(t, out.counts.closes, u32(1))
	free_step_outcome(&out, context.allocator)
}

@(test)
test_event_count_boundaries :: proc(t: ^testing.T) {
	three := [?]agent.Event{{kind = .TextDelta, text = "a"}, {kind = .TextDelta, text = "b"}, {kind = .TextDelta, text = "c"}}
	r := valid_req()
	r.limits = stream_limits()
	p := Probe{events = three[:], result = ok_result("abc")}
	out := run_probe(&p, &r)
	testing.expect_value(t, out.reason, Reason.None)
	testing.expect_value(t, out.counts.events, u32(3))
	free_step_outcome(&out, context.allocator)

	four := [?]agent.Event {
		{kind = .TextDelta, text = "a"},
		{kind = .TextDelta, text = "b"},
		{kind = .TextDelta, text = "c"},
		{kind = .TextDelta, text = "d"},
	}
	r = valid_req()
	r.limits = stream_limits()
	p = Probe{events = four[:], result = ok_result("abcd")}
	out = run_probe(&p, &r)
	testing.expect_value(t, out.reason, Reason.Output_Exceeded)
	testing.expect_value(t, out.counts.events, u32(3))
	free_step_outcome(&out, context.allocator)
}

@(test)
test_result_size_boundaries :: proc(t: ^testing.T) {
	r := valid_req()
	r.limits = stream_limits()
	p := Probe{result = ok_result("0123456789")}
	out := run_probe(&p, &r)
	testing.expect_value(t, out.reason, Reason.None) // exactly the cap
	free_step_outcome(&out, context.allocator)

	r = valid_req()
	r.limits = stream_limits()
	p = Probe{result = ok_result("0123456789A")}
	out = run_probe(&p, &r)
	testing.expect_value(t, out.reason, Reason.Output_Exceeded) // cap + 1
	testing.expect(t, .Result_Ok not_in out.evidence, "no Result_Ok")
	testing.expect(t, out.result_text == "", "an oversized result is not exposed")
	free_step_outcome(&out, context.allocator)
}

@(test)
test_endless_stream_is_bounded :: proc(t: ^testing.T) {
	r := valid_req()
	r.limits = Limits{max_result_bytes = 10, max_stream_bytes = 20}
	p := Probe{forever = true, forever_text = "0123456789"}
	out := run_probe(&p, &r)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Output_Exceeded)
	testing.expect_value(t, out.counts.stream_bytes, u64(20))
	testing.expect_value(t, p.emitted, 2) // exactly the bytes Miko was asked to retain
	testing.expect_value(t, out.counts.closes, u32(1))
	testing.expect_value(t, p.closes, 1)
}

// --- escalation ----------------------------------------------------------------------------------------------

@(test)
test_permission_request_is_never_success :: proc(t: ^testing.T) {
	r := valid_req()
	c := Collector{}
	events := [?]agent.Event{{kind = .PermissionDenied, text = SECRET_TEXT}}
	// The driver ignores the refusal and still reports success.
	p := Probe{events = events[:], ignore_refusal = true, result = ok_result("fine")}
	out := run_probe(&p, &r, collector_sink(&c))
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Permission_Denied)
	testing.expect_value(t, out.category, Category.Policy_Blocked)
	testing.expect(t, out.result_text == "", "no text after a permission request")
	testing.expect_value(t, c.denials, 0) // the request never reaches Miko or the host
	testing.expect_value(t, out.counts.closes, u32(1))
}

SECRET_TEXT :: "rm -rf / " + MARKER

// --- violations ----------------------------------------------------------------------------------------------------

stub_core_leak :: proc(
	driver: agent.Driver,
	config: agent.Session_Config,
	input: agent.Turn_Input,
	sink: agent.Event_Sink,
	cancel: agent.Cancel,
	a: mem.Allocator,
) -> agent.Outcome {
	// A broken core: opens and returns without closing.
	_, _ = driver.open(driver.ctx, config, cancel, a)
	return agent.Outcome{}
}

stub_core_retry :: proc(
	driver: agent.Driver,
	config: agent.Session_Config,
	input: agent.Turn_Input,
	sink: agent.Event_Sink,
	cancel: agent.Cancel,
	a: mem.Allocator,
) -> agent.Outcome {
	// A broken core that prompts twice and closes twice.
	handle, _ := driver.open(driver.ctx, config, cancel, a)
	_, _ = driver.prompt(handle, input, 1, sink, cancel, a)
	_, _ = driver.prompt(handle, input, 2, sink, cancel, a)
	_ = driver.close(handle, a)
	_ = driver.close(handle, a)
	return agent.Outcome{attempts = 2}
}

stub_core_late_event :: proc(
	driver: agent.Driver,
	config: agent.Session_Config,
	input: agent.Turn_Input,
	sink: agent.Event_Sink,
	cancel: agent.Cancel,
	a: mem.Allocator,
) -> agent.Outcome {
	// A broken driver that emits after its prompt returned.
	handle, _ := driver.open(driver.ctx, config, cancel, a)
	_, _ = driver.prompt(handle, input, 1, sink, cancel, a)
	// Both the wrapper and its probe are still alive until this stub returns.
	r := (^Run)(handle)
	late := (^Probe)(r.inner_handle).saved_sink
	_ = late.emit(late.ctx, agent.Event{kind = .TextDelta, text = "late"})
	_ = driver.close(handle, a)
	return agent.Outcome{attempts = 1}
}

run_stub :: proc(core: Core_Proc, p: ^Probe, r: ^Req) -> Step_Outcome {
	return run_step_core(
		core,
		probe_driver(p),
		r.step,
		&r.auth,
		r.launch,
		r.limits,
		Clock{ctx = p, now_ms = probe_now},
		agent.Event_Sink{},
		agent.Cancel{ctx = p, requested = probe_cancelled},
		context.allocator,
	)
}

@(test)
test_core_that_skips_close_is_recovered :: proc(t: ^testing.T) {
	r := valid_req()
	p := Probe{result = ok_result("x")}
	out := run_stub(stub_core_leak, &p, &r)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Contract_Violation)
	testing.expect_value(t, out.category, Category.Internal)
	testing.expect_value(t, p.closes, 1) // cleanup does not depend on Miko
	testing.expect_value(t, out.counts.closes, u32(1))
	testing.expect(t, .No_Violation not_in out.evidence, "violation recorded")
	testing.expect_value(t, r.auth.state, Auth_State.Spent)
}

@(test)
test_retry_and_double_close_are_refused :: proc(t: ^testing.T) {
	r := valid_req()
	p := Probe{result = ok_result("x")}
	out := run_stub(stub_core_retry, &p, &r)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Contract_Violation)
	testing.expect_value(t, p.prompts, 1) // the second prompt never reaches the driver
	testing.expect_value(t, p.closes, 1) // nor the second close
	testing.expect_value(t, out.counts.prompts, u32(1))
	testing.expect_value(t, out.counts.closes, u32(1))
}

@(test)
test_event_outside_the_prompt_is_a_violation :: proc(t: ^testing.T) {
	r := valid_req()
	p := Probe{result = ok_result("x")}
	out := run_stub(stub_core_late_event, &p, &r)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Contract_Violation)
	testing.expect_value(t, out.counts.late_events, u32(1))
	testing.expect_value(t, out.counts.events, u32(0))
	testing.expect_value(t, p.closes, 1)
}

// --- duplicates ----------------------------------------------------------------------------------------------------------

reenter_call :: proc(c: ^Collector) {
	c.reenter_result = run_probe(c.reenter_probe, c.reenter_req)
}

@(test)
test_second_dispatch_with_the_same_authorization :: proc(t: ^testing.T) {
	r := valid_req()
	p := Probe{result = ok_result("one")}
	out := run_probe(&p, &r)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.None)

	p2 := Probe{result = ok_result("two")}
	out2 := run_probe(&p2, &r)
	defer free_step_outcome(&out2, context.allocator)
	testing.expect_value(t, out2.reason, Reason.Duplicate_Dispatch)
	testing.expect_value(t, out2.category, Category.Policy_Blocked)
	testing.expect_value(t, p2.opens + p2.prompts + p2.closes, 0)
	testing.expect_value(t, r.auth.state, Auth_State.Spent)
	testing.expect(t, out2.result_text == "", "no text from a duplicate")
}

@(test)
test_reentrant_dispatch_from_the_sink :: proc(t: ^testing.T) {
	r := valid_req()
	events := [?]agent.Event{{kind = .TextDelta, text = "a"}}
	p := Probe{events = events[:], result = ok_result("a")}
	p2 := Probe{result = ok_result("inner")}
	c := Collector{reenter = reenter_call, reenter_req = &r, reenter_probe = &p2}
	out := run_probe(&p, &r, collector_sink(&c))
	defer free_step_outcome(&out, context.allocator)
	defer free_step_outcome(&c.reenter_result, context.allocator)
	testing.expect_value(t, c.reenter_result.reason, Reason.Duplicate_Dispatch)
	testing.expect_value(t, p2.opens, 0)
	testing.expect_value(t, out.reason, Reason.None)
	testing.expect_value(t, r.auth.state, Auth_State.Spent)
}

// Reentry through the two caller callbacks that run before admission (the clock
// and the host cancel poll). All state lives in this struct on the test's stack;
// no package-level variable holds a pointer to it.
Reentry :: struct {
	req:          ^Req, // the one Authorization shared by outer and nested calls
	outer:        ^Probe,
	nest:         Probe, // the nested call's driver; must stay untouched
	nest_reads:   int, // nested clock reads: a duplicate must make none
	nest_polls:   int, // nested cancel polls: a duplicate must make none
	calls:        int,
	seen:         Auth_State, // the authorization as the callback found it
	seen_after:   Auth_State, // and after the nested call returned
	result:       Step_Outcome,
	cancel_outer: bool, // the outer host cancel is requested from the first callback on
}

reentry_nested_now :: proc(ctx: rawptr) -> u64 {
	(^Reentry)(ctx).nest_reads += 1
	return 0
}

reentry_nested_poll :: proc(ctx: rawptr) -> bool {
	(^Reentry)(ctx).nest_polls += 1
	return false
}

// One nested dispatch with the very same Authorization, on the first call only.
reentry_dispatch :: proc(e: ^Reentry) {
	e.calls += 1
	if e.calls != 1 {
		return
	}
	e.seen = e.req.auth.state
	e.nest.result = ok_result("inner")
	e.result = run_step(
		probe_driver(&e.nest),
		e.req.step,
		&e.req.auth,
		e.req.launch,
		e.req.limits,
		Clock{ctx = e, now_ms = reentry_nested_now},
		agent.Event_Sink{},
		agent.Cancel{ctx = e, requested = reentry_nested_poll},
		context.allocator,
	)
	e.seen_after = e.req.auth.state
	if e.cancel_outer {
		e.outer.cancel_flag = true
	}
}

reentry_clock :: proc(ctx: rawptr) -> u64 {
	e := (^Reentry)(ctx)
	reentry_dispatch(e)
	return e.outer.now
}

reentry_cancel :: proc(ctx: rawptr) -> bool {
	e := (^Reentry)(ctx)
	reentry_dispatch(e)
	return e.outer.cancel_flag
}

// Runs the outer step with the callback under test re-entering. `in_clock`
// selects the clock, otherwise the pre-admission cancel poll.
run_reentrant :: proc(e: ^Reentry, p: ^Probe, r: ^Req, in_clock: bool) -> Step_Outcome {
	e.req = r
	e.outer = p
	clock := Clock{ctx = p, now_ms = probe_now}
	cancel := agent.Cancel{ctx = p, requested = probe_cancelled}
	if in_clock {
		clock = Clock{ctx = e, now_ms = reentry_clock}
	} else {
		cancel = agent.Cancel{ctx = e, requested = reentry_cancel}
	}
	return run_step(probe_driver(p), r.step, &r.auth, r.launch, r.limits, clock, agent.Event_Sink{}, cancel, context.allocator)
}

expect_nested_refused :: proc(t: ^testing.T, e: ^Reentry) {
	testing.expect_value(t, e.calls >= 1, true)
	testing.expect_value(t, e.seen, Auth_State.In_Flight) // reserved before the callback ran
	testing.expect_value(t, e.seen_after, Auth_State.In_Flight) // the nested call did not alter it
	testing.expect_value(t, e.result.reason, Reason.Duplicate_Dispatch)
	testing.expect_value(t, e.nest.opens + e.nest.prompts + e.nest.closes, 0) // no driver
	testing.expect_value(t, e.nest_reads, 0) // an untrusted callback is never invoked
	testing.expect_value(t, e.nest_polls, 0)
	testing.expect_value(t, e.result.counts.opens + e.result.counts.prompts + e.result.counts.closes, u32(0))
}

@(test)
test_reentrant_clock_and_cancel_launch_nothing :: proc(t: ^testing.T) {
	for in_clock in ([?]bool{true, false}) {
		for cancel_outer in ([?]bool{false, true}) {
			r := valid_req()
			events := [?]agent.Event{{kind = .TextDelta, text = "a"}}
			p := Probe{events = events[:], result = ok_result("outer")}
			e := Reentry{cancel_outer = cancel_outer}
			out := run_reentrant(&e, &p, &r, in_clock)
			expect_nested_refused(t, &e)
			// The outer disposition is exactly what it would be without reentry.
			if cancel_outer {
				testing.expect_value(t, out.reason, Reason.Cancelled)
				testing.expect_value(t, p.opens + p.prompts + p.closes, 0)
				testing.expect_value(t, out.result_text, "")
			} else {
				testing.expect_value(t, out.reason, Reason.None)
				testing.expect_value(t, out.result_text, "outer")
				testing.expect_value(t, p.opens, 1)
				testing.expect_value(t, p.prompts, 1)
				testing.expect_value(t, p.closes, 1)
				testing.expect_value(t, out.evidence, ALL_EVIDENCE)
			}
			testing.expect_value(t, r.auth.state, Auth_State.Spent)
			free_step_outcome(&out, context.allocator)
			free_step_outcome(&e.result, context.allocator)
		}
	}
}

@(test)
test_duplicate_invokes_no_callback :: proc(t: ^testing.T) {
	states := [?]Auth_State{.In_Flight, .Spent}
	for state in states {
		r := valid_req()
		r.auth.state = state
		p := Probe{result = ok_result("x")}
		e := Reentry{}
		out := run_reentrant(&e, &p, &r, true)
		testing.expect_value(t, out.reason, Reason.Duplicate_Dispatch)
		testing.expect_value(t, e.calls, 0) // the clock was never read
		out2 := run_reentrant(&e, &p, &r, false)
		testing.expect_value(t, out2.reason, Reason.Duplicate_Dispatch)
		testing.expect_value(t, e.calls, 0) // nor was the cancel poll
		testing.expect_value(t, p.clock_reads, 0)
		testing.expect_value(t, r.auth.state, state)
		free_step_outcome(&out, context.allocator)
		free_step_outcome(&out2, context.allocator)
	}
}

@(test)
test_non_fresh_authorization_is_never_refreshed :: proc(t: ^testing.T) {
	states := [?]Auth_State{.In_Flight, .Spent}
	for state in states {
		r := valid_req()
		r.auth.state = state
		p := Probe{result = ok_result("x")}
		out := run_probe(&p, &r)
		testing.expect_value(t, out.reason, Reason.Duplicate_Dispatch)
		testing.expect_value(t, r.auth.state, state) // unchanged
		testing.expect_value(t, p.opens, 0)
		free_step_outcome(&out, context.allocator)
	}
}

// --- ownership ----------------------------------------------------------------------------------------------------------------

run_under_panic_allocator :: proc(a: mem.Allocator, p: ^Probe, r: ^Req, sink: agent.Event_Sink) -> Step_Outcome {
	context.allocator = mem.panic_allocator()
	context.temp_allocator = mem.panic_allocator()
	r.driver = probe_driver(p)
	return run_step(
		r.driver,
		r.step,
		&r.auth,
		r.launch,
		r.limits,
		Clock{ctx = p, now_ms = probe_now},
		sink,
		agent.Cancel{ctx = p, requested = probe_cancelled},
		a,
	)
}

@(test)
test_adapter_uses_only_the_given_allocator :: proc(t: ^testing.T) {
	// The adapter's own paths (admission, wrappers, sinks, outcome) call no
	// implicit allocator. Miko allocates from `a`, which is the tracking allocator.
	a := context.allocator
	r := valid_req()
	c := Collector{}
	p := Probe{events = hello_events[:], result = ok_result("Hello")}
	out := run_under_panic_allocator(a, &p, &r, collector_sink(&c))
	defer free_step_outcome(&out, a)
	testing.expect_value(t, out.reason, Reason.None)
	testing.expect_value(t, out.result_text, "Hello")

	// And a refusal allocates nothing at all.
	r2 := valid_req()
	r2.step.tools = .WebSearch
	p2 := Probe{}
	out2 := run_under_panic_allocator(a, &p2, &r2, agent.Event_Sink{})
	testing.expect_value(t, out2.reason, Reason.Tools_Unavailable)
}

@(test)
test_allocation_failure_at_every_point :: proc(t: ^testing.T) {
	for n in 0 ..< 80 {
		fa := Fail_Alloc{backing = context.allocator, fail_from = n}
		a := fail_allocator(&fa)
		r := valid_req()
		p := Probe{events = hello_events[:], result = ok_result("Hello")}
		r.driver = probe_driver(&p)
		out := run_step(
			r.driver,
			r.step,
			&r.auth,
			r.launch,
			r.limits,
			Clock{ctx = &p, now_ms = probe_now},
			agent.Event_Sink{},
			agent.Cancel{ctx = &p, requested = probe_cancelled},
			a,
		)
		if out.reason == .None {
			testing.expect_value(t, out.result_text, "Hello")
		} else {
			testing.expect(t, out.result_text == "", "no text without success")
		}
		// F6: nothing here is a genuine driver cancellation, so a local allocation
		// failure must never be reported as one.
		testing.expectf(t, out.reason != .Driver_Cancelled, "fail_from=%v reason=%v", n, out.reason)
		if out.reason == .Out_Of_Memory {
			testing.expect_value(t, out.category, Category.Internal)
			testing.expect_value(t, out.miko_kind, agent.Error_Kind.OutOfMemory)
		}
		if n <= 2 {
			testing.expectf(t, out.reason == .Out_Of_Memory, "fail_from=%v reason=%v kind=%v", n, out.reason, out.miko_kind)
		}
		testing.expect_value(t, p.closes, p.opens) // join, even when memory runs out
		testing.expect_value(t, r.auth.state, Auth_State.Spent)
		free_step_outcome(&out, a)
	}
}

@(test)
test_outcome_does_not_alias_inputs :: proc(t: ^testing.T) {
	buf := make([]u8, 5)
	defer delete(buf)
	copy(buf, "Hello")
	r := valid_req()
	p := Probe{result = ok_result(string(buf))}
	out := run_probe(&p, &r)
	defer free_step_outcome(&out, context.allocator)
	for i in 0 ..< len(buf) {
		buf[i] = 'X' // the driver's own buffer changes after return
	}
	testing.expect_value(t, out.reason, Reason.None)
	testing.expect_value(t, out.result_text, "Hello")
}

@(test)
test_free_step_outcome_is_idempotent :: proc(t: ^testing.T) {
	out := Step_Outcome{}
	free_step_outcome(&out, context.allocator) // a zero value is a no-op
	r := valid_req()
	p := Probe{result = ok_result("Hello")}
	out = run_probe(&p, &r)
	free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.result_text, "")
	free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.None)
}

// --- diagnostics ----------------------------------------------------------------------------------------------------------------

@(test)
test_no_marker_reaches_any_outcome_field_or_warning :: proc(t: ^testing.T) {
	env := [?]agent.Env_Entry{{"PATH", "/usr/bin"}, {"HOME", "/home/" + MARKER}}
	scenarios := [?]Probe {
		{open_err = agent.Agent_Error{kind = .Process, code = 2, message = MARKER}},
		{prompt_err = agent.Agent_Error{kind = .Transport, code = 3, message = MARKER}},
		{result = ok_result("fine"), close_err = agent.Agent_Error{kind = .CloseTimeout, message = MARKER}},
		{result = ok_result("fine")},
	}
	for scenario in scenarios {
		r := valid_req()
		r.step.prompt = "prompt " + MARKER
		r.step.system_prompt = "system " + MARKER
		r.step.model = MARKER
		r.launch.executable = "/opt/" + MARKER + "/claude"
		r.launch.working_dir = "/work/" + MARKER
		r.launch.env = env[:]
		p := scenario
		c := Collector{}
		out := run_probe(&p, &r, collector_sink(&c))
		testing.expect(t, !c.marker_seen, "no marker in any event text")
		testing.expect(t, !c.bad_text, "warnings carry the fixed literal")
		// The only string a Step_Outcome owns is result_text, and it carries no input text.
		testing.expect_value(t, out.result_text == MARKER, false)
		testing.expect(t, len(reason_message(out.reason)) > 0, "a fixed message exists")
		free_step_outcome(&out, context.allocator)
	}
}

@(test)
test_codex_admission_and_sink_refusal :: proc(t: ^testing.T) {
 r := valid_req()
 env := [?]agent.Env_Entry{{"HOME", "/tmp/home"}, {"CODEX_HOME", "/tmp/home"}}
 r.step.route = .Codex
 r.step.model = "gpt-test-1"
 r.launch.trusted_profile = true
 r.launch.env = env[:]
 testing.expect_value(t, req_reason(&r), Reason.Authorization_Mismatch)
 r.auth = authorize(test_identity(), .Codex, .Deny_All)
 testing.expect_value(t, req_reason(&r), Reason.None)
 r.limits = Limits{deadline_ms = MAX_DEADLINE_MS + 1}
 testing.expect_value(t, req_reason(&r), Reason.Invalid_Limits)
 r.limits = {}
 c := Collector{refuse_at = 1}
 events := [?]agent.Event{{kind = .TextDelta, text = "a"}}
 p := Probe{events = events[:], result = ok_result("a")}
 out := run_probe(&p, &r, collector_sink(&c))
 defer free_step_outcome(&out, context.allocator)
 testing.expect_value(t, out.reason, Reason.Sink_Closed)
 testing.expect_value(t, p.closes, 1)
}

@(test)
test_prompt_and_close_diagnostics_are_independent :: proc(t: ^testing.T) {
	r := valid_req()
	p := Probe{prompt_err = agent.Agent_Error{kind = .Process, code = 7, unknown_outcome = true}, close_err = agent.Agent_Error{kind = .CloseTimeout, code = 9}}
	out := run_probe(&p, &r)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.miko_kind, agent.Error_Kind.Process)
	testing.expect_value(t, out.code, i64(7))
	testing.expect(t, out.turn_ran && out.unknown_outcome, "prompt evidence retained")
	testing.expect_value(t, out.cleanup, Cleanup_State.Failed)
	testing.expect_value(t, out.cleanup_kind, agent.Error_Kind.CloseTimeout)
	testing.expect_value(t, out.cleanup_code, i64(9))
}

@(test)
test_codex_prompt_and_close_failures_preserve_both_diagnostics :: proc(t: ^testing.T) {
	r := valid_req()
	env := [?]agent.Env_Entry{{"HOME", "/tmp/home"}, {"CODEX_HOME", "/tmp/home"}}
	r.step.route = .Codex
	r.step.model = "gpt-test-1"
	r.launch.trusted_profile = true
	r.launch.env = env[:]
	r.auth = authorize(test_identity(), .Codex, .Deny_All)
	p := Probe{prompt_err = agent.Agent_Error{kind = .Process, code = 7, unknown_outcome = true}, close_err = agent.Agent_Error{kind = .CloseTimeout, code = 9}}
	out := run_probe(&p, &r)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.miko_kind, agent.Error_Kind.Process)
	testing.expect_value(t, out.code, i64(7))
	testing.expect(t, out.turn_ran && out.unknown_outcome, "prompt failure retained")
	testing.expect_value(t, out.cleanup, Cleanup_State.Failed)
	testing.expect_value(t, out.cleanup_kind, agent.Error_Kind.CloseTimeout)
	testing.expect_value(t, out.cleanup_code, i64(9))
}

@(test)
test_codex_driver_boundary_stop_precedence :: proc(t: ^testing.T) {
	env := [?]agent.Env_Entry{{"HOME", "/tmp/home"}, {"CODEX_HOME", "/tmp/home"}}
	for opening in ([?]bool{true, false}) {
		for deadline in ([?]bool{true, false}) {
			for final_poll in ([?]bool{true, false}) {
				r := valid_req()
				r.step.route = .Codex
				r.step.model = "gpt-test-1"
				r.launch.trusted_profile = true
				r.launch.env = env[:]
				r.auth = authorize(test_identity(), .Codex, .Deny_All)
				r.limits = Limits{deadline_ms = 100}
				p := Probe{}
				if opening {
					p.open_err = agent.Agent_Error{kind = .Process, code = 17}
					p.final_open_poll = final_poll
					if deadline { p.tick_in_open = 101 } else { p.cancel_in_open = true }
				} else {
					p.prompt_err = agent.Agent_Error{kind = .Process, code = 17, unknown_outcome = true}
					p.final_prompt_poll = final_poll
					if deadline { p.tick_at_end = 101 } else { p.cancel_at_end = true }
				}
				out := run_probe(&p, &r)
				if !opening && deadline && !final_poll {
					// Prompt return after an expired deadline settles as Timed_Out (design §6, T3).
					testing.expect_value(t, out.reason, Reason.Timed_Out)
					testing.expect_value(t, out.miko_kind, agent.Error_Kind.Process)
					testing.expect_value(t, out.code, i64(17))
					testing.expect_value(t, out.turn_ran, true)
					testing.expect_value(t, out.unknown_outcome, true)
				} else if final_poll {
					if deadline { testing.expect_value(t, out.reason, Reason.Timed_Out) } else { testing.expect_value(t, out.reason, Reason.Cancelled) }
				} else {
					testing.expect_value(t, out.reason, Reason.Process_Failed)
					testing.expect_value(t, out.miko_kind, agent.Error_Kind.Process)
					testing.expect_value(t, out.code, i64(17))
					testing.expect_value(t, out.turn_ran, !opening)
					testing.expect_value(t, out.unknown_outcome, !opening)
				}
				testing.expect_value(t, p.opens, 1)
				if opening { testing.expect_value(t, p.closes, 0) } else { testing.expect_value(t, p.closes, 1) }
				free_step_outcome(&out, context.allocator)
			}
		}
	}
}

@(test)
test_codex_success_verification_and_cleanup_settlement :: proc(t: ^testing.T) {
	env := [?]agent.Env_Entry{{"HOME", "/tmp/home"}, {"CODEX_HOME", "/tmp/home"}}
	for scenario in 0..<3 {
		r := valid_req()
		r.step.route = .Codex
		r.step.model = "gpt-test-1"
		r.launch.trusted_profile = true
		r.launch.env = env[:]
		r.auth = authorize(test_identity(), .Codex, .Deny_All)
		p := Probe{result = ok_result("answer"), cancel_in_close = true}
		if scenario == 0 {
			p.result = ok_result("  ")
		} else if scenario == 1 {
			p.close_err = agent.Agent_Error{kind = .CloseTimeout, code = 9}
		}
		out := run_probe(&p, &r)
		if scenario == 0 {
			testing.expect_value(t, out.reason, Reason.Empty_Response)
			testing.expect_value(t, out.cleanup, Cleanup_State.Succeeded)
		} else if scenario == 1 {
			testing.expect_value(t, out.reason, Reason.Cleanup_Failed)
			testing.expect_value(t, out.cleanup, Cleanup_State.Failed)
			testing.expect_value(t, out.cleanup_code, i64(9))
		} else {
			testing.expect_value(t, out.reason, Reason.Cancelled)
			testing.expect_value(t, out.cleanup, Cleanup_State.Succeeded)
		}
		testing.expect(t, out.turn_ran && out.turn_completed && !out.unknown_outcome, "known completed turn")
		testing.expect_value(t, out.result_text, "")
		testing.expect_value(t, p.closes, 1)
		free_step_outcome(&out, context.allocator)
	}
}

@(test)
test_codex_output_limit_settlement :: proc(t: ^testing.T) {
	env := [?]agent.Env_Entry{{"HOME", "/tmp/home"}, {"CODEX_HOME", "/tmp/home"}}
	for oversized in ([?]bool{false, true}) {
		r := valid_req()
		r.step.route = .Codex
		r.step.model = "gpt-test-1"
		r.launch.trusted_profile = true
		r.launch.env = env[:]
		r.auth = authorize(test_identity(), .Codex, .Deny_All)
		r.limits = stream_limits()
		text := "0123456789A" if oversized else "0123456789"
		p := Probe{result = ok_result(text)}
		out := run_probe(&p, &r)
		if oversized {
			testing.expect_value(t, out.reason, Reason.Output_Exceeded)
			testing.expect_value(t, out.result_text, "")
		} else {
			testing.expect_value(t, out.reason, Reason.None)
			testing.expect_value(t, out.result_text, text)
		}
		testing.expect_value(t, out.cleanup, Cleanup_State.Succeeded)
		testing.expect_value(t, p.closes, 1)
		free_step_outcome(&out, context.allocator)
	}
}

@(test)
test_codex_known_cancel_with_cleanup_failure :: proc(t: ^testing.T) {
	r := valid_req()
	env := [?]agent.Env_Entry{{"HOME", "/tmp/home"}, {"CODEX_HOME", "/tmp/home"}}
	r.step.route = .Codex
	r.step.model = "gpt-test-1"
	r.launch.trusted_profile = true
	r.launch.env = env[:]
	r.auth = authorize(test_identity(), .Codex, .Deny_All)
	p := Probe{prompt_err = agent.Agent_Error{kind = .Cancelled}, close_err = agent.Agent_Error{kind = .CloseTimeout, code = 9}}
	out := run_probe(&p, &r)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Cancelled)
	testing.expect(t, out.turn_ran && !out.unknown_outcome, "known cancelled turn")
	testing.expect_value(t, out.cleanup, Cleanup_State.Failed)
	testing.expect_value(t, out.cleanup_code, i64(9))
	testing.expect_value(t, out.result_text, "")
	testing.expect_value(t, p.closes, 1)
}

@(test)
test_codex_known_failed_turn_with_cleanup_failure :: proc(t: ^testing.T) {
	r := valid_req()
	env := [?]agent.Env_Entry{{"HOME", "/tmp/home"}, {"CODEX_HOME", "/tmp/home"}}
	r.step.route = .Codex
	r.step.model = "gpt-test-1"
	r.launch.trusted_profile = true
	r.launch.env = env[:]
	r.auth = authorize(test_identity(), .Codex, .Deny_All)
	p := Probe{prompt_err = agent.Agent_Error{kind = .Codex, code = 7, unknown_outcome = false}, close_err = agent.Agent_Error{kind = .CloseTimeout, code = 9}, cancel_in_close = true}
	out := run_probe(&p, &r)
	defer free_step_outcome(&out, context.allocator)
	testing.expect(t, out.turn_ran && !out.unknown_outcome, "matched failed turn remains known")
	testing.expect_value(t, out.reason, Reason.Protocol_Failed)
	testing.expect_value(t, out.miko_kind, agent.Error_Kind.Codex)
	testing.expect_value(t, out.code, i64(7))
	testing.expect_value(t, out.cleanup, Cleanup_State.Failed)
	testing.expect_value(t, out.cleanup_kind, agent.Error_Kind.CloseTimeout)
	testing.expect_value(t, out.cleanup_code, i64(9))
	testing.expect_value(t, out.result_text, "")
	testing.expect_value(t, p.closes, 1)
}

@(test)
test_codex_original_deadline_expired_before_inner_open :: proc(t: ^testing.T) {
 r := valid_req()
 env := [?]agent.Env_Entry{{"HOME", "/tmp/home"}, {"CODEX_HOME", "/tmp/home"}}
 r.step.route = .Codex
 r.step.model = "gpt-test-1"
 r.launch.trusted_profile = true
 r.launch.env = env[:]
 r.auth = authorize(test_identity(), .Codex, .Deny_All)
 r.limits = Limits{deadline_ms = 100, absolute_deadline_ms = 50}
 p := Probe{now = 50}
 out := run_probe(&p, &r)
 defer free_step_outcome(&out, context.allocator)
 testing.expect_value(t, out.reason, Reason.Timed_Out)
 testing.expect_value(t, p.opens, 0)
 testing.expect_value(t, p.prompts, 0)
 testing.expect_value(t, out.result_text, "")
}

// The Miko facts are the actual result, copied before agent.free_outcome.
@(test)
test_miko_facts_copy_actual_success :: proc(t: ^testing.T) {
	r := valid_req()
	p := Probe{result = ok_result("answer")}
	out := run_probe(&p, &r)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.None)
	testing.expect(t, out.miko.captured && out.miko.published)
	testing.expect_value(t, out.miko.attempts, u32(1))
	testing.expect_value(t, out.miko.primary, agent.Error_Kind.None)
	testing.expect_value(t, out.miko.close, agent.Error_Kind.None)
	testing.expect_value(t, out.miko.stop, Stop_Class.Completed)
	testing.expect_value(t, out.miko.cause, Stop_Cause.None)
	testing.expect(t, !out.miko.primary_unknown && !out.miko.close_unknown)
}

@(test)
test_miko_facts_keep_prompt_failure_and_uncertainty :: proc(t: ^testing.T) {
	r := valid_req()
	p := Probe{prompt_err = agent.Agent_Error{kind = .Transport, code = 7, unknown_outcome = true}}
	out := run_probe(&p, &r)
	defer free_step_outcome(&out, context.allocator)
	testing.expect(t, out.reason != .None)
	testing.expect(t, out.miko.captured && !out.miko.published)
	testing.expect_value(t, out.miko.primary, agent.Error_Kind.Transport)
	testing.expect(t, out.miko.primary_unknown)
	testing.expect_value(t, out.result_text, "")
}

@(test)
test_miko_facts_keep_close_failure_unpublished :: proc(t: ^testing.T) {
	r := valid_req()
	p := Probe{result = ok_result("answer"), close_err = agent.Agent_Error{kind = .CloseTimeout, code = 9}}
	out := run_probe(&p, &r)
	defer free_step_outcome(&out, context.allocator)
	testing.expect(t, out.reason != .None)
	testing.expect(t, !out.miko.published)
	testing.expect_value(t, out.miko.close, agent.Error_Kind.CloseTimeout)
	testing.expect_value(t, out.result_text, "")
}

@(test)
test_miko_facts_stay_zero_when_admission_refuses :: proc(t: ^testing.T) {
	r := valid_req()
	r.step.tools = .WebSearch
	p := Probe{}
	out := run_probe(&p, &r)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.miko, Miko_Facts{})
}
