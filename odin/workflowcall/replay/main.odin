package main

// Replays calls.qnt traces against the decisions of production code,
// workflowcall.try_state, decide_call, consumed_end and settle. It owns none: it plays
// the environment (the stored tries, the child, a dead owner and a cancel) and
// compares every state field after every step.

import "core:fmt"
import "core:os"
import "core:mem"
import q "../../../vendor/raven/quint-odin"
import wc ".."

State :: struct {
	tries: [wc.MAX_TRIES]int, // the model's stored cells
	up, acked: bool,
	step, at, decided, child, effect, starts, outcome: int,
	repeatable, stopped: bool,
}

Action :: struct {op: string, value: int, repeatable: bool}

count, steps: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

number :: proc(r: q.Record, field: string) -> (int, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), int)
}

flag :: proc(r: q.Record, field: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(r, field))
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "inp"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "value", "repeatable"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.value = number(r, "value") or_return
	v.repeatable = flag(r, "repeatable") or_return
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: State, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"tries", "up", "step", "at", "decided", "child", "effect", "starts", "repeatable",
	                           "stopped", "outcome", "acked"}) or_return
	cells := q.expect_list(q.field_value(r, "tries")) or_return
	if len(cells) != wc.MAX_TRIES {return e, bad("tries")}
	for cell, i in cells {
		n := q.expect_int(cell, int) or_return
		if n < 0 || n > 4 {return e, bad("try")}
		e.tries[i] = n
	}
	e.acked = flag(r, "acked") or_return
	e.up = flag(r, "up") or_return
	e.step = number(r, "step") or_return
	e.at = number(r, "at") or_return
	e.decided = number(r, "decided") or_return
	e.child = number(r, "child") or_return
	e.effect = number(r, "effect") or_return
	e.starts = number(r, "starts") or_return
	e.repeatable = flag(r, "repeatable") or_return
	e.stopped = flag(r, "stopped") or_return
	e.outcome = number(r, "outcome") or_return
	return e, nil
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" || (count > 0 && steps == 0) {return false}
	s^ = {up = true, acked = true, repeatable = a.repeatable}
	count += 1
	steps = 0
	return true
}

// What the host would read from one stored cell, judged by production.
probe :: proc(cell: int) -> wc.Try_State {
	switch cell {
	case 1: return wc.try_state(.Valid, .Absent)
	case 2: return wc.try_state(.Valid, .Present)
	case 3: return wc.try_state(.Damaged, .Absent)
	case 4: return wc.try_state(.Damaged, .Present)
	}
	return wc.try_state(.Missing, .Absent)
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	steps += 1
	switch a.op {
	case "look":
		tries: [wc.MAX_TRIES]wc.Try_State
		for cell, i in s.tries {tries[i] = probe(cell)}
		action, try := wc.decide_call(tries)
		switch action {
		case .Create: s.decided, s.at, s.step = 1, try, 1
		case .Reopen:
			s.decided, s.at, s.step = 2, try, 2
			if s.child == 1 && s.effect == 1 {
				if s.repeatable {s.starts += 1} else {s.child, s.effect = 4, 2}
			}
		case .Refuse: s.decided, s.at, s.step, s.outcome = 3, try, 3, 2
		case .Uncertain: s.decided, s.at, s.step, s.outcome = 4, try, 3, 4
		}
	case "reserve": s.tries[s.at] = 1
	case "publish": s.tries[s.at], s.child, s.step = 2, 1, 2
	case "unacked": s.acked = false
	case "damage":
		if a.value < 0 || a.value >= wc.MAX_TRIES {return false}
		s.tries[a.value] += 2
	case "forget":
		if a.value < 0 || a.value >= wc.MAX_TRIES || s.tries[a.value] != 1 {return false}
		s.tries[a.value] = 0
	case "launch": s.effect, s.starts = 1, s.starts + 1
	case "effect_end": s.effect = 2
	case "child_end":
		s.child = a.value
		if s.effect == 1 {s.effect = 2}
	case "settle":
		end: wc.Child_End
		switch s.child {
		case 2: end = .Succeeded
		case 3: end = .Failed
		case 4: end = .Uncertain
		case: return false
		}
		outcome, _ := wc.settle(wc.consumed_end(end, s.acked), s.stopped, 1, 16)
		switch outcome {
		case .Done: s.outcome = 1
		case .Failed: s.outcome = 2
		case .Stopped: s.outcome = 3
		case .Lost: s.outcome = 4
		}
		s.step = 3
	case "cancel": s.stopped = true
	case "crash": s.up, s.step, s.decided, s.stopped, s.acked = false, 0, 0, false, true
	case "recover": s.up = true
	case: return false
	}
	return true
}

compare :: proc(s: ^State, e: State, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "tries", e.tries, s.tries)
	ok = q.check_field(diffs, "up", e.up, s.up) && ok
	ok = q.check_field(diffs, "step", e.step, s.step) && ok
	ok = q.check_field(diffs, "at", e.at, s.at) && ok
	ok = q.check_field(diffs, "decided", e.decided, s.decided) && ok
	ok = q.check_field(diffs, "child", e.child, s.child) && ok
	ok = q.check_field(diffs, "effect", e.effect, s.effect) && ok
	ok = q.check_field(diffs, "starts", e.starts, s.starts) && ok
	ok = q.check_field(diffs, "repeatable", e.repeatable, s.repeatable) && ok
	ok = q.check_field(diffs, "stopped", e.stopped, s.stopped) && ok
	ok = q.check_field(diffs, "outcome", e.outcome, s.outcome) && ok
	ok = q.check_field(diffs, "acked", e.acked, s.acked) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^State) {s^ = {}}

main :: proc() {
	driver := q.Driver(State, State, Action){
		name = "workflow-calls", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if count == 0 || steps == 0 {
		fmt.eprintln("no trace was replayed")
		os.exit(1)
	}
}
