#+test
package adapter

// Review round 3, finding F6 (design.md section 6, decision D4a). Miko's core
// cannot buffer an event on a failing allocator, reports OutOfMemory and records
// no cause. The driver then sees a refused sink and returns Cancelled. The
// adapter must report the local allocation failure (Out_Of_Memory, category
// Internal), never a provider cancellation. These tests use the real pinned Miko
// core (agent.run_turn through run_step) and the Probe fake driver. Nothing
// contacts a provider.

import "core:testing"
import agent "../../vendor/miko/agent"

// Runs one Probe step with every allocation from index `fail_from` on failing.
run_with_failing_allocator :: proc(fail_from: int, p: ^Probe, r: ^Req, sink: agent.Event_Sink) -> (Step_Outcome, ^Fail_Alloc) {
	fa := new(Fail_Alloc)
	fa^ = Fail_Alloc{backing = context.allocator, fail_from = fail_from}
	a := fail_allocator(fa)
	r.driver = probe_driver(p)
	out := run_step(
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
	return out, fa
}

// The coordinator reproduced F6 at fail_from 0, 1 and 2 on pin 421561a: the core
// fails to buffer the first event, the driver sees a refused sink.
@(test)
test_core_out_of_memory_is_not_a_driver_cancellation :: proc(t: ^testing.T) {
	for n in 0 ..= 2 {
		r := valid_req()
		c := Collector{}
		p := Probe{events = hello_events[:], result = ok_result("Hello")}
		out, fa := run_with_failing_allocator(n, &p, &r, collector_sink(&c))
		a := fail_allocator(fa)

		testing.expectf(t, out.reason == .Out_Of_Memory, "fail_from=%v reason=%v", n, out.reason)
		testing.expect_value(t, out.category, Category.Internal)
		testing.expect_value(t, out.miko_kind, agent.Error_Kind.OutOfMemory)
		testing.expect(t, out.reason != .Driver_Cancelled, "a local fault is not a provider cancellation")
		testing.expect(t, out.category != .Provider_Error, "not blamed on the provider")

		// Close obligation: the opened session is closed exactly once.
		testing.expect_value(t, p.opens, 1)
		testing.expect_value(t, p.closes, 1)
		testing.expect_value(t, out.counts.closes, u32(1))
		testing.expect(t, !out.cleanup_failed, "the close itself succeeded")
		testing.expect_value(t, r.auth.state, Auth_State.Spent)

		// No hidden retry: one prompt, one refused event, nothing delivered.
		testing.expect_value(t, p.prompts, 1)
		testing.expect_value(t, out.counts.prompts, u32(1))
		testing.expect_value(t, p.emitted, 0)
		testing.expect_value(t, p.refused, 1)
		testing.expect_value(t, c.events, 0)
		testing.expect_value(t, out.counts.delivered, u32(0))

		// No output, no success flags, no retry advice.
		testing.expect_value(t, out.result_text, "")
		testing.expect_value(t, out.usage, agent.Usage{})
		testing.expect(t, !out.turn_completed, "the inner prompt returned Cancelled")
		testing.expect(t, !out.retry_safe, "never advise a retry for a local fault")
		testing.expect(t, .Core_Ok not_in out.evidence && .Prompt_Ok not_in out.evidence, "no success evidence")
		testing.expect(t, .Closed_Ok in out.evidence, "the close was clean")
		testing.expect(t, .No_Cause in out.evidence, "no stop cause was recorded: the core refused on its own")

		free_step_outcome(&out, a)
		free(fa)
	}
}

// A cause-less driver Cancelled over an ordinary core Cancelled stays a driver
// cancellation. Normal allocator: the core never runs out of memory.
@(test)
test_genuine_driver_cancellation_stays_driver_cancelled :: proc(t: ^testing.T) {
	r := valid_req()
	c := Collector{}
	p := Probe{events = hello_events[:], prompt_err = agent.Agent_Error{kind = .Cancelled, code = 9}}
	out := run_probe(&p, &r, collector_sink(&c))
	defer free_step_outcome(&out, context.allocator)

	testing.expect_value(t, out.reason, Reason.Driver_Cancelled)
	testing.expect_value(t, out.category, Category.Provider_Error)
	testing.expect_value(t, out.miko_kind, agent.Error_Kind.Cancelled)
	testing.expect_value(t, out.code, i64(9))
	testing.expect_value(t, p.prompts, 1) // no retry
	testing.expect_value(t, p.closes, 1)
	testing.expect_value(t, out.counts.closes, u32(1))
	testing.expect_value(t, out.result_text, "")
	testing.expect(t, !out.retry_safe && !out.turn_completed, "flags")
	testing.expect(t, .No_Cause in out.evidence, "no cause: the driver decided on its own")
}

// Scripted drivers through Miko's own scripted_driver: the same rule, with a
// genuine cancellation and an unrelated fault.
@(test)
test_genuine_cancellation_with_the_scripted_driver :: proc(t: ^testing.T) {
	steps := [?]agent.Script_Step {
		{kind = .Emit, event = {kind = .TextDelta, text = "a"}},
		{kind = .Fail, err = agent.Agent_Error{kind = .Cancelled}},
	}
	script := agent.Script{steps = steps[:]}
	r := valid_req()
	out := run_step(
		agent.scripted_driver(&script),
		r.step,
		&r.auth,
		r.launch,
		Limits{},
		Clock{},
		agent.Event_Sink{},
		agent.Cancel{},
		context.allocator,
	)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.Driver_Cancelled)
	testing.expect_value(t, out.category, Category.Provider_Error)
	testing.expect_value(t, out.miko_kind, agent.Error_Kind.Cancelled)
	testing.expect_value(t, script.closes, 1)
}

// An unrelated driver fault keeps its own mapping when the core also ran out of
// memory: the driver reported a fault of its own (D4 over D5). The driver ignores
// the refused event and returns Process or Transport at the end.
@(test)
test_unrelated_driver_fault_keeps_its_reason_over_core_oom :: proc(t: ^testing.T) {
	kinds := [?]agent.Error_Kind{.Process, .Transport}
	reasons := [?]Reason{.Process_Failed, .Transport_Failed}
	for kind, i in kinds {
		for n in 0 ..= 2 {
			r := valid_req()
			p := Probe {
				events         = hello_events[:],
				ignore_refusal = true,
				prompt_err     = agent.Agent_Error{kind = kind, code = 5, retryable = true},
			}
			out, fa := run_with_failing_allocator(n, &p, &r, agent.Event_Sink{})
			a := fail_allocator(fa)
			testing.expectf(t, out.reason == reasons[i], "%v fail_from=%v reason=%v", kind, n, out.reason)
			testing.expect_value(t, out.miko_kind, kind)
			testing.expect(t, !out.retry_safe, "an event was accepted by the adapter: no retry advice")
			testing.expect_value(t, out.result_text, "")
			testing.expect_value(t, p.closes, 1)
			testing.expect_value(t, p.prompts, 1)
			free_step_outcome(&out, a)
			free(fa)
		}
	}
}

// Higher-priority stops still win. With a working allocator each cause decides the
// reason (D3 over D4 and D5); the diagnostic kind is Miko's own.
@(test)
test_recorded_causes_outrank_the_oom_rule :: proc(t: ^testing.T) {
	// Host sink closed.
	{
		r := valid_req()
		c := Collector{refuse_at = 1}
		p := Probe{events = hello_events[:], result = ok_result("Hello")}
		out := run_probe(&p, &r, collector_sink(&c))
		testing.expect_value(t, out.reason, Reason.Sink_Closed)
		testing.expect_value(t, out.category, Category.Cancelled)
		free_step_outcome(&out, context.allocator)
	}
	// Host cancel.
	{
		r := valid_req()
		p := Probe{events = hello_events[:], cancel_after = 1, ignore_cancel = true, ignore_refusal = true, result = ok_result("Hello")}
		out := run_probe(&p, &r)
		testing.expect_value(t, out.reason, Reason.Cancelled)
		free_step_outcome(&out, context.allocator)
	}
	// Deadline.
	{
		r := valid_req()
		r.limits = Limits{deadline_ms = 100}
		p := Probe{now = 1000, tick_per_event = 60, events = hello_events[:], result = ok_result("Hello")}
		out := run_probe(&p, &r)
		testing.expect_value(t, out.reason, Reason.Timed_Out)
		free_step_outcome(&out, context.allocator)
	}
	// Event limit.
	{
		r := valid_req()
		r.limits = Limits{max_events = 1}
		p := Probe{events = hello_events[:], ignore_refusal = true, result = ok_result("Hello")}
		out := run_probe(&p, &r)
		testing.expect_value(t, out.reason, Reason.Output_Exceeded)
		free_step_outcome(&out, context.allocator)
	}
}

// Sweep: with a failing allocator and a stop in play, no outcome is ever
// Driver_Cancelled (nothing here is a genuine driver cancellation), every
// Out_Of_Memory is consistent and clean, and the close obligation holds.
@(test)
test_oom_sweep_never_reports_driver_cancelled :: proc(t: ^testing.T) {
	Mode :: enum {
		Plain,
		Sink_Refuses,
		Host_Cancel,
	}
	for mode in Mode {
		for n in 0 ..< 80 {
			r := valid_req()
			c := Collector{}
			p := Probe{events = hello_events[:], result = ok_result("Hello")}
			switch mode {
			case .Plain:
			case .Sink_Refuses:
				c.refuse_at = 1
			case .Host_Cancel:
				p.cancel_after = 1
				p.ignore_cancel = true
				p.ignore_refusal = true
			}
			out, fa := run_with_failing_allocator(n, &p, &r, collector_sink(&c))
			a := fail_allocator(fa)
			testing.expectf(t, out.reason != .Driver_Cancelled, "mode=%v fail_from=%v got Driver_Cancelled", mode, n)
			if out.reason == .Out_Of_Memory {
				testing.expect_value(t, out.category, Category.Internal)
				testing.expect_value(t, out.miko_kind, agent.Error_Kind.OutOfMemory)
			}
			if out.reason != .None {
				testing.expect_value(t, out.result_text, "")
				testing.expect(t, !out.retry_safe, "no retry advice")
			}
			testing.expect_value(t, p.closes, p.opens)
			testing.expect_value(t, r.auth.state, Auth_State.Spent)
			free_step_outcome(&out, a)
			free(fa)
		}
	}
}
