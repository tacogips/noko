package main

// ITF replay runner for odin/instanceexecution/model.qnt.
//
// Trace text is untrusted data. Names decode to enums and integers are range
// checked. Each decision calls the production instanceexecution.decide with
// decoded inputs only. Expected fields are decoded on their own, compared and
// never written into the state.
//
// The mutation control builds this runner with -define:IE_MUTANT=session, which
// drops session equality by addressing whatever reservation is outstanding, or
// with -define:IE_MUTANT=authored, which stores the authored digests.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import x "../../instanceexecution"

STATE_VARS := [?]string {
	"op", "inKey", "inExpected", "inSession", "inDigest", "inApplied", "inOutcome", "inJournaled", "inAuth", "inFull", "inLabel",
	"live", "row", "birth", "selRev", "selDigest", "history", "last", "why", "fx",
}

MUTANT :: #config(IE_MUTANT, "")
MAX_VALUE :: 1000
KEYS :: 2
MAX_ITEMS :: 64

Item :: struct {
	session, revision, digest: int,
	phase:                     x.Phase,
	label:                     int,
}

Items :: struct {
	n:     int,
	items: [MAX_ITEMS]Item,
}

State :: struct {
	live:      [KEYS]bool,
	row:       [KEYS]int,
	birth:     [KEYS]int,
	selection: [KEYS]x.Selection,
	history:   [KEYS]Items,
	last:      int,
	reason:    x.Reason,
	effect:    x.Effect,
}

Action :: struct {
	name:                     string,
	key:                      int,
	expected, session:        int,
	digest, applied, label:   int,
	outcome:                  x.Phase,
	journaled, auth, full:    bool,
}

Expected :: struct {
	live:              [KEYS]bool,
	row, birth:        [KEYS]int,
	sel_rev, sel_dig:  [KEYS]int,
	history:           [KEYS]Items,
	last:              int,
	reason:            x.Reason,
	effect:            x.Effect,
}

reason_names := [x.Reason]string {
	.None = "none", .Denied = "denied", .Not_Found = "notFound", .Stale = "stale", .Busy = "busy",
	.Mismatch = "mismatch", .Unselected = "unselected", .Exhausted = "exhausted", .Settled = "settled",
	.Unavailable = "unavailable", .Invalid = "invalid",
}

effect_names := [x.Effect]string {
	.None = "none", .Select = "select", .Reserve = "reserve", .Update = "update", .Release = "release",
	.Signal = "signal",
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value) -> (out: int, err: q.Decode_Error) {
	n := q.expect_int(v, int) or_return
	if n < 0 || n > MAX_VALUE { return 0, fault("integer outside the model alphabet") }
	return n, nil
}

decode_phase :: proc(v: q.Value) -> (out: x.Phase, err: q.Decode_Error) {
	text := q.expect_string(v) or_return
	for name, phase in x.phase_names {
		if name == text { return phase, nil }
	}
	return out, fault("unknown phase")
}

digests :: proc(tag: int) -> (out: x.Digests) {
	out.revision[0], out.instance[0] = u8(tag), u8(tag)
	return
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (r: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	op := q.expect_string(q.field_value(row, "op")) or_return
	switch op {
	case "init": r.name = "init"
	case "reload": r.name = "reload"
	case "run": r.name = "run"
	case "start": r.name = "start"
	case "cancel": r.name = "cancel"
	case "settle": r.name = "settle"
	case "abandon": r.name = "abandon"
	case "edit": r.name = "edit"
	case "remove": r.name = "remove"
	case "recreate": r.name = "recreate"
	case "reopen": r.name = "reopen"
	case "uncertain": r.name = "uncertain"
	case: return r, fault("unknown op")
	}
	r.key = ranged(q.field_value(row, "inKey")) or_return
	if r.key >= KEYS { return r, fault("unknown key") }
	r.expected = ranged(q.field_value(row, "inExpected")) or_return
	r.session = ranged(q.field_value(row, "inSession")) or_return
	r.digest = ranged(q.field_value(row, "inDigest")) or_return
	r.applied = ranged(q.field_value(row, "inApplied")) or_return
	r.label = ranged(q.field_value(row, "inLabel")) or_return
	r.outcome = decode_phase(q.field_value(row, "inOutcome")) or_return
	r.journaled = q.expect_bool(q.field_value(row, "inJournaled")) or_return
	r.auth = q.expect_bool(q.field_value(row, "inAuth")) or_return
	r.full = q.expect_bool(q.field_value(row, "inFull")) or_return
	return
}

decode_numbers :: proc(v: q.Value) -> (out: [KEYS]int, err: q.Decode_Error) {
	list := q.expect_list(v) or_return
	if len(list) != KEYS { return out, fault("a key list needs two entries") }
	for item, i in list { out[i] = ranged(item) or_return }
	return
}

decode_items :: proc(v: q.Value) -> (out: Items, err: q.Decode_Error) {
	list := q.expect_list(v) or_return
	if len(list) > MAX_ITEMS { return out, fault("history is too long") }
	for value, i in list {
		record := q.expect_record(value) or_return
		q.require_exact_fields(record, {"session", "revision", "digest", "phase", "label"}) or_return
		out.items[i] = {
			session  = ranged(q.field_value(record, "session")) or_return,
			revision = ranged(q.field_value(record, "revision")) or_return,
			digest   = ranged(q.field_value(record, "digest")) or_return,
			phase    = decode_phase(q.field_value(record, "phase")) or_return,
			label    = ranged(q.field_value(record, "label")) or_return,
		}
		out.n = i + 1
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	live := q.expect_list(q.field_value(row, "live")) or_return
	histories := q.expect_list(q.field_value(row, "history")) or_return
	if len(live) != KEYS || len(histories) != KEYS { return r, fault("a key list needs two entries") }
	for i in 0 ..< KEYS {
		r.live[i] = q.expect_bool(live[i]) or_return
		r.history[i] = decode_items(histories[i]) or_return
	}
	r.row = decode_numbers(q.field_value(row, "row")) or_return
	r.birth = decode_numbers(q.field_value(row, "birth")) or_return
	r.sel_rev = decode_numbers(q.field_value(row, "selRev")) or_return
	r.sel_dig = decode_numbers(q.field_value(row, "selDigest")) or_return
	r.last = ranged(q.field_value(row, "last")) or_return
	why := q.expect_string(q.field_value(row, "why")) or_return
	found := false
	for name, reason in reason_names {
		if name == why { r.reason, found = reason, true }
	}
	if !found { return r, fault("unknown reason") }
	change := q.expect_string(q.field_value(row, "fx")) or_return
	found = false
	for name, effect in effect_names {
		if name == change { r.effect, found = effect, true }
	}
	if !found { return r, fault("unknown effect") }
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.name != "init" { return false }
	s^ = {}
	s.live = {true, true}
	s.row = {1, 1}
	s.birth = {1, 2}
	return true
}

record_of :: proc(item: Item) -> x.Record {
	return {session = u64(item.session), revision = u64(item.revision), selected = digests(item.digest), phase = item.phase}
}

request_of :: proc(name: string) -> (x.Op, bool) {
	switch name {
	case "reload": return .Reload, true
	case "run": return .Run, true
	case "start": return .Start, true
	case "cancel": return .Cancel, true
	case "settle": return .Settle, true
	case "abandon": return .Abandon, true
	}
	return .Run, false
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	key := action.key
	s.reason, s.effect = .None, .None
	switch action.name {
	case "init": return false
	case "edit":
		s.row[key] += 1
		return true
	case "remove":
		s.live[key], s.selection[key] = false, {}
		s.row[key] += 1
		return true
	case "recreate":
		s.live[key], s.birth[key] = true, action.digest
		s.row[key] += 1
		return true
	case "reopen", "uncertain":
		return true
	}
	op, known := request_of(action.name)
	if !known { return false }
	items := &s.history[key]
	c := x.Context{
		authorized = action.auth, live = s.live[key], row = u64(s.row[key]), birth = digests(s.birth[key]),
		selection = s.selection[key], next = 0 if action.full else u64(s.last + 1),
	}
	at := -1
	for item, i in items.items[:items.n] {
		if x.active(item.phase) { c.held = record_of(item) }
		if action.session != 0 && item.session == action.session { c.target, at = record_of(item), i }
	}
	request := x.Request{
		op = op, expected = u64(action.expected), session = u64(action.session),
		candidate = digests(action.digest), applied = digests(action.applied), outcome = action.outcome, journaled = action.journaled,
	}
	// The mutation control that stores the authored digests instead of the applied ones.
	when MUTANT == "authored" {
		request.applied = digests(action.digest)
	}
	when MUTANT == "session" {
		if c.held.session != 0 {
			c.target, request.session = c.held, c.held.session
			for item, i in items.items[:items.n] {
				if u64(item.session) == c.held.session { at = i }
			}
		}
	}
	decision := x.decide(c, request)
	s.reason, s.effect = decision.reason, decision.effect
	switch decision.effect {
	case .None, .Signal:
	case .Select:
		s.selection[key] = decision.selection
	case .Reserve:
		if items.n == MAX_ITEMS { return false }
		r := decision.record
		items.items[items.n] = {session = int(r.session), revision = int(r.revision), digest = int(r.selected.revision[0]), phase = r.phase}
		items.n += 1
		s.last = int(r.session)
	case .Update:
		if at < 0 { return false }
		items.items[at].phase = decision.record.phase
		if decision.first { items.items[at].label = action.label }
	case .Release:
		if at < 0 { return false }
		for i in at ..< items.n - 1 { items.items[i] = items.items[i + 1] }
		items.n -= 1
		items.items[items.n] = {}
	}
	return true
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := true
	for i in 0 ..< KEYS {
		ok = q.check_field(diffs, "live", expected.live[i], s.live[i]) && ok
		ok = q.check_field(diffs, "row", expected.row[i], s.row[i]) && ok
		ok = q.check_field(diffs, "birth", expected.birth[i], s.birth[i]) && ok
		ok = q.check_field(diffs, "selRev", expected.sel_rev[i], int(s.selection[i].revision)) && ok
		ok = q.check_field(diffs, "selDigest", expected.sel_dig[i], int(s.selection[i].digests.revision[0])) && ok
		ok = q.check_field(diffs, "history", expected.history[i].n, s.history[i].n) && ok
		for j in 0 ..< min(expected.history[i].n, s.history[i].n) {
			want, got := expected.history[i].items[j], s.history[i].items[j]
			ok = q.check_field(diffs, "history.session", want.session, got.session) && ok
			ok = q.check_field(diffs, "history.revision", want.revision, got.revision) && ok
			ok = q.check_field(diffs, "history.digest", want.digest, got.digest) && ok
			ok = q.check_field(diffs, "history.phase", want.phase, got.phase) && ok
			ok = q.check_field(diffs, "history.label", want.label, got.label) && ok
		}
	}
	ok = q.check_field(diffs, "last", expected.last, s.last) && ok
	ok = q.check_field(diffs, "why", expected.reason, s.reason) && ok
	ok = q.check_field(diffs, "fx", expected.effect, s.effect) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	return action.name
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "instanceexecution",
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
