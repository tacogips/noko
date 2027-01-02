package main

// ITF replay of odin/eventsserve/model.qnt through the public production
// procedures. State is rebuilt from the recorded inputs alone. Expected fields
// are decoded apart and compared after every step. Targeted mutants are built
// with -define:EVENTSSERVE_MUTANT=NAME, see mutant.odin.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import evs ".."

STATE_VARS := [?]string{"inp", "st", "receipts", "before"}
INP_FIELDS := [?]string{"op", "serving", "readOnly", "limit", "source", "event", "wellFormed"}
ST_FIELDS := [?]string {
	"serving",
	"readOnly",
	"limitEnabled",
	"limitLeft",
	"processed",
	"stopped",
	"cancelled",
	"userStoreWrites",
	"lastOutcome",
	"lastError",
}

CONFIGURED_SOURCE :: "a"
CONFIGURED_RULE :: "r"
SOURCES := [?]string{"", "a", "b"}
EVENTS := [?]string{"", "e1", "e2", "e3"}

Op :: enum u8 {
	Init,
	Configure,
	Offer,
	Cancel,
}

OPS := [Op]string {
	.Init      = "init",
	.Configure = "configure",
	.Offer     = "offer",
	.Cancel    = "cancel",
}

Action :: struct {
	op:          Op,
	serving:     bool,
	read_only:   bool,
	well_formed: bool,
	limit:       int,
	source:      string, // one of SOURCES
	event:       string, // one of EVENTS
}

Run :: struct {
	serving, read_only, cancelled: bool,
	tracker:                       evs.Limit_Tracker,
	keys:                          [dynamic]evs.Key,
	writes:                        int,
	outcome, error:                string,
	before_receipts:               int,
	before_writes:                 int,
	before_left:                   int,
}

Expected :: struct {
	serving, read_only, limit_enabled, stopped, cancelled: bool,
	limit_left, processed, writes:                         int,
	outcome, error, receipts:                              string,
	before_receipts, before_writes, before_left:           int,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: int, detail: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < lo || x > hi {return 0, fault(detail)}
	return x, nil
}

// The returned string is one of the known constants, never trace storage.
one_of :: proc(v: q.Value, known: []string, detail: string) -> (out: string, err: q.Decode_Error) {
	text := q.expect_string(v) or_return
	for each in known {
		if each == text {return each, nil}
	}
	return "", fault(detail)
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
	out.serving = q.expect_bool(q.field_value(inp, "serving")) or_return
	out.read_only = q.expect_bool(q.field_value(inp, "readOnly")) or_return
	out.well_formed = q.expect_bool(q.field_value(inp, "wellFormed")) or_return
	out.limit = ranged(q.field_value(inp, "limit"), 0, 3, "limit outside the model alphabet") or_return
	out.source = one_of(q.field_value(inp, "source"), SOURCES[:], "unknown source") or_return
	out.event = one_of(q.field_value(inp, "event"), EVENTS[:], "unknown event") or_return
	return
}

join_key :: proc(b: ^strings.Builder, source, event, rule: string) {
	fmt.sbprintf(b, "%s/%s/%s,", source, event, rule)
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	r.serving = q.expect_bool(q.field_value(st, "serving")) or_return
	r.read_only = q.expect_bool(q.field_value(st, "readOnly")) or_return
	r.limit_enabled = q.expect_bool(q.field_value(st, "limitEnabled")) or_return
	r.stopped = q.expect_bool(q.field_value(st, "stopped")) or_return
	r.cancelled = q.expect_bool(q.field_value(st, "cancelled")) or_return
	r.limit_left = ranged(q.field_value(st, "limitLeft"), 0, 3, "limit outside the model") or_return
	r.processed = ranged(q.field_value(st, "processed"), 0, 100, "processed outside the model") or_return
	r.writes = ranged(q.field_value(st, "userStoreWrites"), 0, 100, "writes outside the model") or_return
	r.outcome = strings.clone(q.expect_string(q.field_value(st, "lastOutcome")) or_return, a)
	r.error = strings.clone(q.expect_string(q.field_value(st, "lastError")) or_return, a)
	items := q.expect_list(q.field_value(row, "receipts")) or_return
	b := strings.builder_make(a)
	for item in items {
		key := q.expect_record(item) or_return
		source := q.expect_string(q.field_value(key, "source")) or_return
		event := q.expect_string(q.field_value(key, "event")) or_return
		rule := q.expect_string(q.field_value(key, "rule")) or_return
		join_key(&b, source, event, rule)
	}
	r.receipts = strings.to_string(b)
	before := q.expect_record(q.field_value(row, "before")) or_return
	r.before_receipts = ranged(q.field_value(before, "receipts"), 0, 100, "count outside the model") or_return
	r.before_writes = ranged(q.field_value(before, "writes"), 0, 100, "writes outside the model") or_return
	r.before_left = ranged(q.field_value(before, "left"), 0, 3, "limit outside the model") or_return
	return
}

configure :: proc(r: ^Run, a: Action) {
	r.serving, r.read_only, r.cancelled = a.serving, a.read_only, false
	r.tracker = evs.limit_init(a.limit)
	r.writes = 0
	r.outcome, r.error = "none", "none"
	r.before_receipts, r.before_writes, r.before_left = len(r.keys), 0, a.limit
}

apply_init :: proc(r: ^Run, action: Action) -> bool {
	if action.op != .Init {return false}
	clear(&r.keys)
	configure(r, {})
	return true
}

observe_before :: proc(r: ^Run) {
	r.before_receipts, r.before_writes, r.before_left = len(r.keys), r.writes, r.tracker.remaining
}

// The order of the host: stopped, parse, source, duplicate, count.
offer :: proc(r: ^Run, a: Action) {
	observe_before(r)
	r.outcome, r.error = "none", "none"
	if r.tracker.stopped {
		r.error = "stopped"
		return
	}
	text := `{"payload":1}` if a.well_formed else `{`
	d, parsed := evs.parse(transmute([]u8)text, context.allocator)
	if !parsed {
		r.error = "malformed"
		return
	}
	defer evs.destroy(&d)
	envelope := evs.Envelope{source_id = a.source, event_id = a.event, payload = 0}
	if decide_admit(envelope, CONFIGURED_SOURCE) != .Ok {
		r.error = "mismatch"
		return
	}
	key := evs.Key{a.source, a.event, CONFIGURED_RULE}
	mode := evs.Mode.Serve if r.serving else evs.Mode.Emit
	plan := decide_plan(r.keys[:], key, mode, r.read_only)
	switch plan.step {
	case .Duplicate:
		r.outcome = "duplicate"
	case .Suppressed:
		r.outcome = "skipped"
	case .Dispatch:
		r.outcome = "dispatched"
		r.writes += 1
	}
	if plan.append {
		append(&r.keys, key)
	}
	decide_count(r, plan.step)
}

apply_step :: proc(r: ^Run, a: Action) -> bool {
	switch a.op {
	case .Init:
		return false
	case .Configure:
		configure(r, a)
	case .Offer:
		offer(r, a)
	case .Cancel:
		observe_before(r)
		evs.limit_cancel(&r.tracker)
		r.cancelled = true
	}
	return true
}

compare :: proc(r: ^Run, x: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	b := strings.builder_make(context.temp_allocator)
	for key in r.keys {
		join_key(&b, key.source, key.event, key.rule)
	}
	ok := q.check_field(diffs, "serving", x.serving, r.serving)
	ok = q.check_field(diffs, "readOnly", x.read_only, r.read_only) && ok
	ok = q.check_field(diffs, "limitEnabled", x.limit_enabled, r.tracker.enabled) && ok
	ok = q.check_field(diffs, "limitLeft", x.limit_left, r.tracker.remaining) && ok
	ok = q.check_field(diffs, "processed", x.processed, r.tracker.processed) && ok
	ok = q.check_field(diffs, "stopped", x.stopped, r.tracker.stopped) && ok
	ok = q.check_field(diffs, "cancelled", x.cancelled, r.cancelled) && ok
	ok = q.check_field(diffs, "userStoreWrites", x.writes, r.writes) && ok
	ok = q.check_field(diffs, "lastOutcome", x.outcome, r.outcome) && ok
	ok = q.check_field(diffs, "lastError", x.error, r.error) && ok
	ok = q.check_field(diffs, "receipts", x.receipts, strings.to_string(b)) && ok
	ok = q.check_field(diffs, "beforeReceipts", x.before_receipts, r.before_receipts) && ok
	ok = q.check_field(diffs, "beforeWrites", x.before_writes, r.before_writes) && ok
	ok = q.check_field(diffs, "beforeLeft", x.before_left, r.before_left) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	return OPS[action.op]
}

cleanup :: proc(r: ^Run) {
	delete(r.keys)
	r.keys = nil
}

main :: proc() {
	driver := q.Driver(Run, Expected, Action) {
		name            = "events_serve",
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
