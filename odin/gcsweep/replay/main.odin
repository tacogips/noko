package main

// ITF replay for odin/gcsweep/model.qnt. Each row decodes its operation and
// inputs from `inp` and the expected observables from `s`. Planning, the log
// survey and every commit call the public production decisions. Expected values
// are only compared. -define:GCSWEEP_MUTANT_IDENTITY=true must diverge.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import gs ".."

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string {
	"entries", "planned", "isPlanned", "maxAge", "cap", "verified", "selected", "committed",
	"before", "remaining", "current", "protected", "more", "owned", "verdict",
}
INP_FIELDS := [?]string{"op", "id", "age", "bytes", "maxAge", "cap", "verified"}
ENTRY_FIELDS := [?]string{"id", "age", "bytes", "identity", "pinned", "busy"}
NAMES := [?]string{"n0", "n1", "n2"}
MAX_ENTRIES :: 3
WORK_LIMIT :: 2
NOW :: 1000 * gs.DAY_NANOS
ROOT_ID :: u64(1)

Op :: enum u8 {
	Start,
	Observe,
	Plan,
	Survey,
	Replace,
	Busy,
	Pin,
	Preview,
	Commit,
}

@(rodata)
OP_NAMES := [Op]string {
	.Start   = "start",
	.Observe = "observe",
	.Plan    = "plan",
	.Survey  = "survey",
	.Replace = "replace",
	.Busy    = "busy",
	.Pin     = "pin",
	.Preview = "preview",
	.Commit  = "commit",
}

Action :: struct {
	op:                           Op,
	id, age, max_age, cap, bytes: int,
	verified:                     bool,
}

Entry :: struct {
	id, age, bytes, identity: int,
	pinned, busy:             bool,
}

Entries :: struct {
	items: [MAX_ENTRIES]Entry,
	count: int,
}

Ids :: struct {
	items: [MAX_ENTRIES]int,
	count: int,
}

Observed :: struct {
	entries, planned:                 Entries,
	is_planned, verified, more:       bool,
	max_age, cap:                     int,
	selected, committed:              Ids,
	before, remaining, current:       int,
	protected, owned:                 int,
	verdict:                          string,
}

State :: struct {
	using seen: Observed,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: int, detail: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < lo || x > hi {return 0, fault(detail)}
	return x, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (r: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	name := q.expect_string(q.field_value(inp, "op")) or_return
	known := false
	for candidate, op in OP_NAMES {
		if candidate == name {r.op, known = op, true}
	}
	if !known {return r, fault("unknown op")}
	r.id = ranged(q.field_value(inp, "id"), 0, MAX_ENTRIES - 1, "id") or_return
	r.age = ranged(q.field_value(inp, "age"), 0, 31, "age") or_return
	r.bytes = ranged(q.field_value(inp, "bytes"), 0, 5, "bytes") or_return
	r.max_age = ranged(q.field_value(inp, "maxAge"), 0, 30, "maxAge") or_return
	r.cap = ranged(q.field_value(inp, "cap"), 0, 100, "cap") or_return
	r.verified = q.expect_bool(q.field_value(inp, "verified")) or_return
	return r, nil
}

decode_entries :: proc(value: q.Value) -> (out: Entries, err: q.Decode_Error) {
	rows := q.expect_list(value) or_return
	if len(rows) > MAX_ENTRIES {return out, fault("too many entries")}
	out.count = len(rows)
	for row, i in rows {
		record := q.expect_record(row) or_return
		q.require_exact_fields(record, ENTRY_FIELDS[:]) or_return
		e := &out.items[i]
		e.id = ranged(q.field_value(record, "id"), 0, MAX_ENTRIES - 1, "entry id") or_return
		e.age = ranged(q.field_value(record, "age"), 0, 31, "entry age") or_return
		e.bytes = ranged(q.field_value(record, "bytes"), 0, 5, "entry bytes") or_return
		e.identity = ranged(q.field_value(record, "identity"), 0, 1000, "entry identity") or_return
		e.pinned = q.expect_bool(q.field_value(record, "pinned")) or_return
		e.busy = q.expect_bool(q.field_value(record, "busy")) or_return
	}
	return out, nil
}

decode_ids :: proc(value: q.Value) -> (out: Ids, err: q.Decode_Error) {
	rows := q.expect_list(value) or_return
	if len(rows) > MAX_ENTRIES {return out, fault("too many identities")}
	out.count = len(rows)
	for row, i in rows {
		out.items[i] = ranged(row, 0, MAX_ENTRIES - 1, "listed id") or_return
	}
	return out, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Observed, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	s := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(s, S_FIELDS[:]) or_return
	r.entries = decode_entries(q.field_value(s, "entries")) or_return
	r.planned = decode_entries(q.field_value(s, "planned")) or_return
	r.is_planned = q.expect_bool(q.field_value(s, "isPlanned")) or_return
	r.verified = q.expect_bool(q.field_value(s, "verified")) or_return
	r.more = q.expect_bool(q.field_value(s, "more")) or_return
	r.max_age = ranged(q.field_value(s, "maxAge"), 0, 30, "maxAge") or_return
	r.cap = ranged(q.field_value(s, "cap"), 0, 100, "cap") or_return
	r.selected = decode_ids(q.field_value(s, "selected")) or_return
	r.committed = decode_ids(q.field_value(s, "committed")) or_return
	r.before = ranged(q.field_value(s, "before"), 0, 15, "before") or_return
	r.remaining = ranged(q.field_value(s, "remaining"), 0, 15, "remaining") or_return
	r.current = ranged(q.field_value(s, "current"), 0, 15, "current") or_return
	r.protected = ranged(q.field_value(s, "protected"), 0, MAX_ENTRIES, "protected") or_return
	r.owned = ranged(q.field_value(s, "owned"), 0, MAX_ENTRIES, "owned") or_return
	r.verdict = q.expect_string(q.field_value(s, "verdict")) or_return
	return r, nil
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Start {return false}
	s^ = {}
	s.verdict = "none"
	return true
}

limits_of :: proc(max_age, cap: int) -> gs.Limits {
	return gs.Limits {
		has_age = max_age > 0,
		age_days = u32(max_age),
		has_bytes = cap > 0,
		bytes = u64(cap),
	}
}

find :: proc(list: ^Entries, id: int) -> (^Entry, bool) {
	for &e in list.items[:list.count] {
		if e.id == id {return &e, true}
	}
	return nil, false
}

holds :: proc(ids: ^Ids, id: int) -> bool {
	for x in ids.items[:ids.count] {
		if x == id {return true}
	}
	return false
}

evidence :: proc(e: Entry, limits: gs.Limits) -> gs.Evidence {
	return gs.Evidence {
		limits = limits,
		store = ROOT_ID,
		dev = ROOT_ID,
		ino = u64(e.identity),
		size = u64(e.bytes),
		mtime_ns = NOW - i128(e.age) * gs.DAY_NANOS,
		pins = 1 if e.pinned else 0,
	}
}

plan_step :: proc(s: ^State, a: Action) -> bool {
	candidates: [MAX_ENTRIES]gs.Candidate
	for e, i in s.entries.items[:s.entries.count] {
		age := i128(e.age) * gs.DAY_NANOS
		protection := gs.Reason.None
		if e.pinned {protection = .Pinned}
		if age < gs.LOG_GRACE_NANOS {protection = .Within_Grace_Window}
		candidates[i] = {name = NAMES[e.id], order_ns = NOW - age, age_ns = age, bytes = u64(e.bytes), protection = protection}
	}
	view := candidates[:s.entries.count]
	result := gs.plan(view, limits_of(a.max_age, a.cap), WORK_LIMIT) or_return
	s.planned, s.is_planned = s.entries, true
	s.max_age, s.cap, s.verified = a.max_age, a.cap, a.verified
	s.selected, s.committed = {}, {}
	for c in view {
		if !c.selected {continue}
		for name, id in NAMES {
			if name == c.name {
				s.selected.items[s.selected.count] = id
				s.selected.count += 1
			}
		}
	}
	s.before, s.current = int(result.before), int(result.before)
	s.remaining, s.more = int(result.remaining), result.work_limit_reached
	s.protected = 0
	for n in result.protected {s.protected += int(n)}
	s.verdict = "planned"
	return true
}

survey_step :: proc(s: ^State, a: Action) -> bool {
	entries: [MAX_ENTRIES]gs.Log_Entry
	for e, i in s.entries.items[:s.entries.count] {
		entries[i] = {name = NAMES[e.id], kind = .Regular, size = u64(e.bytes), mtime_ns = NOW - i128(e.age) * gs.DAY_NANOS}
	}
	result := gs.plan_logs(entries[:s.entries.count], limits_of(a.max_age, a.cap), NOW, false, WORK_LIMIT) or_return
	if result.selected_count != 0 {return false}
	s.owned = int(result.protected[.Ownership_Unverified])
	s.before, s.remaining = int(result.before), int(result.remaining)
	s.verdict = "surveyed"
	return true
}

verdict_name :: proc(v: gs.Verdict) -> string {
	switch v {
	case .Committed: return "committed"
	case .Preview: return "preview"
	case .Unverified_Authority: return "unverified"
	case .Not_Selected: return "notSelected"
	case .Already_Committed: return "alreadyCommitted"
	case .Execution_Locked: return "executionLocked"
	case .Changed_During_Admission: return "changed"
	}
	return "?"
}

decide_step :: proc(s: ^State, id: int, mode: gs.Mode) -> bool {
	fresh := find(&s.entries, id) or_return
	seen := find(&s.planned, id) or_return
	limits := limits_of(s.max_age, s.cap)
	planned := evidence(seen^, limits)
	authority: gs.Authority
	if s.verified {
		authority = gs.Verified {
			store            = planned.store,
			dev              = planned.dev,
			ino              = planned.ino,
			generation       = planned.generation,
			closed           = true,
			exclusion_held   = true,
		}
	}
	committed: [MAX_ENTRIES]u64
	for x, i in s.committed.items[:s.committed.count] {committed[i] = u64(x)}
	verdict := gs.commit(
		gs.Commit_Request {
			id = u64(id),
			mode = mode,
			authority = authority,
			selected = holds(&s.selected, id),
			busy = fresh.busy,
			planned = planned,
			fresh = evidence(fresh^, limits),
			now_ns = NOW,
			remaining = u64(s.current),
			min_age = gs.LOG_GRACE_NANOS,
		},
		committed[:s.committed.count],
	)
	s.verdict = verdict_name(verdict)
	if verdict == .Committed {
		if s.committed.count >= MAX_ENTRIES {return false}
		s.committed.items[s.committed.count] = id
		s.committed.count += 1
		s.current -= fresh.bytes
	}
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	switch a.op {
	case .Start:
		return false
	case .Observe:
		if s.is_planned || s.entries.count >= MAX_ENTRIES {return false}
		s.entries.items[s.entries.count] = {id = a.id, age = a.age, bytes = a.bytes, identity = a.id + 1}
		s.entries.count += 1
	case .Plan:
		return plan_step(s, a)
	case .Survey:
		return survey_step(s, a)
	case .Replace:
		e := find(&s.entries, a.id) or_return
		e.identity += 10
		s.verdict = "replaced"
	case .Busy:
		e := find(&s.entries, a.id) or_return
		e.busy = true
		s.verdict = "held"
	case .Pin:
		e := find(&s.entries, a.id) or_return
		e.pinned = true
		s.verdict = "pinned"
	case .Preview:
		return decide_step(s, a.id, .Preview)
	case .Commit:
		return decide_step(s, a.id, .Apply)
	}
	return true
}

compare :: proc(s: ^State, e: Observed, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "isPlanned", e.is_planned, s.is_planned)
	ok = q.check_field(diffs, "verified", e.verified, s.verified) && ok
	ok = q.check_field(diffs, "more", e.more, s.more) && ok
	ok = q.check_field(diffs, "maxAge", e.max_age, s.max_age) && ok
	ok = q.check_field(diffs, "cap", e.cap, s.cap) && ok
	ok = q.check_field(diffs, "before", e.before, s.before) && ok
	ok = q.check_field(diffs, "remaining", e.remaining, s.remaining) && ok
	ok = q.check_field(diffs, "current", e.current, s.current) && ok
	ok = q.check_field(diffs, "protected", e.protected, s.protected) && ok
	ok = q.check_field(diffs, "owned", e.owned, s.owned) && ok
	ok = q.check_field(diffs, "verdict", e.verdict, s.verdict) && ok
	ok = q.check_field(diffs, "entryCount", e.entries.count, s.entries.count) && ok
	ok = q.check_field(diffs, "plannedCount", e.planned.count, s.planned.count) && ok
	ok = q.check_field(diffs, "selectedCount", e.selected.count, s.selected.count) && ok
	ok = q.check_field(diffs, "committedCount", e.committed.count, s.committed.count) && ok
	for i in 0 ..< MAX_ENTRIES {
		ok = q.check_field(diffs, "entry", e.entries.items[i], s.entries.items[i]) && ok
		ok = q.check_field(diffs, "plannedEntry", e.planned.items[i], s.planned.items[i]) && ok
		ok = q.check_field(diffs, "selected", e.selected.items[i], s.selected.items[i]) && ok
		ok = q.check_field(diffs, "committed", e.committed.items[i], s.committed.items[i]) && ok
	}
	return ok
}

action_name :: proc(a: Action) -> string {
	return OP_NAMES[a.op]
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Observed, Action) {
		name            = "gcsweep",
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
