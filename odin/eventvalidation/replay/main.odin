package main

// ITF replay of odin/eventvalidation/eventvalidation.qnt through the public
// production decisions. Trace text is untrusted data: names are decoded to
// enums and integers are range checked. Each state is rebuilt from the recorded
// inputs alone. Expected fields are decoded apart, compared after every step
// and never written into the state. This consumer has no writer and no launcher,
// so both counts stay zero. It builds targeted mutants with
// -define:EVENTVALIDATION_MUTANT=NAME, see mutant.odin.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import ev ".."

STATE_VARS := [?]string{"inp", "st", "diags", "reads", "exitCode", "writes", "launches"}
INP_FIELDS := [?]string{"op", "flag", "status", "rules", "ordinal", "res"}
ST_FIELDS := [?]string{"phase", "verdict", "rules", "consumed", "misses"}

PHASES := [ev.Phase]string {
	.Start      = "start",
	.Parsed     = "parsed",
	.Scoped     = "scoped",
	.Authorized = "authorized",
	.Reading    = "reading",
	.Settled    = "settled",
	.Published  = "published",
}

VERDICTS := [ev.Verdict]string {
	.Pending     = "pending",
	.Success     = "success",
	.Diagnostics = "diagnostics",
	.Usage       = "usage",
	.Failure     = "failure",
}

STATUSES := [ev.Config_Status]string {
	.Failed   = "failed",
	.Rejected = "rejected",
	.Clean    = "clean",
}

RESOLUTIONS := [ev.Resolution]string {
	.Unresolved  = "unresolved",
	.Live        = "live",
	.Absent      = "absent",
	.Deactivated = "deactivated",
	.Refused     = "refused",
}

Op :: enum u8 {
	Init,
	Parse,
	Load,
	Authorize,
	Open,
	Resolve,
	Close,
	Publish,
	Reset,
}

OPS := [Op]string {
	.Init      = "init",
	.Parse     = "parse",
	.Load      = "load",
	.Authorize = "authorize",
	.Open      = "open",
	.Resolve   = "resolve",
	.Close     = "close",
	.Publish   = "publish",
	.Reset     = "reset",
}

Action :: struct {
	op:             Op,
	flag:           bool,
	status:         ev.Config_Status,
	rules, ordinal: int,
	resolution:     ev.Resolution,
}

Run :: struct {
	machine: ev.Machine,
	diags:   [dynamic]int,
	reads:   int,
	exit:    int,
}

Expected :: struct {
	phase, verdict:          string,
	rules, consumed, misses: int,
	diags:                   string,
	reads, exit:             int,
	writes, launches:        int,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: int, detail: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < lo || x > hi {return 0, fault(detail)}
	return x, nil
}

named :: proc($E: typeid, v: q.Value, names: [E]string, detail: string) -> (out: E, err: q.Decode_Error) {
	text := q.expect_string(v) or_return
	for name, each in names {
		if name == text {return each, nil}
	}
	return out, fault(detail)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (out: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	out.op = named(Op, q.field_value(inp, "op"), OPS, "unknown op") or_return
	out.flag = q.expect_bool(q.field_value(inp, "flag")) or_return
	out.status = named(ev.Config_Status, q.field_value(inp, "status"), STATUSES, "unknown status") or_return
	out.rules = ranged(q.field_value(inp, "rules"), 0, 3, "rules outside the model alphabet") or_return
	out.ordinal = ranged(q.field_value(inp, "ordinal"), 0, 3, "ordinal outside the model alphabet") or_return
	out.resolution = named(ev.Resolution, q.field_value(inp, "res"), RESOLUTIONS, "unknown resolution") or_return
	return
}

join :: proc(values: []int, a: mem.Allocator) -> string {
	b := strings.builder_make(a)
	for value in values {
		fmt.sbprintf(&b, "%d,", value)
	}
	return strings.to_string(b)
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	r.phase = q.expect_string(q.field_value(st, "phase")) or_return
	r.verdict = q.expect_string(q.field_value(st, "verdict")) or_return
	r.rules = ranged(q.field_value(st, "rules"), 0, 3, "rules outside the model alphabet") or_return
	r.consumed = ranged(q.field_value(st, "consumed"), 0, 3, "consumed outside the model alphabet") or_return
	r.misses = ranged(q.field_value(st, "misses"), 0, 3, "misses outside the model alphabet") or_return
	items := q.expect_list(q.field_value(row, "diags")) or_return
	values := make([]int, len(items), a)
	for item, i in items {
		values[i] = ranged(item, 0, 100, "diagnostic outside the model alphabet") or_return
	}
	r.diags = join(values, a)
	r.reads = ranged(q.field_value(row, "reads"), 0, 1, "reads outside the model alphabet") or_return
	r.exit = ranged(q.field_value(row, "exitCode"), -1, 2, "exit outside the model alphabet") or_return
	r.writes = ranged(q.field_value(row, "writes"), 0, 0, "a write was modeled") or_return
	r.launches = ranged(q.field_value(row, "launches"), 0, 0, "a launch was modeled") or_return
	return
}

apply_init :: proc(r: ^Run, action: Action) -> bool {
	if action.op != .Init {return false}
	ev.reset(&r.machine)
	clear(&r.diags)
	r.reads, r.exit = 0, -1
	return true
}

apply_step :: proc(r: ^Run, a: Action) -> bool {
	switch a.op {
	case .Init:
		return false
	case .Parse:
		ev.parse(&r.machine, a.flag)
	case .Load:
		decide_load(r, a.status, a.rules)
	case .Authorize:
		if decide_authorize(r, a.flag) {r.reads += 1}
	case .Open:
		ev.open(&r.machine, a.flag)
	case .Resolve:
		if miss := decide_resolve(r, a.ordinal, a.resolution); miss != .None {
			append(&r.diags, a.ordinal * 10 + int(miss))
		}
	case .Close:
		decide_close(r, a.flag)
	case .Publish:
		r.exit = ev.publish(&r.machine, a.flag)
	case .Reset:
		decide_reset(r)
	}
	return true
}

compare :: proc(r: ^Run, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	m := r.machine
	got := join(r.diags[:], context.temp_allocator)
	ok := q.check_field(diffs, "phase", expected.phase, PHASES[m.phase])
	ok = q.check_field(diffs, "verdict", expected.verdict, VERDICTS[m.verdict]) && ok
	ok = q.check_field(diffs, "rules", expected.rules, m.rules) && ok
	ok = q.check_field(diffs, "consumed", expected.consumed, m.consumed) && ok
	ok = q.check_field(diffs, "misses", expected.misses, m.misses) && ok
	ok = q.check_field(diffs, "diags", expected.diags, got) && ok
	ok = q.check_field(diffs, "reads", expected.reads, r.reads) && ok
	ok = q.check_field(diffs, "exitCode", expected.exit, r.exit) && ok
	ok = q.check_field(diffs, "writes", expected.writes, 0) && ok
	ok = q.check_field(diffs, "launches", expected.launches, 0) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	return OPS[action.op]
}

cleanup :: proc(r: ^Run) {
	delete(r.diags)
	r.diags = nil
}

main :: proc() {
	driver := q.Driver(Run, Expected, Action) {
		name            = "eventvalidation",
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
