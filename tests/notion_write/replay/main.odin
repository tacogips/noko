package main

import "core:fmt"
import "core:mem"
import "core:os"
import notion "../../../odin/connectors/notion"
import q "../../../vendor/raven/quint-odin"

Input :: struct {
	op: string,
	owner: int,
	binding, grant, remote, durable, cancelled: bool,
}

Snapshot :: struct {
	cur, prev: notion.Checkpoint_State,
	accepted: bool,
}

traces, steps: int

number :: proc(row: q.Record, key: string) -> (int, q.Decode_Error) {
	return q.expect_int(q.field_value(row, key), int)
}

flag :: proc(row: q.Record, key: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(row, key))
}

decode_input :: proc(row: q.Record, _: mem.Allocator) -> (a: Input, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "prev", "inp", "accepted"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "owner", "binding", "grant", "remote", "durable", "cancelled"}) or_return
	a.op = q.expect_string(q.field_value(r, "op")) or_return
	a.owner = number(r, "owner") or_return
	a.binding = flag(r, "binding") or_return
	a.grant = flag(r, "grant") or_return
	a.remote = flag(r, "remote") or_return
	a.durable = flag(r, "durable") or_return
	a.cancelled = flag(r, "cancelled") or_return
	return a, nil
}

fields :: proc(row: q.Record, key: string) -> (s: notion.Checkpoint_State, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, key)) or_return
	q.require_exact_fields(r, {"phase", "ordinal", "chunks", "owner", "issues", "sends", "live", "sent"}) or_return
	phase := number(r, "phase") or_return
	if phase < 1 || phase > 3 {return {}, q.Decode_Fault{.Type_Mismatch, "phase", 0}}
	s.phase = notion.Checkpoint_Phase(phase)
	s.ordinal = number(r, "ordinal") or_return
	s.chunks = number(r, "chunks") or_return
	s.owner = number(r, "owner") or_return
	s.issues = number(r, "issues") or_return
	s.sends = number(r, "sends") or_return
	s.live = flag(r, "live") or_return
	s.sent = flag(r, "sent") or_return
	return s, nil
}

decode_expected :: proc(row: q.Record, _: mem.Allocator) -> (e: Snapshot, err: q.Decode_Error) {
	e.cur = fields(row, "cur") or_return
	e.prev = fields(row, "prev") or_return
	e.accepted = flag(row, "accepted") or_return
	return e, nil
}

apply_init :: proc(s: ^Snapshot, a: Input) -> bool {
	if a.op != "init" || a.owner != 0 || !a.binding || !a.grant || !a.remote || !a.durable || a.cancelled {return false}
	initial := notion.checkpoint_initial(3)
	s^ = {initial, initial, true}
	traces += 1
	return true
}

apply_step :: proc(s: ^Snapshot, a: Input) -> bool {
	if a.owner != 1 && a.owner != 2 {return false}
	op: notion.Checkpoint_Operation
	switch a.op {
	case "open": op = .Open
	case "close", "crash", "loss": op = .Close
	case "issue": op = .Issue
	case "send": op = .Send
	case "ack": op = .Ack
	case: return false
	}
	s.prev = s.cur
	s.accepted = notion.checkpoint_step(&s.cur, op, a.owner, a.binding && a.grant, a.remote, a.durable, a.cancelled)
	steps += 1
	return true
}

compare_state :: proc(diffs: ^[dynamic]q.Field_Diff, key: string, e, s: notion.Checkpoint_State) -> bool {
	ok := q.check_field(diffs, fmt.tprintf("%s.phase", key), int(e.phase), int(s.phase))
	ok = q.check_field(diffs, fmt.tprintf("%s.ordinal", key), e.ordinal, s.ordinal) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.chunks", key), e.chunks, s.chunks) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.owner", key), e.owner, s.owner) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.issues", key), e.issues, s.issues) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.sends", key), e.sends, s.sends) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.live", key), e.live, s.live) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.sent", key), e.sent, s.sent) && ok
	return ok
}

compare :: proc(s: ^Snapshot, e: Snapshot, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "accepted", e.accepted, s.accepted)
	ok = compare_state(diffs, "cur", e.cur, s.cur) && ok
	ok = compare_state(diffs, "prev", e.prev, s.prev) && ok
	return ok
}

main :: proc() {
	driver := q.Driver(Snapshot, Snapshot, Input){
		name = "notion-checkpoint",
		decode_action = decode_input,
		decode_expected = decode_expected,
		apply_init = apply_init,
		apply_step = apply_step,
		compare = compare,
		action_name = proc(a: Input) -> string {return a.op},
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if traces == 0 || steps == 0 {os.exit(1)}
}
