#+test
package adapter

import agent "../../vendor/miko/agent"
import "core:mem"
import "core:testing"

// Codex settlement regressions for the shared deadline and uncertainty rules
// (design §6 T3, §7 S10). All drivers are in-process fakes with a fake clock.
// Coverage limit: the real Codex driver and its process clock are not run here;
// the fakes only prove that the adapter settles what the driver returns.

@(private = "file")
codex_req :: proc(env: []agent.Env_Entry) -> Req {
	r := valid_req()
	r.step.route = .Codex
	r.step.model = "gpt-test-1"
	r.launch.trusted_profile = true
	r.launch.env = env
	r.auth = authorize(test_identity(), .Codex, .Deny_All)
	r.limits = Limits{deadline_ms = 100}
	return r
}

@(test)
test_codex_interruption_observer_never_reads_foreign_handle :: proc(t: ^testing.T) {
	env := [?]agent.Env_Entry{{"HOME", "/tmp/home"}, {"CODEX_HOME", "/tmp/home"}}
	for mismatch in 0 ..< 4 {
		r := codex_req(env[:])
		p := Probe{cancel_at_end = true, final_prompt_poll = true}
		driver := probe_driver(&p)
		hook := Interruption_Hook{
			driver = driver,
			observe = proc(_: rawptr) -> Watch_Interruption {
				panic("observer received a foreign handle")
			},
		}
		switch mismatch {
		case 0: hook.driver.ctx = nil
		case 1:
			hook.driver.open = proc(_: rawptr, _: agent.Session_Config, _: agent.Cancel, _: mem.Allocator) -> (rawptr, agent.Agent_Error) {
				return nil, {}
			}
		case 2:
			hook.driver.prompt = proc(_: rawptr, _: agent.Turn_Input, _: u32, _: agent.Event_Sink,
			                          _: agent.Cancel, _: mem.Allocator) -> (agent.Turn_Result, agent.Agent_Error) {
				return {}, {}
			}
		case 3:
			hook.driver.close = proc(_: rawptr, _: mem.Allocator) -> agent.Agent_Error {return {}}
		}
		receipt := Watch_Interruption.Interrupted_No_Tools
		out := run_step_core(agent.run_turn, driver, r.step, &r.auth, r.launch, r.limits, {},
		                     {}, {&p, probe_cancelled}, context.allocator, interruption_hook = hook, interruption = &receipt)
		defer free_step_outcome(&out, context.allocator)
		testing.expect_value(t, receipt, Watch_Interruption.Unavailable)
		testing.expect(t, out.reason == .Cancelled && !out.turn_completed && p.closes == 1)
	}
}

@(test)
test_codex_prompt_failure_settles_against_expired_deadline :: proc(t: ^testing.T) {
	env := [?]agent.Env_Entry{{"HOME", "/tmp/home"}, {"CODEX_HOME", "/tmp/home"}}
	Row :: struct {
		tick:   u64,
		reason: Reason,
	}
	rows := [?]Row{{99, .Transport_Failed}, {100, .Timed_Out}, {101, .Timed_Out}}
	for row in rows {
		r := codex_req(env[:])
		p := Probe{prompt_err = agent.Agent_Error{kind = .Transport, code = 60, unknown_outcome = true}, tick_at_end = row.tick}
		out := run_probe(&p, &r)
		testing.expect_value(t, out.reason, row.reason)
		testing.expect_value(t, out.miko_kind, agent.Error_Kind.Transport)
		testing.expect(t, out.turn_ran && out.unknown_outcome, "unknown post-start failure stays unknown")
		testing.expect(t, !out.retry_safe, "never retry-safe after an unknown outcome")
		testing.expect_value(t, p.opens, 1)
		testing.expect_value(t, p.prompts, 1)
		testing.expect_value(t, p.closes, 1)
		testing.expect_value(t, r.auth.state, Auth_State.Spent)
		free_step_outcome(&out, context.allocator)
	}
}

@(test)
test_codex_success_and_prior_cancel_survive_expired_deadline :: proc(t: ^testing.T) {
	env := [?]agent.Env_Entry{{"HOME", "/tmp/home"}, {"CODEX_HOME", "/tmp/home"}}
	{
		// A prompt that succeeded is not failed by a deadline that passed later.
		r := codex_req(env[:])
		p := Probe{result = ok_result("answer"), tick_at_end = 101}
		out := run_probe(&p, &r)
		testing.expect_value(t, out.reason, Reason.None)
		testing.expect(t, !out.unknown_outcome && !out.retry_safe, "flags")
		testing.expect_value(t, p.closes, 1)
		free_step_outcome(&out, context.allocator)
	}
	{
		// A host cancel seen before the deadline wins over a later expiry.
		r := codex_req(env[:])
		p := Probe{prompt_err = agent.Agent_Error{kind = .Cancelled}, cancel_at_end = true, final_prompt_poll = true}
		out := run_probe(&p, &r)
		testing.expect_value(t, out.reason, Reason.Cancelled)
		testing.expect(t, !out.retry_safe, "no retry advice after cancel")
		testing.expect_value(t, p.opens, 1)
		testing.expect_value(t, p.closes, 1)
		free_step_outcome(&out, context.allocator)
	}
	{
		// A known retryable refusal before expiry keeps its advice, not more.
		r := codex_req(env[:])
		p := Probe{prompt_err = agent.Agent_Error{kind = .Transport, code = 60, retryable = true}, tick_at_end = 99}
		out := run_probe(&p, &r)
		testing.expect_value(t, out.reason, Reason.Transport_Failed)
		testing.expect(t, out.retry_safe && !out.unknown_outcome, "unchanged known retryable failure")
		free_step_outcome(&out, context.allocator)
		// The same failure after expiry is a timeout and never retry-safe.
		r2 := codex_req(env[:])
		p2 := Probe{prompt_err = agent.Agent_Error{kind = .Transport, code = 60, retryable = true}, tick_at_end = 100}
		out2 := run_probe(&p2, &r2)
		testing.expect_value(t, out2.reason, Reason.Timed_Out)
		testing.expect(t, !out2.retry_safe, "timeout is never retry-safe")
		free_step_outcome(&out2, context.allocator)
	}
}

@(test)
test_codex_post_prompt_uncertainty_follows_shared_rule :: proc(t: ^testing.T) {
	env := [?]agent.Env_Entry{{"HOME", "/tmp/home"}, {"CODEX_HOME", "/tmp/home"}}
	{
		// Missing stop reason: Unverified, uncertain, with no prompt error.
		r := codex_req(env[:])
		p := Probe{result = agent.Turn_Result{result_text = "answer"}}
		out := run_probe(&p, &r)
		testing.expect_value(t, out.reason, Reason.Unverified)
		testing.expect(t, out.unknown_outcome && !out.retry_safe, "unverified is uncertain")
		free_step_outcome(&out, context.allocator)
	}
	{
		// Call-order violation after a prompt is uncertain.
		r := codex_req(env[:])
		p := Probe{result = ok_result("x")}
		out := run_stub(stub_core_prompt_leak, &p, &r)
		testing.expect_value(t, out.reason, Reason.Contract_Violation)
		testing.expect(t, out.unknown_outcome && !out.retry_safe, "violation after prompt is uncertain")
		free_step_outcome(&out, context.allocator)
	}
	{
		// A core error marked unknown with no prompt diagnostic is uncertain.
		r := codex_req(env[:])
		p := Probe{result = ok_result("x")}
		out := run_stub(stub_core_unknown, &p, &r)
		testing.expect(t, out.turn_ran && out.unknown_outcome && !out.retry_safe, "core unknown bit kept")
		free_step_outcome(&out, context.allocator)
	}
	{
		// A known prompt error overrides a conflicting core bit.
		r := codex_req(env[:])
		p := Probe{prompt_err = agent.Agent_Error{kind = .Codex, code = 7, unknown_outcome = false}}
		out := run_stub(stub_core_unknown, &p, &r)
		testing.expect(t, out.turn_ran && !out.unknown_outcome, "known prompt error wins")
		free_step_outcome(&out, context.allocator)
	}
	{
		// A refusal before any prompt is not counted as uncertain.
		r := codex_req(env[:])
		r.launch.trusted_profile = false // Codex requires a trusted profile: refused at admission
		p := Probe{result = ok_result("x")}
		out := run_probe(&p, &r)
		testing.expect(t, out.reason != .None && !out.unknown_outcome && !out.turn_ran, "refusal is not uncertain")
		testing.expect_value(t, p.prompts, 0)
		free_step_outcome(&out, context.allocator)
	}
}

@(private = "file")
stub_core_prompt_leak :: proc(
	driver: agent.Driver,
	config: agent.Session_Config,
	input: agent.Turn_Input,
	sink: agent.Event_Sink,
	cancel: agent.Cancel,
	a: mem.Allocator,
) -> agent.Outcome {
	// A broken core that prompts once and returns without closing.
	handle, _ := driver.open(driver.ctx, config, cancel, a)
	_, _ = driver.prompt(handle, input, 1, sink, cancel, a)
	return agent.Outcome{}
}

@(private = "file")
stub_core_unknown :: proc(
	driver: agent.Driver,
	config: agent.Session_Config,
	input: agent.Turn_Input,
	sink: agent.Event_Sink,
	cancel: agent.Cancel,
	a: mem.Allocator,
) -> agent.Outcome {
	handle, _ := driver.open(driver.ctx, config, cancel, a)
	_, _ = driver.prompt(handle, input, 1, sink, cancel, a)
	_ = driver.close(handle, a)
	return agent.Outcome{attempts = 1, err = agent.Agent_Error{kind = .Codex, code = 3, unknown_outcome = true}}
}
