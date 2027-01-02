package main

// Replay of odin/tuicontrol/desk.qnt. Only the recorded inputs drive the public
// production procedures; every state field and returned value is compared.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import tc "../../../odin/tuicontrol"

LIMIT :: 1_000_000
PLACES :: tc.DESK_CHILDREN
ID_TEXT := [3]string{"", "1", "2"}

Action :: struct {
	name:                                              string,
	init:                                              bool,
	act:                                               tc.Act,
	subject:                                           tc.Subject,
	eligible, permitted, shown, offered, alone, started: bool,
	bytes, place:                                      int,
}

// What the last step returned: None and -1 when it had nothing to return.
Fired :: struct {
	act:     tc.Act,
	subject: tc.Subject,
	place:   int,
}

Replay_State :: struct {
	desk:  tc.Desk,
	fired: Fired,
}

ACTS := [tc.Act]string {
	.None = "None", .Send = "Send", .Cancel = "Cancel", .Approve = "Approve", .Reject = "Reject",
	.Answer_Yes = "Answer_Yes", .Answer_No = "Answer_No",
}
PHASES := [tc.Desk_Phase]string{.Idle = "Idle", .Armed = "Armed", .Ready = "Ready"}
NOTICES := [tc.Desk_Notice]string {
	.None = "None", .Not_Done = "Not_Done", .Changed = "Changed", .Not_Eligible = "Not_Eligible",
	.In_Progress = "In_Progress", .Full = "Full", .Repeat_Key = "Repeat_Key", .No_Launch = "No_Launch",
	.Empty = "Empty", .Not_Started = "Not_Started",
}
OPS := [?]string{"init", "arm", "drawn", "back", "refreshed", "confirm", "send", "ended"}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

number :: proc(value: q.Value) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(value, i64) or_return
	if x < -1 || x > LIMIT {return 0, fault("number outside the model bounds")}
	return int(x), nil
}

named :: proc(value: q.Value, names: [$E]string) -> (out: E, err: q.Decode_Error) {
	name := q.expect_string(value) or_return
	for candidate, e in names {
		if candidate == name {return e, nil}
	}
	return out, fault("unknown name")
}

subject_of :: proc(value: q.Value) -> (out: tc.Subject, err: q.Decode_Error) {
	record := q.expect_record(value) or_return
	id := number(q.field_value(record, "id")) or_return
	stamp := number(q.field_value(record, "stamp")) or_return
	if id < 0 || id >= len(ID_TEXT) || stamp < 0 {return {}, fault("subject outside the model bounds")}
	if id == 0 {return {}, nil}
	made, ok := tc.subject_make(ID_TEXT[id], u64(stamp))
	if !ok {return {}, fault("subject refused")}
	return made, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (out: Action, err: q.Decode_Error) {
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	op := q.expect_string(q.field_value(inp, "op")) or_return
	for name in OPS {
		if name == op {out.name = name}
	}
	if out.name == "" {return out, fault("unknown op")}
	out.init = out.name == "init"
	out.act = named(q.field_value(inp, "act"), ACTS) or_return
	out.subject = subject_of(q.field_value(inp, "subject")) or_return
	out.eligible = q.expect_bool(q.field_value(inp, "eligible")) or_return
	out.permitted = q.expect_bool(q.field_value(inp, "permitted")) or_return
	out.shown = q.expect_bool(q.field_value(inp, "shown")) or_return
	out.offered = q.expect_bool(q.field_value(inp, "offered")) or_return
	out.alone = q.expect_bool(q.field_value(inp, "alone")) or_return
	out.started = q.expect_bool(q.field_value(inp, "started")) or_return
	out.bytes = number(q.field_value(inp, "bytes")) or_return
	out.place = number(q.field_value(inp, "place")) or_return
	return
}

View :: struct {
	phase:    tc.Desk_Phase,
	act:      tc.Act,
	subject:  tc.Subject,
	notice:   tc.Desk_Notice,
	children: [PLACES]tc.Desk_Child,
	fired:    Fired,
	answers:  int, // one bit for each live answer subject
}

// One bit for each of the four model subjects.
bit_of :: proc(s: tc.Subject) -> int {
	if s.used != 1 || s.stamp < 1 || s.stamp > 2 {return 1 << 8}
	id := int(s.id[0]) - '0'
	return 1 << uint((id - 1) * 2 + int(s.stamp) - 1)
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: View, err: q.Decode_Error) {
	st := q.expect_record(q.field_value(row, "st")) or_return
	e.phase = named(q.field_value(st, "phase"), PHASES) or_return
	e.act = named(q.field_value(st, "act"), ACTS) or_return
	e.subject = subject_of(q.field_value(st, "subject")) or_return
	e.notice = named(q.field_value(st, "notice"), NOTICES) or_return
	children := q.expect_list(q.field_value(st, "children")) or_return
	if len(children) != PLACES {return e, fault("wrong number of places")}
	for value, i in children {
		record := q.expect_record(value) or_return
		e.children[i].act = named(q.field_value(record, "act"), ACTS) or_return
		e.children[i].subject = subject_of(q.field_value(record, "subject")) or_return
	}
	fired := q.expect_record(q.field_value(st, "fired")) or_return
	e.fired.act = named(q.field_value(fired, "act"), ACTS) or_return
	e.fired.subject = subject_of(q.field_value(fired, "subject")) or_return
	e.fired.place = number(q.field_value(fired, "place")) or_return
	answers := q.expect_set(q.field_value(st, "answers")) or_return
	for value in answers {
		subject := subject_of(value) or_return
		e.answers |= bit_of(subject)
	}
	return
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if !a.init {return false}
	s^ = {fired = {place = -1}}
	return true
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.init {return false}
	s.fired = {place = -1}
	switch a.name {
	case "arm":
		tc.desk_arm(&s.desk, a.act, a.subject, a.eligible, a.permitted)
	case "drawn":
		tc.desk_drawn(&s.desk, a.shown)
	case "back":
		tc.desk_back(&s.desk)
	case "refreshed":
		tc.desk_refreshed(&s.desk, a.offered)
	case "confirm":
		act, subject, place := tc.desk_confirm(&s.desk, a.alone)
		s.fired = {act, subject, place}
	case "send":
		place := tc.desk_send(&s.desk, a.subject, a.bytes, a.permitted, a.alone)
		if place >= 0 {s.fired = {.Send, a.subject, place}}
	case "ended":
		tc.desk_ended(&s.desk, a.place, a.started)
	case:
		return false
	}
	return true
}

compare :: proc(s: ^Replay_State, e: View, diffs: ^[dynamic]q.Field_Diff) -> bool {
	d := &s.desk
	answers := 0
	for child in d.children {
		if child.act == .Answer_Yes || child.act == .Answer_No {answers |= bit_of(child.subject)}
	}
	ok := q.check_field(diffs, "phase", e.phase, d.phase)
	ok = q.check_field(diffs, "act", e.act, d.act) && ok
	ok = q.check_field(diffs, "subject", e.subject, d.subject) && ok
	ok = q.check_field(diffs, "notice", e.notice, d.notice) && ok
	ok = q.check_field(diffs, "children", e.children, d.children) && ok
	ok = q.check_field(diffs, "fired", e.fired, s.fired) && ok
	ok = q.check_field(diffs, "answers", e.answers, answers) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.name
}

main :: proc() {
	driver := q.Driver(Replay_State, View, Action) {
		name            = "desk",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
