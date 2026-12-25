package main

// ITF replay of tests/delegate_agents/delegate.qnt. Every change of the model's
// row is made by odin/delegate.step and compared with the model.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import d "../../../odin/delegate"

STATE_VARS := [?]string{"inp", "row", "lock", "owner", "launches", "settlements", "crashed", "cancelReq", "endState",
	"launchedAfterCrash", "dead"}
INPUT_FIELDS := [?]string{"op", "ev", "res"}

// In d.State order, then "none".
ROWS := [?]string{"queued", "starting", "running", "completed", "truncated", "failedError", "cancelled", "unknown", "none"}
EVENTS := [?]string{"claim", "withdraw", "firstEvent", "settle", "ownerLost"}

Op :: enum {Init, Insert, Event, Refused, Other}

Step :: struct {
	op:     Op,
	event:  d.Event,
	result: d.State,
}

State :: struct {
	row: int,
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
	res := get_str(rec, "res") or_return
	switch op {
	case "init": step.op = .Init
	case "insert": step.op = .Insert
	case "event": step.op = .Event
	case "refused": step.op = .Refused
	case "lock", "launch", "crash", "cancel": step.op = .Other
	case: return step, fault("unknown operation")
	}
	if step.op == .Event || step.op == .Refused {
		code := code_of(EVENTS[:], ev)
		if code < 0 {
			return step, fault("unknown event")
		}
		step.event = d.Event(code)
	}
	if res != "" {
		code := code_of(ROWS[:8], res)
		if code < 0 {
			return step, fault("unknown result")
		}
		step.result = d.State(code)
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: State, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	text := get_str(row, "row") or_return
	code := code_of(ROWS[:], text)
	if code < 0 {
		return e, fault("unknown row")
	}
	return State{code}, nil
}

apply_init :: proc(s: ^State, step: Step) -> bool {
	if step.op != .Init {
		return false
	}
	s.row = code_of(ROWS[:], "none")
	return true
}

apply_step :: proc(s: ^State, step: Step) -> bool {
	switch step.op {
	case .Init:
		return false
	case .Insert:
		if s.row != code_of(ROWS[:], "none") {
			return false
		}
		s.row = int(step.result)
	case .Event:
		if s.row >= len(d.State) {
			return false
		}
		next, ok := d.step(d.State(s.row), step.event, step.result)
		if !ok {
			return false
		}
		s.row = int(next)
	case .Refused:
		if s.row >= len(d.State) {
			return false
		}
		_, ok := d.step(d.State(s.row), step.event, step.result)
		if ok {
			return false
		}
	case .Other:
	}
	return true
}

compare :: proc(s: ^State, e: State, diffs: ^[dynamic]q.Field_Diff) -> bool {
	return q.check_field(diffs, "row", e.row, s.row)
}

action_name :: proc(step: Step) -> string {
	return "init" if step.op == .Init else "step"
}

main :: proc() {
	driver := q.Driver(State, State, Step) {
		name            = "delegate",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
