package main

// Production replay of odin/runhost/prompt_turns.qnt through the public gate,
// issue and classification procedures. With the single argument `vectors` it
// prints the grid compared with PromptTurns.lean. No IO beyond the traces and
// no process.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import "../../adapter"
import fr "../../flowrun"
import rs "../../runstate"
import host ".."

DEADLINE :: 600000
START :: 1000

Action :: struct {op: string, arg: u64}
Snapshot :: struct {
	ack, owner, consent, cancel, clock, input, stopped, elapsed, slot, issues, turn, joined, outcome, refused: u64,
}
Expected :: struct {cur: Snapshot, status: string}

State :: struct {
	issue: host.Prompt_Issue,
	scalars: fr.Job_Scalars,
	cur: Snapshot,
	status: string,
}

count, steps: int

number :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "arg"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.arg = number(r, "arg") or_return
	if v.arg > 4 {return {}, q.Decode_Fault{.Type_Mismatch, "input outside model", 0}}
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"ack", "owner", "consent", "cancel", "clock", "input", "stopped", "elapsed",
		"slot", "issues", "turn", "joined", "outcome", "refused"}) or_return
	s := &e.cur
	s.ack = number(r, "ack") or_return
	s.owner = number(r, "owner") or_return
	s.consent = number(r, "consent") or_return
	s.cancel = number(r, "cancel") or_return
	s.clock = number(r, "clock") or_return
	s.input = number(r, "input") or_return
	s.stopped = number(r, "stopped") or_return
	s.elapsed = number(r, "elapsed") or_return
	s.slot = number(r, "slot") or_return
	s.issues = number(r, "issues") or_return
	s.turn = number(r, "turn") or_return
	s.joined = number(r, "joined") or_return
	s.outcome = number(r, "outcome") or_return
	s.refused = number(r, "refused") or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

grant_of :: proc() -> fr.Grant {
	return {executable = "/synthetic/agent", working_dir = "/synthetic/work", home = "/synthetic/work/home", model = "m"}
}

// The production order: gate, resolve, then the one-use issue.
try_issue :: proc(issue: ^host.Prompt_Issue, g: host.Prompt_Gate) -> (turn: u64, ok: bool) {
	turn = host.prompt_gate(g) or_return
	key := rs.Key{identity = {run_id = 7}, ticket = {run_id = 7, step = 1}, attempt = 1}
	route := host.prompt_route(grant_of(), host.prompt_attempt_of(key, 1, 1), "do it", 3, turn, g.granted) or_return
	return turn, host.prompt_issue_begin(issue, route, 1)
}

outcome_of :: proc(kind: u64) -> adapter.Step_Outcome {
	o := adapter.Step_Outcome{
		reason = .Refused, stop = .Refused, turn_ran = true, turn_completed = true,
		cleanup = .Succeeded, evidence = adapter.ALL_EVIDENCE - {.Stop_Ok},
	}
	switch kind {
	case 1:
		o.reason, o.stop = .Truncated, .Truncated
	case 2:
		o.cleanup, o.cleanup_failed = .Failed, true
	case 3:
		o.reason, o.stop, o.evidence = .None, .Completed, adapter.ALL_EVIDENCE
	case 4:
		o.unknown_outcome = true
	}
	return o
}

fresh :: proc(s: ^State, elapsed, issues: u64) {
	s.issue = {}
	s.scalars = {}
	s.cur = {owner = 1, consent = 1, clock = 1, input = 1, elapsed = elapsed, issues = issues}
}

observe :: proc(s: ^State) {
	#partial switch s.issue.grant.state {
	case .Held: s.cur.slot = 1
	case .Spent: s.cur.slot = 2
	case: s.cur.slot = 0
	}
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" || a.arg != 0 || (count > 0 && steps == 0) {return false}
	count += 1
	steps = 0
	fresh(s, 0, 0)
	s.status = "Ready"
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	steps += 1
	s.status = "Ready"
	c := &s.cur
	switch a.op {
	case "acknowledge": c.ack = 1
	case "revoke": c.consent = 0
	case "deny":
		switch a.arg {
		case 0: c.owner = 0
		case 1: c.cancel = 1
		case 2: c.clock = 0
		case 3: c.input = 0
		case: c.stopped = 1
		}
	case "wait":
		times := [5]u64{0, 300000, 400000, 599999, 600000}
		c.elapsed = times[a.arg]
	case "issue":
		turn, ok := try_issue(&s.issue, {
			acknowledged = c.ack == 1, owner_ok = c.owner == 1, granted = c.consent == 1,
			clock_ok = c.clock == 1, input_ok = c.input == 1, cancelled = c.cancel == 1,
			stopped = c.stopped == 1, start_ms = START, now_ms = START + c.elapsed, deadline_ms = DEADLINE,
		})
		s.status = ok ? "Issued" : "Denied"
		if ok {
			c.issues += 1
			c.turn = turn
		}
	case "join":
		if s.issue.grant.state != .Held {
			s.status = "Idle"
			break
		}
		o := outcome_of(a.arg)
		s.scalars = fr.scalars_of(&o)
		c.joined, c.outcome, c.refused = 1, a.arg, 0
	case "classify":
		if c.joined != 1 {
			s.status = "Idle"
			break
		}
		c.refused = s.scalars.refused ? 1 : 0
	case "consume":
		if s.issue.grant.state != .Held || c.joined != 1 {
			s.status = "Idle"
			break
		}
		host.prompt_issue_finish(&s.issue, s.scalars)
	case "reopen":
		fresh(s, c.elapsed, c.issues)
	case:
		return false
	}
	observe(s)
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	w, g := e.cur, s.cur
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "ack", w.ack, g.ack) && ok
	ok = q.check_field(diffs, "owner", w.owner, g.owner) && ok
	ok = q.check_field(diffs, "consent", w.consent, g.consent) && ok
	ok = q.check_field(diffs, "cancel", w.cancel, g.cancel) && ok
	ok = q.check_field(diffs, "clock", w.clock, g.clock) && ok
	ok = q.check_field(diffs, "input", w.input, g.input) && ok
	ok = q.check_field(diffs, "stopped", w.stopped, g.stopped) && ok
	ok = q.check_field(diffs, "elapsed", w.elapsed, g.elapsed) && ok
	ok = q.check_field(diffs, "slot", w.slot, g.slot) && ok
	ok = q.check_field(diffs, "issues", w.issues, g.issues) && ok
	ok = q.check_field(diffs, "turn", w.turn, g.turn) && ok
	ok = q.check_field(diffs, "joined", w.joined, g.joined) && ok
	ok = q.check_field(diffs, "outcome", w.outcome, g.outcome) && ok
	ok = q.check_field(diffs, "refused", w.refused, g.refused) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

bit :: proc(x: bool) -> int {return x ? 1 : 0}

// The same grid and line format as PromptTurnsVectors.lean.in.
vectors :: proc() {
	bools := [2]bool{false, true}
	for r in bools {
		for stop in adapter.Stop_Class {
			for ran in bools {
				for done in bools {
					for ev in ([4]u16{479, 511, 478, 223}) {
						for cl in 0 ..< 4 {
							for failed in bools {
								for unknown in bools {
									o := adapter.Step_Outcome{
										reason = r ? .Refused : .None, stop = stop, turn_ran = ran, turn_completed = done,
										evidence = transmute(bit_set[adapter.Evidence;u16])ev,
										cleanup = adapter.Cleanup_State(cl), cleanup_failed = failed, unknown_outcome = unknown,
									}
									fmt.printfln("V R %d %d %d %d %d %d %d %d %d", bit(r), int(stop), bit(ran), bit(done),
										ev, cl, bit(failed), bit(unknown), bit(fr.scalars_of(&o).refused))
								}
							}
						}
					}
				}
			}
		}
	}
	times := [10][3]u64{
		{1000, 1000, 300000}, {1000, 1001, 300000}, {1000, 1000, 300001}, {1000, 1000, 86399000},
		{1000, 86399999, 86399000}, {1000, 301000, 600000}, {1000, 301001, 600000},
		{1000, 601000, 600000}, {1000, 999, 600000}, {5, 5, 1},
	}
	for t in times {
		turn, _ := host.prompt_gate({
			acknowledged = true, owner_ok = true, granted = true, clock_ok = true, input_ok = true,
			start_ms = t[0], now_ms = t[1], deadline_ms = t[2],
		})
		fmt.printfln("V T %d %d %d %d", t[0], t[1], t[2], turn)
	}
	good := host.Prompt_Gate{
		acknowledged = true, owner_ok = true, granted = true, clock_ok = true, input_ok = true,
		start_ms = 1000, now_ms = 1000, deadline_ms = 600000,
	}
	for mask in 0 ..< 128 {
		g := good
		g.acknowledged = mask & 1 != 0
		g.owner_ok = mask & 2 != 0
		g.granted = mask & 4 != 0
		g.clock_ok = mask & 8 != 0
		g.input_ok = mask & 16 != 0
		g.cancelled = mask & 32 != 0
		g.stopped = mask & 64 != 0
		for slot in 0 ..< 3 {
			issue: host.Prompt_Issue
			if slot > 0 {_, _ = try_issue(&issue, good)}
			if slot == 2 {host.prompt_issue_finish(&issue, {})}
			_, issued := try_issue(&issue, g)
			fmt.printfln("V G %d %d %d", mask, slot, bit(issued))
		}
	}
}

main :: proc() {
	if len(os.args) == 2 && os.args[1] == "vectors" {
		vectors()
		return
	}
	driver := q.Driver(State, Expected, Action){
		name = "runhost-prompt-turns", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if count == 0 || steps == 0 {os.exit(1)}
}
