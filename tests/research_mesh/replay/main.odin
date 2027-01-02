package main

// ITF replay of tests/research_mesh/meshrun.qnt. Every change of the model's
// phase is made by odin/meshserve.run_step and compared with the model. Every
// claim and handoff asks odin/meshserve.may_start with the stop signal of the
// decoded operations, which is compared with the model's.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import serve "../../../odin/meshserve"

STATE_VARS := [?]string{"inp", "phase", "drone", "mine", "up", "stopping", "launches", "results", "ended", "cause", "lastRefused"}
INPUT_FIELDS := [?]string{"op", "ev"}

// In serve.Phase order, then "none".
PHASES := [?]string{"pending", "running", "cancelling", "terminal", "none"}
EVENTS := [?]string{"claim", "cancel", "notLaunched", "settle"}

Op :: enum {Init, Admit, Event, Refused, Handoff, Stop, Held, Restart, Other}

Step :: struct {
	op:    Op,
	event: serve.Run_Event,
}

State :: struct {
	phase:    int,
	stopping: bool,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

code_of :: proc(table: []string, text: string) -> int {
	for entry, i in table {
		if entry == text {
			return i
		}
	}
	return -1
}

get_str :: proc(r: q.Record, name: string) -> (v: string, err: q.Decode_Error) {
	s, e := q.expect_string(q.field_value(r, name))
	if e != nil {
		return "", q.in_field(e, name)
	}
	return s, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (step: Step, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	rec, e := q.expect_record(q.field_value(row, "inp"))
	if e != nil {
		return step, q.in_field(e, "inp")
	}
	q.require_exact_fields(rec, INPUT_FIELDS[:]) or_return
	op := get_str(rec, "op") or_return
	ev := get_str(rec, "ev") or_return
	switch op {
	case "init": step.op = .Init
	case "admit": step.op = .Admit
	case "event": step.op = .Event
	case "refused": step.op = .Refused
	case "handoff": step.op = .Handoff
	case "stop": step.op = .Stop
	case "held": step.op = .Held
	case "restart": step.op = .Restart
	case "launch", "finish", "look", "kill": step.op = .Other
	case: return step, fault("unknown operation")
	}
	if step.op == .Event || step.op == .Refused {
		code := code_of(EVENTS[:], ev)
		if code < 0 {
			return step, fault("unknown event")
		}
		step.event = serve.Run_Event(code)
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: State, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	text := get_str(row, "phase") or_return
	code := code_of(PHASES[:], text)
	if code < 0 {
		return e, fault("unknown phase")
	}
	stopping, se := q.expect_bool(q.field_value(row, "stopping"))
	if se != nil {
		return e, q.in_field(se, "stopping")
	}
	return State{phase = code, stopping = stopping}, nil
}

apply_init :: proc(s: ^State, step: Step) -> bool {
	if step.op != .Init {
		return false
	}
	s.phase = code_of(PHASES[:], "none")
	return true
}

apply_step :: proc(s: ^State, step: Step) -> bool {
	switch step.op {
	case .Init:
		return false
	case .Admit:
		if s.phase != code_of(PHASES[:], "none") {
			return false
		}
		s.phase = int(serve.Phase.Pending)
	case .Event:
		if s.phase >= len(serve.Phase) {
			return false
		}
		if step.event == .Claim && !serve.may_start(s.stopping, 0, 1) {
			return false
		}
		next, ok := serve.run_step(serve.Phase(s.phase), step.event)
		if !ok {
			return false
		}
		s.phase = int(next)
	case .Refused:
		if s.phase >= len(serve.Phase) {
			return false
		}
		_, ok := serve.run_step(serve.Phase(s.phase), step.event)
		if ok {
			return false
		}
	case .Handoff:
		return serve.may_start(s.stopping, 0, 1)
	case .Stop:
		s.stopping = true
	case .Held:
		return !serve.may_start(s.stopping, 0, 1)
	case .Restart:
		s.stopping = false
	case .Other:
	}
	return true
}

compare :: proc(s: ^State, e: State, diffs: ^[dynamic]q.Field_Diff) -> bool {
	phase := q.check_field(diffs, "phase", e.phase, s.phase)
	stopping := q.check_field(diffs, "stopping", e.stopping, s.stopping)
	return phase && stopping
}

action_name :: proc(step: Step) -> string {
	return "init" if step.op == .Init else "step"
}

main :: proc() {
	driver := q.Driver(State, State, Step) {
		name            = "meshrun",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
