#+test
package adapter

// Shared fixtures for the adapter tests. Nothing here contacts a provider,
// reads credentials or uses the network. Tests run with one test thread, so the
// package-level hooks below are never raced.

import "core:mem"
import "core:strings"
import agent "../../vendor/miko/agent"

MARKER :: "SECRET-MARKER-7f3a"

TEST_ENV := [?]agent.Env_Entry{{"PATH", "/usr/bin:/bin"}, {"HOME", "/home/test"}}

test_identity :: proc() -> Step_Identity {
	return Step_Identity{
		workflow_execution_id = "wf-1",
		step_id               = "step-1",
		node_id               = "node-1",
		execution_index       = 1,
	}
}

// One admission request. The driver is always the Probe driver.
Req :: struct {
	step:   Step,
	auth:   Authorization,
	launch: Launch,
	limits: Limits,
	driver: agent.Driver,
	cancel: agent.Cancel,
}

valid_req :: proc() -> Req {
	return Req {
		step   = Step{identity = test_identity(), route = .Claude_Code, permission = .Deny_All, prompt = "hello"},
		auth   = authorize(test_identity(), .Claude_Code, .Deny_All),
		launch = Launch{executable = "/bin/claude", working_dir = "/tmp", env = TEST_ENV[:]},
		driver = agent.Driver{open = probe_open, prompt = probe_prompt, close = probe_close},
	}
}

req_reason :: proc(r: ^Req) -> Reason {
	return admission_reason(r.driver, r.step, &r.auth, r.launch, r.limits, r.cancel)
}

// A configurable fake driver. It records what it was asked to do.
Probe :: struct {
	opens, prompts, closes:          int,
	open_err, prompt_err, close_err: agent.Agent_Error,
	open_nil:                        bool,
	events:                          []agent.Event,
	forever:                         bool,
	forever_text:                    string,
	result:                          agent.Turn_Result,
	now:                             u64, // fake monotonic clock, ms
	tick_per_event:                  u64,
	tick_at_end:                     u64,
	tick_in_close:                   u64,
	cancel_flag:                     bool,
	cancel_in_open:                  bool,
	tick_in_open:                    u64,
	final_open_poll, final_prompt_poll: bool,
	cancel_at_end:                   bool,
	cancel_in_close:                 bool,
	cancel_after:                    int, // set the host cancel flag after this many accepted events
	ignore_cancel:                   bool, // keep emitting after the cancel poll turns true
	ignore_refusal:                  bool, // keep emitting after the sink refused an event
	emitted, refused:                int,
	saw_config:                      agent.Session_Config,
	saw_input:                       agent.Turn_Input,
	saved_sink:                      agent.Event_Sink,
	clock_reads:                     int,
}

probe_open :: proc(
	ctx: rawptr,
	config: agent.Session_Config,
	cancel: agent.Cancel,
	scratch: mem.Allocator,
) -> (
	handle: rawptr,
	err: agent.Agent_Error,
) {
	p := (^Probe)(ctx)
	p.opens += 1
	p.saw_config = config
	if p.cancel_in_open {
		p.cancel_flag = true
	}
	p.now += p.tick_in_open
	if p.final_open_poll && cancel.requested != nil && cancel.requested(cancel.ctx) {
		return nil, agent.Agent_Error{kind = .Cancelled}
	}
	if p.open_err.kind != .None {
		return nil, p.open_err
	}
	if p.open_nil {
		return nil, {}
	}
	return p, {}
}

probe_prompt :: proc(
	handle: rawptr,
	input: agent.Turn_Input,
	attempt: u32,
	sink: agent.Event_Sink,
	cancel: agent.Cancel,
	scratch: mem.Allocator,
) -> (
	result: agent.Turn_Result,
	err: agent.Agent_Error,
) {
	p := (^Probe)(handle)
	p.prompts += 1
	p.saw_input = input
	p.saved_sink = sink
	i := 0
	for p.forever || i < len(p.events) {
		if !p.ignore_cancel && cancel.requested != nil && cancel.requested(cancel.ctx) {
			return {}, agent.Agent_Error{kind = .Cancelled}
		}
		ev := agent.Event{kind = .TextDelta, text = p.forever_text}
		if !p.forever {
			ev = p.events[i]
		}
		i += 1
		p.now += p.tick_per_event
		if sink.emit(sink.ctx, ev) {
			p.emitted += 1
			if p.cancel_after > 0 && p.emitted == p.cancel_after {
				p.cancel_flag = true
			}
		} else {
			p.refused += 1
			if !p.ignore_refusal {
				return {}, agent.Agent_Error{kind = .Cancelled}
			}
		}
	}
	p.now += p.tick_at_end
	if p.cancel_at_end {
		p.cancel_flag = true
	}
	if p.final_prompt_poll && cancel.requested != nil && cancel.requested(cancel.ctx) {
		return {}, agent.Agent_Error{kind = .Cancelled}
	}
	return p.result, p.prompt_err
}

probe_close :: proc(handle: rawptr, scratch: mem.Allocator) -> agent.Agent_Error {
	p := (^Probe)(handle)
	p.closes += 1
	p.now += p.tick_in_close
	if p.cancel_in_close {
		p.cancel_flag = true
	}
	return p.close_err
}

probe_driver :: proc(p: ^Probe) -> agent.Driver {
	return agent.Driver{ctx = p, open = probe_open, prompt = probe_prompt, close = probe_close}
}

probe_now :: proc(ctx: rawptr) -> u64 {
	p := (^Probe)(ctx)
	p.clock_reads += 1
	return p.now
}

probe_cancelled :: proc(ctx: rawptr) -> bool {
	return (^Probe)(ctx).cancel_flag
}

ok_result :: proc(text: string) -> agent.Turn_Result {
	return agent.Turn_Result{result_text = text, stop_reason = "end_turn"}
}

// Runs `r` through the Probe with its fake clock and cancel flag.
run_probe :: proc(p: ^Probe, r: ^Req, sink := agent.Event_Sink{}) -> Step_Outcome {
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
		context.allocator,
	)
}

// A host sink that records what reached it.
Collector :: struct {
	events:         int,
	text_bytes:     int, // total text length that reached the sink
	last_text:      [8]byte, // the last short text that reached the sink
	last_len:       int,
	warnings:       int,
	denials:        int,
	bad_text:       bool, // a Warning or PermissionDenied text was not the fixed literal
	marker_seen:    bool,
	refuse_at:      int, // return false from this event on (0 = never)
	reenter:        proc(c: ^Collector),
	reenter_req:    ^Req,
	reenter_probe:  ^Probe,
	reenter_result: Step_Outcome,
}

collector_emit :: proc(ctx: rawptr, event: agent.Event) -> bool {
	c := (^Collector)(ctx)
	c.events += 1
	c.text_bytes += len(event.text)
	c.last_len = copy(c.last_text[:], event.text)
	if event.kind == .Warning {
		c.warnings += 1
		if event.text != WARNING_TEXT {
			c.bad_text = true
		}
	}
	if event.kind == .PermissionDenied {
		c.denials += 1
		if event.text != DENIED_TEXT {
			c.bad_text = true
		}
	}
	if strings.contains(event.text, MARKER) {
		c.marker_seen = true
	}
	if c.reenter != nil {
		c.reenter(c)
		c.reenter = nil
	}
	return !(c.refuse_at > 0 && c.events >= c.refuse_at)
}

collector_sink :: proc(c: ^Collector) -> agent.Event_Sink {
	return agent.Event_Sink{ctx = c, emit = collector_emit}
}

// An allocator that fails every allocation after `fail_from` successful ones.
Fail_Alloc :: struct {
	backing:   mem.Allocator,
	count:     int,
	fail_from: int,
}

fail_alloc_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	f := (^Fail_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		if f.count > f.fail_from {
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

fail_allocator :: proc(f: ^Fail_Alloc) -> mem.Allocator {
	return mem.Allocator{procedure = fail_alloc_proc, data = f}
}
