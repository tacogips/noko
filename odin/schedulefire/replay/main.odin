package main

// ITF replay of odin/schedulefire/model.qnt through spec_make, init, tick and
// settle with a schedule that matches every second. State is rebuilt from the
// recorded inputs alone. The production mutants are built with
// -define:SCHEDULES_MUTANT=NAME.

import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import sch "../../eventschedules"
import oc "../../occurrence"
import sf ".."

// Model second 0.
BASE :: i64(1_800_000_000)

STATE_VARS := [?]string{"inp", "st", "fired", "startedOver"}
INP_FIELDS := [?]string{"op", "policy", "cap", "now", "room", "busy", "launches"}
ST_FIELDS := [?]string{
	"lastChecked", "current", "queue", "queued", "skipped", "hasNext", "hasCurrent", "blocked",
	"policy", "cap", "now", "active", "act", "second", "ignoreActive",
}

Op :: enum u8 {
	Init,
	Configure,
	Pass,
	Settle_Ok,
	Settle_Busy,
	Settle_Locked,
	Run_Ends,
}

OPS := [Op]string {
	.Init        = "init",
	.Configure   = "configure",
	.Pass        = "pass",
	.Settle_Ok   = "settleOk",
	.Settle_Busy = "settleBusy",
	.Settle_Locked = "settleLocked",
	.Run_Ends    = "runEnds",
}

Action :: struct {
	op:             Op,
	policy:         oc.Policy,
	cap:            u32,
	now:            i64,
	room, launches: bool,
}

Run :: struct {
	spec:                 sf.Spec,
	state:                sf.State,
	policy:               oc.Policy,
	now:                  i64,
	active, started_over: u32,
	act:                  sf.Act,
	second:               i64,
	fired:                [dynamic]i64,
}

// lifetime: the strings are cloned into the step allocator.
Expected :: struct {
	act, queue, fired:                  string,
	last_checked, current, second, now: i64,
	queued, skipped, active, over:      i64,
	has_next, has_current, blocked:     bool,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

policy_of :: proc(name: string) -> (oc.Policy, bool) {
	switch name {
	case "skip": return .Skip, true
	case "queue": return .Queue, true
	case "cancelRunning": return .Cancel_Running, true
	case "concurrent": return .Concurrent, true
	}
	return .Skip, false
}

number :: proc(row: q.Record, name: string) -> (i64, q.Decode_Error) {
	return q.expect_int(q.field_value(row, name), i64)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (out: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	op := q.expect_string(q.field_value(inp, "op")) or_return
	known := false
	for name, each in OPS {
		if name == op {out.op, known = each, true}
	}
	if !known {return out, fault("unknown op")}
	policy, named := policy_of(q.expect_string(q.field_value(inp, "policy")) or_return)
	if !named {return out, fault("unknown policy")}
	out.policy = policy
	cap := number(inp, "cap") or_return
	if cap < 0 || cap > 1000 {return out, fault("cap out of range")}
	out.cap = u32(cap)
	out.now = number(inp, "now") or_return
	out.room = q.expect_bool(q.field_value(inp, "room")) or_return
	out.launches = q.expect_bool(q.field_value(inp, "launches")) or_return
	return
}

listed :: proc(items: []i64, a: mem.Allocator) -> string {
	b := strings.builder_make(a)
	for item in items {
		strings.write_i64(&b, item)
		strings.write_byte(&b, ',')
	}
	return strings.to_string(b)
}

decode_list :: proc(v: q.Value, a: mem.Allocator) -> (out: string, err: q.Decode_Error) {
	items := q.expect_list(v) or_return
	b := strings.builder_make(a)
	for item in items {
		strings.write_i64(&b, q.expect_int(item, i64) or_return)
		strings.write_byte(&b, ',')
	}
	return strings.to_string(b), nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	act := q.expect_string(q.field_value(st, "act")) or_return
	r.act = strings.clone(act, a)
	r.queue = decode_list(q.field_value(st, "queue"), a) or_return
	r.fired = decode_list(q.field_value(row, "fired"), a) or_return
	r.last_checked = number(st, "lastChecked") or_return
	r.current = number(st, "current") or_return
	r.second = number(st, "second") or_return
	r.now = number(st, "now") or_return
	r.queued = number(st, "queued") or_return
	r.skipped = number(st, "skipped") or_return
	r.active = number(st, "active") or_return
	r.over = number(row, "startedOver") or_return
	r.has_next = q.expect_bool(q.field_value(st, "hasNext")) or_return
	r.has_current = q.expect_bool(q.field_value(st, "hasCurrent")) or_return
	r.blocked = q.expect_bool(q.field_value(st, "blocked")) or_return
	return
}

configure :: proc(r: ^Run, policy: oc.Policy, cap: u32) -> bool {
	schedule := sch.parse("* * * * * *") or_return
	r.spec, _ = sf.spec_make(schedule, policy, cap)
	r.state = sf.init(&r.spec, BASE - 1)
	r.policy = policy
	r.now, r.second = 0, 0
	r.active, r.started_over = 0, 0
	r.act = .None
	clear(&r.fired)
	return true
}

apply_init :: proc(r: ^Run, a: Action) -> bool {
	if a.op != .Init {return false}
	return configure(r, .Skip, 0)
}

apply_step :: proc(r: ^Run, a: Action) -> bool {
	switch a.op {
	case .Init:
		return false
	case .Configure:
		return configure(r, a.policy, a.cap)
	case .Pass:
		r.now = a.now
		act, second := sf.tick(&r.state, &r.spec, BASE + a.now, r.active, a.room)
		r.act = act
		// Without a current occurrence the returned second is zero.
		r.second = second - BASE if r.state.has_current else 0
	case .Settle_Ok:
		r.now = a.now
		current := r.state.current - BASE
		sf.settle(&r.state, &r.spec, BASE + a.now, false)
		if a.launches {
			r.started_over = max(r.started_over, r.active)
			r.active += 1
		}
		if _, err := append(&r.fired, current); err != nil {return false}
		r.act, r.second = .None, 0
	case .Settle_Busy:
		r.now = a.now
		sf.settle(&r.state, &r.spec, BASE + a.now, true)
		r.act, r.second = .None, 0
	case .Settle_Locked:
		// The host makes no production call; the next pass shows what was kept.
		r.now = a.now
		r.act, r.second = .None, 0
	case .Run_Ends:
		if r.active == 0 {return false}
		r.active -= 1
		r.act, r.second = .None, 0
	}
	return true
}

act_name :: proc(a: sf.Act) -> string {
	switch a {
	case .None: return "none"
	case .Fire: return "fire"
	case .Cancel: return "cancel"
	}
	return ""
}

compare :: proc(r: ^Run, x: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	s := &r.state
	queue: [sf.QUEUE_MAX]i64
	for i in 0 ..< s.queued {
		queue[i] = s.queue[i] - BASE
	}
	current: i64 = s.current - BASE if s.has_current else 0
	ok := q.check_field(diffs, "act", x.act, act_name(r.act))
	ok = q.check_field(diffs, "second", x.second, r.second) && ok
	ok = q.check_field(diffs, "now", x.now, r.now) && ok
	ok = q.check_field(diffs, "lastChecked", x.last_checked, s.last_checked - BASE) && ok
	ok = q.check_field(diffs, "current", x.current, current) && ok
	ok = q.check_field(diffs, "queue", x.queue, listed(queue[:s.queued], context.temp_allocator)) && ok
	ok = q.check_field(diffs, "queued", x.queued, i64(s.queued)) && ok
	ok = q.check_field(diffs, "skipped", x.skipped, i64(s.skipped)) && ok
	ok = q.check_field(diffs, "hasNext", x.has_next, s.has_next) && ok
	ok = q.check_field(diffs, "hasCurrent", x.has_current, s.has_current) && ok
	ok = q.check_field(diffs, "blocked", x.blocked, s.blocked) && ok
	ok = q.check_field(diffs, "active", x.active, i64(r.active)) && ok
	ok = q.check_field(diffs, "startedOver", x.over, i64(r.started_over)) && ok
	ok = q.check_field(diffs, "fired", x.fired, listed(r.fired[:], context.temp_allocator)) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return OPS[a.op]
}

cleanup :: proc(r: ^Run) {
	delete(r.fired)
	r^ = {}
}

main :: proc() {
	driver := q.Driver(Run, Expected, Action) {
		name            = "schedules",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	os.exit(q.run_cli(driver))
}
