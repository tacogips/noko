package main

import "core:fmt"
import "core:mem"
import "core:os"
import jobs "../../../odin/topicjobs"
import wb "../../../odin/workboard"
import q "../../../vendor/raven/quint-odin"

Op :: enum {Init, Run_Job, Claim, Start, Finish, Pause, Resume, Rebind, Feedback, Accept, Dismiss}
NAMES := [Op]string{.Init = "init", .Run_Job = "run", .Claim = "claim", .Start = "start", .Finish = "finish",
	.Pause = "pause", .Resume = "resume", .Rebind = "rebind", .Feedback = "feedback",
	.Accept = "accept", .Dismiss = "dismiss"}

Input :: struct {
	op: Op,
	base, grant, delivery: i64,
}

Expected :: struct {
	stage, result, choice: string,
	policy, bound, schedule, generation, memory, pinned, pinned_gen, starts, feedback, winner, decisions: i64,
	active: bool,
}

Run :: struct {
	image: ^jobs.Image,
	live: jobs.Authority,
	id, starts, decisions: u64,
	result: jobs.Failure,
	memory: jobs.Memory_Pin,
}

number :: proc(r: q.Record, field: string) -> (i64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), i64)
}

decode_action :: proc(row: q.Record, _: mem.Allocator) -> (input: Input, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "input")) or_return
	op := q.expect_string(q.field_value(r, "op")) or_return
	for name, i in NAMES {
		if op != name {continue}
		input.op = i
		input.base = number(r, "base") or_return
		input.grant = number(r, "grant") or_return
		input.delivery = number(r, "delivery") or_return
		return
	}
	return {}, q.Decode_Fault{.Type_Mismatch, "unknown operation", 0}
}

decode_expected :: proc(row: q.Record, _: mem.Allocator) -> (x: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "row")) or_return
	x.stage = q.expect_string(q.field_value(r, "stage")) or_return
	x.result = q.expect_string(q.field_value(r, "result")) or_return
	x.choice = q.expect_string(q.field_value(r, "choice")) or_return
	x.active = q.expect_bool(q.field_value(r, "active")) or_return
	x.policy = number(r, "policy") or_return
	x.bound = number(r, "bound") or_return
	x.schedule = number(r, "schedule") or_return
	x.generation = number(r, "generation") or_return
	x.memory = number(r, "memory") or_return
	x.pinned = number(r, "pinned") or_return
	x.pinned_gen = number(r, "pinnedGen") or_return
	x.starts = number(r, "starts") or_return
	x.feedback = number(r, "feedback") or_return
	x.winner = number(r, "winner") or_return
	x.decisions = number(r, "decisions") or_return
	return
}

apply_init :: proc(r: ^Run, a: Input) -> bool {
	if a.op != .Init {return false}
	image, err := new(jobs.Image)
	if err != nil {return false}
	r.image = image
	topic := wb.topic_make("topic:alpha") or_return
	r.live = {subject = {device = 1, inode = 2, bot = 3, topic = topic, kind = .Upkeep}, active = true, policy = 1}
	r.memory = {revision = 5, version = 5}
	r.result = jobs.binding_add(image, r.live, {
		owner = "local", id = "12345678901234567890123456789012", name = "upkeep", workflow = "plan",
		task = "inspect", revision = 1, policy = .Queue, cap = 1, step_minutes = 1,
	}, {}).failure
	return true
}

apply_step :: proc(r: ^Run, a: Input) -> bool {
	if a.base < 0 || a.grant < 0 || a.delivery < 0 {return false}
	image := r.image
	live := r.live
	live.generation = u64(a.grant)
	row := jobs.binding(image, live.subject)
	o := jobs.occurrence(image, live.subject, r.id)
	cmd := jobs.Request{id = u64(a.delivery), base = a.base, target = r.id}
	result := jobs.Result{failure = .None}
	switch a.op {
	case .Init: return false
	case .Pause, .Resume:
		r.live.policy += 1
		r.live.active = a.op == .Resume
	case .Rebind:
		cmd.action = .Rebind
		result = jobs.grant_update(image, live, cmd)
	case .Run_Job:
		cmd.action, cmd.target = .Run, 0
		result = jobs.admit(image, live, {
			subject = live.subject, second = 1, fired_at = 1, manual = cmd,
			pins = {policy = live.policy, generation = live.generation, schedule = row.record.revision,
			        link = row.record.link, memory = r.memory},
		})
		if result.failure == .None {r.id = result.id}
	case .Claim:
		result = jobs.claim(image, live, r.id)
	case .Start:
		if o == nil {
			result.failure = .Missing
		} else if o.stage != .Claimed {
			result.failure = .Conflict
		} else if !jobs.pins_current(row, live, o.pins) {
			result.failure = .Denied
		} else {
			result = jobs.dispatched(image, live.subject, r.id, o.attempt, "evt-replay", 1)
			if result.changed {r.starts += 1}
		}
	case .Finish:
		if o == nil {
			result.failure = .Missing
		} else {
			result = jobs.finish(image, live.subject, r.id, o.attempt, o.event_receipt, o.run_number, .Succeeded)
		}
	case .Feedback:
		cmd.action, cmd.rating = .Feedback, .Too_Frequent
		result = jobs.feedback_record(image, live, cmd)
	case .Accept, .Dismiss:
		cmd.action = .Accept if a.op == .Accept else .Dismiss
		if image.suggestion_count > 0 {
			s := &image.suggestions[0]
			cmd.target, cmd.digest = s.id, s.digest
		}
		result = jobs.resolve(image, live, cmd, 1)
		if result.changed {r.decisions += 1}
	}
	r.result = result.failure
	return true
}

compare :: proc(r: ^Run, x: Expected, d: ^[dynamic]q.Field_Diff) -> bool {
	row := jobs.binding(r.image, r.live.subject)
	item := jobs.occurrence(r.image, r.live.subject, r.id)
	occ := item^ if item != nil else jobs.Occurrence{}
	suggestion := r.image.suggestions[0]
	fact := r.image.feedback[0]
	a := context.temp_allocator
	ok := q.check_field(d, "stage", x.stage, fmt.aprintf("%v", occ.stage, allocator = a))
	ok = q.check_field(d, "result", x.result, fmt.aprintf("%v", r.result, allocator = a)) && ok
	ok = q.check_field(d, "choice", x.choice, fmt.aprintf("%v", suggestion.choice, allocator = a)) && ok
	ok = q.check_field(d, "active", x.active, r.live.active) && ok
	ok = q.check_field(d, "policy", x.policy, i64(r.live.policy)) && ok
	ok = q.check_field(d, "bound", x.bound, i64(row.policy)) && ok
	ok = q.check_field(d, "schedule", x.schedule, row.record.revision) && ok
	ok = q.check_field(d, "generation", x.generation, i64(row.generation)) && ok
	ok = q.check_field(d, "memory", x.memory, i64(occ.pins.memory.revision if item != nil else r.memory.revision)) && ok
	ok = q.check_field(d, "pinned", x.pinned, occ.pins.schedule) && ok
	ok = q.check_field(d, "pinnedGen", x.pinned_gen, i64(occ.pins.generation)) && ok
	ok = q.check_field(d, "starts", x.starts, i64(r.starts)) && ok
	ok = q.check_field(d, "feedback", x.feedback, i64(fact.command.id)) && ok
	ok = q.check_field(d, "winner", x.winner, i64(suggestion.decision.id)) && ok
	ok = q.check_field(d, "decisions", x.decisions, i64(r.decisions)) && ok
	return ok
}

main :: proc() {
	driver := q.Driver(Run, Expected, Input){
		name = "topic-jobs", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = proc(a: Input) -> string {return NAMES[a.op]},
		cleanup = proc(r: ^Run) {free(r.image); r^ = {}},
	}
	os.exit(q.run_cli(driver))
}
