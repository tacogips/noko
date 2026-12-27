// Replay every policy observation from the ITF inputs. The policy package
// makes selection and admission decisions. This driver owns the model's
// synthetic directory and topic changes.
package main

import rs "../../../odin/research"
import wb "../../../odin/workboard"
import q "../../../vendor/raven/quint-odin"
import "core:mem"
import "core:os"

Op :: enum {Init, Intake, Keep, Drop, Seal, Pause, Resume, Replace, Wrong_Owner, Missing, Busy, Answer, Drone, Publish, Cancel}
OPS := [?]string{"init", "intake", "keep", "drop", "seal", "pause", "resume", "replace", "wrongOwner",
                 "missing", "busy", "answer", "drone", "publish", "cancel"}
Phase :: enum {Empty, Eligible, Gathered, Refused}
PHASES := [?]string{"empty", "eligible", "gathered", "refused"}
TOPICS :: 3
Topic_Set :: bit_set[1..=TOPICS]

Step :: struct {
	op: Op,
	id: int,
}
Image :: struct {
	dir, owner: u64,
	rev: [TOPICS]u64,
	active, present: Topic_Set,
	readable: bool,
}
Ask :: struct {
	chosen: int,
	required: Topic_Set,
	phase: Phase,
	capture: Image,
	answers, drones: int,
	failed, published, last_allowed: bool,
}
Expected :: struct {
	image: Image,
	ask: Ask,
}
State :: struct {
	image, intake: Image,
	capture: rs.Policy_Capture,
	phase: Phase,
	answers, drones: int,
	failed, published, last_allowed: bool,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (result: Step, err: q.Decode_Error) {
	q.require_exact_fields(row, {"inp", "image", "ask"}) or_return
	record := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(record, {"op", "id"}) or_return
	op := q.expect_string(q.field_value(record, "op")) or_return
	id := q.expect_int(q.field_value(record, "id"), int) or_return
	if id < 0 || id > TOPICS {return {}, fault("invalid input topic")}
	for name, i in OPS {
		if name == op {return {Op(i), id}, nil}
	}
	return {}, fault("unknown policy operation")
}

decode_set :: proc(value: q.Value) -> (result: Topic_Set, err: q.Decode_Error) {
	elements := q.expect_set(value) or_return
	out: Topic_Set
	for element in elements {
		id := q.expect_int(element, int) or_return
		if id < 1 || id > TOPICS || id in out {return {}, fault("invalid set member")}
		out += {id}
	}
	return out, nil
}

decode_image :: proc(value: q.Value) -> (result: Image, err: q.Decode_Error) {
	r := q.expect_record(value) or_return
	q.require_exact_fields(r, {"dir", "owner", "rev", "active", "present", "readable"}) or_return
	dir := q.expect_int(q.field_value(r, "dir"), u64) or_return
	owner := q.expect_int(q.field_value(r, "owner"), u64) or_return
	active := decode_set(q.field_value(r, "active")) or_return
	present := decode_set(q.field_value(r, "present")) or_return
	readable := q.expect_bool(q.field_value(r, "readable")) or_return
	revisions := q.expect_map(q.field_value(r, "rev")) or_return
	if len(revisions) != TOPICS {return {}, fault("missing revision")}
	rev: [TOPICS]u64
	seen: Topic_Set
	for entry in revisions {
		id := q.expect_int(entry.key, int) or_return
		if id < 1 || id > TOPICS || id in seen {return {}, fault("invalid revision key")}
		seen += {id}
		rev[id - 1] = q.expect_int(entry.value, u64) or_return
	}
	return {dir, owner, rev, active, present, readable}, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (result: Expected, err: q.Decode_Error) {
	image := decode_image(q.field_value(row, "image")) or_return
	r := q.expect_record(q.field_value(row, "ask")) or_return
	q.require_exact_fields(r, {"chosen", "required", "phase", "capture", "answers", "drones", "failed", "published", "lastAllowed"}) or_return
	chosen := q.expect_int(q.field_value(r, "chosen"), int) or_return
	if chosen < 0 || chosen > TOPICS {return {}, fault("invalid chosen topic")}
	required := decode_set(q.field_value(r, "required")) or_return
	phase := q.expect_string(q.field_value(r, "phase")) or_return
	capture := decode_image(q.field_value(r, "capture")) or_return
	answers := q.expect_int(q.field_value(r, "answers"), int) or_return
	drones := q.expect_int(q.field_value(r, "drones"), int) or_return
	failed := q.expect_bool(q.field_value(r, "failed")) or_return
	published := q.expect_bool(q.field_value(r, "published")) or_return
	allowed := q.expect_bool(q.field_value(r, "lastAllowed")) or_return
	for name, label in PHASES {
		if name == phase {
			return {image, {chosen, required, Phase(label), capture, answers, drones, failed, published, allowed}}, nil
		}
	}
	return {}, fault("unknown policy phase")
}

topic :: proc(id: int) -> wb.Topic_ID {
	if id < 1 || id > TOPICS {return {}}
	names := [TOPICS]string{"topic:ops", "topic:general", "topic:foreign"}
	out, _ := wb.topic_make(names[id - 1])
	return out
}

rows_of :: proc(image: Image, rows: ^[TOPICS]rs.Policy_Topic) -> int {
	n := 0
	for id in image.present {
		rows[n] = {image.owner, topic(id), image.rev[id - 1], id in image.active}
		n += 1
	}
	return n
}

apply_init :: proc(s: ^State, step: Step) -> bool {
	if step.op != .Init || step.id != 0 {return false}
	s^ = {image = {1, 7, {1, 1, 1}, {1, 2, 3}, {1, 2, 3}, true}}
	return true
}

deny :: proc(s: ^State) {
	s.phase = .Refused
	s.failed = true
	s.last_allowed = false
}

apply_step :: proc(s: ^State, step: Step) -> bool {
	id := step.id
	switch step.op {
	case .Init:
		return false
	case .Intake:
		if s.phase != .Empty || id == 0 {return false}
		rows: [TOPICS]rs.Policy_Topic
		n := rows_of(s.image, &rows)
		capture, ok := rs.policy_capture(rows[:n], {0, s.image.dir}, 7, topic(id))
		if !s.image.readable || !ok {deny(s); return true}
		s.capture = capture
		s.intake = s.image
		s.phase = .Eligible
	case .Keep, .Drop:
		if s.phase != .Eligible || id == 0 {return false}
		if step.op == .Keep && !rs.policy_keep(&s.capture, topic(id)) {deny(s)}
	case .Seal:
		if s.phase != .Eligible {return false}
		s.capture.sealed = true
		s.phase = .Gathered
	case .Pause, .Resume:
		if id == 0 || s.image.rev[id - 1] == max(u64) {return false}
		s.image.rev[id - 1] += 1
		if step.op == .Pause {s.image.active -= {id}} else {s.image.active += {id}}
		s.last_allowed = false
	case .Replace:
		if s.image.dir == max(u64) {return false}
		s.image.dir += 1
		s.last_allowed = false
	case .Wrong_Owner:
		s.image.owner = 8
		s.last_allowed = false
	case .Missing:
		if id == 0 {return false}
		s.image.present -= {id}
		s.last_allowed = false
	case .Busy:
		s.image.readable = false
		s.last_allowed = false
	case .Cancel:
		if s.published {return false}
		deny(s)
	case .Answer, .Drone, .Publish:
		if s.published {return false}
		if step.op == .Answer {
			if s.answers != s.drones || s.answers >= rs.MAX_ROUNDS {return false}
		} else if s.answers != s.drones + 1 || (step.op == .Drone && s.drones >= rs.MAX_DRONES) {return false}
		rows: [TOPICS]rs.Policy_Topic
		n := rows_of(s.image, &rows)
		if s.phase != .Gathered || !s.image.readable ||
			!rs.policy_validate(&s.capture, rows[:n], {0, s.image.dir}, 7, topic(id)) {
			deny(s)
			return true
		}
		s.last_allowed = true
		if step.op == .Answer {s.answers += 1}
		if step.op == .Drone {s.drones += 1}
		s.published = step.op == .Publish
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	chosen := 0
	required: Topic_Set
	for id in 1 ..= TOPICS {
		if s.capture.chosen.id == topic(id) {
			chosen = id
			required += {id}
		}
	}
	if s.capture.kept_general {required += {2}}
	image := q.check_field(diffs, "image", e.image, s.image)
	intake := q.check_field(diffs, "capture", e.ask.capture, s.intake)
	chosen_ok := q.check_field(diffs, "chosen", e.ask.chosen, chosen)
	required_ok := q.check_field(diffs, "required", e.ask.required, required)
	phase := q.check_field(diffs, "phase", e.ask.phase, s.phase)
	chosen_fact, general_fact: rs.Policy_Topic
	identity: rs.Policy_Identity
	if e.ask.chosen != 0 {
		chosen_fact = {e.ask.capture.owner, topic(e.ask.chosen), e.ask.capture.rev[e.ask.chosen - 1], true}
		identity.inode = e.ask.capture.dir
		if e.ask.chosen != 2 && 2 in e.ask.capture.active && 2 in e.ask.capture.present {
			general_fact = {e.ask.capture.owner, topic(2), e.ask.capture.rev[1], true}
		}
	}
	chosen_fits := q.check_field(diffs, "captured chosen", chosen_fact, s.capture.chosen)
	general_fits := q.check_field(diffs, "captured optional general", general_fact, s.capture.general)
	identity_fits := q.check_field(diffs, "captured directory", identity, s.capture.identity)
	answers := q.check_field(diffs, "answers", e.ask.answers, s.answers)
	drones := q.check_field(diffs, "drones", e.ask.drones, s.drones)
	failed := q.check_field(diffs, "failed", e.ask.failed, s.failed)
	published := q.check_field(diffs, "published", e.ask.published, s.published)
	last := q.check_field(diffs, "lastAllowed", e.ask.last_allowed, s.last_allowed)
	return image && intake && chosen_ok && required_ok && phase && answers && drones && failed &&
		published && last && chosen_fits && general_fits && identity_fits
}

action_name :: proc(step: Step) -> string {
	return OPS[int(step.op)]
}

main :: proc() {
	driver := q.Driver(State, Expected, Step) {
		name = "source_policy",
		decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare, action_name = action_name,
	}
	os.exit(q.run_cli(driver))
}
