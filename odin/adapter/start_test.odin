#+test
package adapter

// The one-shot start callback fires at the first accepted driver event only.
// It never fires at admission, open or an empty or refused turn.

import "core:testing"
import agent "../../vendor/miko/agent"

Start_Probe :: struct {
	calls:        int,
	prompts_seen: int, // driver prompts begun when the callback ran
	script:       ^agent.Script,
}

start_probe_hit :: proc(ctx: rawptr) {
	p := (^Start_Probe)(ctx)
	p.calls += 1
	if p.script != nil {
		p.prompts_seen = p.script.prompts
	}
}

@(test)
start_callback_fires_once_at_first_accepted_event :: proc(t: ^testing.T) {
	steps := [?]agent.Script_Step {
		{kind = .Emit, event = {kind = .TextDelta, text = "a"}},
		{kind = .Emit, event = {kind = .TextDelta, text = "b"}},
		{kind = .Finish, result = {result_text = "ab", stop_reason = "end_turn"}},
	}
	script := agent.Script{steps = steps[:]}
	probe := Start_Probe{script = &script}
	r := valid_req()
	r.launch.on_start = Start_Sink{ctx = &probe, started = start_probe_hit}
	out := run_step(
		agent.scripted_driver(&script), r.step, &r.auth, r.launch, Limits{}, Clock{},
		agent.Event_Sink{}, agent.Cancel{}, context.allocator,
	)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.None)
	testing.expect_value(t, probe.calls, 1)
	testing.expect_value(t, probe.prompts_seen, 1)
}

@(test)
start_callback_never_fires_without_an_accepted_event :: proc(t: ^testing.T) {
	// A denied admission never reaches the driver.
	probe := Start_Probe{}
	r := valid_req()
	r.launch.on_start = Start_Sink{ctx = &probe, started = start_probe_hit}
	r.step.prompt = ""
	out := run_step(
		r.driver, r.step, &r.auth, r.launch, Limits{}, Clock{}, agent.Event_Sink{}, agent.Cancel{}, context.allocator,
	)
	defer free_step_outcome(&out, context.allocator)
	testing.expect(t, out.reason != .None)
	testing.expect_value(t, probe.calls, 0)

	// A turn that finishes with no event is not proof of a started process.
	steps := [?]agent.Script_Step{{kind = .Finish, result = {result_text = "x", stop_reason = "end_turn"}}}
	script := agent.Script{steps = steps[:]}
	r2 := valid_req()
	r2.launch.on_start = Start_Sink{ctx = &probe, started = start_probe_hit}
	out2 := run_step(
		agent.scripted_driver(&script), r2.step, &r2.auth, r2.launch, Limits{}, Clock{},
		agent.Event_Sink{}, agent.Cancel{}, context.allocator,
	)
	defer free_step_outcome(&out2, context.allocator)
	testing.expect_value(t, probe.calls, 0)
}

@(test)
nil_start_sink_keeps_the_legacy_path :: proc(t: ^testing.T) {
	steps := [?]agent.Script_Step {
		{kind = .Emit, event = {kind = .TextDelta, text = "a"}},
		{kind = .Finish, result = {result_text = "a", stop_reason = "end_turn"}},
	}
	script := agent.Script{steps = steps[:]}
	r := valid_req()
	out := run_step(
		agent.scripted_driver(&script), r.step, &r.auth, r.launch, Limits{}, Clock{},
		agent.Event_Sink{}, agent.Cancel{}, context.allocator,
	)
	defer free_step_outcome(&out, context.allocator)
	testing.expect_value(t, out.reason, Reason.None)
	testing.expect_value(t, out.result_text, "a")
}
