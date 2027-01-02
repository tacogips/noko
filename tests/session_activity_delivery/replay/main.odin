package main

// ITF replay runner for tests/session_activity_delivery/model.qnt. Trace text is
// untrusted. Only the recorded inputs are decoded into actions. Every outcome
// comes from the public production decisions of sessionview, sessiondirectory
// and managerpolicy. -define:DELIVERY_MUTANT=NAME builds one targeted control:
// inclusive, early, grant, fence or retry.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import mp "../../../odin/managerpolicy"
import sd "../../../odin/sessiondirectory"
import sv "../../../odin/sessionview"

MUTANT :: #config(DELIVERY_MUTANT, "")

MAX_PUBS :: 16
MAX_ROWS :: 3
DIGEST :: "0000000000000000000000000000000000000000000000000000000000000000"

STATE_VARS := [?]string{"inp", "st"}
INPUT_FIELDS := [?]string{"op", "channel", "manager", "key", "body", "src", "rev", "refuse", "stop", "value", "limit"}
OUT_FIELDS := [?]string{"code", "replayed", "admitted", "rows", "activity", "claim", "head", "terminal", "pubs"}
PUB_FIELDS := [?]string{"kind", "manager", "key", "body", "src", "rev", "status", "spent"}

Verb :: enum u8 {Init, Grant, Page, Age, Send, Replay, Retry, Advance, Finish}

Action :: struct {
	verb:                              Verb,
	channel:                           mp.Channel,
	manager, key, body, src, rev:      int,
	value, limit:                      int,
	refuse, stop:                      bool,
}

Pub :: struct {
	kind:                         mp.Op,
	manager, key, body, src, rev: int,
	status:                       mp.Status,
	spent:                        bool,
}

Out :: struct {
	code:               mp.Code,
	missing, forbidden: bool,
	replayed, admitted: bool,
	rows:               [MAX_ROWS]int,
	count:              int,
	activity:           sv.Activity,
	classed:            bool,
	claim, head:        int,
	terminal:           bool,
	pubs:               [MAX_PUBS]Pub,
	published:          int,
}

State :: struct {
	out:     Out,
	frames:  [MAX_PUBS][512]u8, // canonical bytes of each recorded request
	lengths: [MAX_PUBS]int,
}

MANAGERS := [3]string{"", "m1", "m2"}
KEYS := [4]string{"", "k1", "k2", "k3"}
BODIES := [3]string{"", "b1", "b2"}
SOURCES := [17]string{"", "p1", "p2", "p3", "p4", "p5", "p6", "p7", "p8", "p9", "p10", "p11", "p12", "p13", "p14", "p15", "p16"}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: int) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < lo || x > hi { return 0, fault("integer outside the model alphabet") }
	return x, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (r: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	input := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(input, INPUT_FIELDS[:]) or_return
	op := q.expect_string(q.field_value(input, "op")) or_return
	switch op {
	case "init": r.verb = .Init
	case "grant": r.verb = .Grant
	case "page": r.verb = .Page
	case "age": r.verb = .Age
	case "send": r.verb = .Send
	case "replay": r.verb = .Replay
	case "retry": r.verb = .Retry
	case "advance": r.verb = .Advance
	case "finish": r.verb = .Finish
	case: return {}, fault("unknown op")
	}
	channel := q.expect_string(q.field_value(input, "channel")) or_return
	switch channel {
	case "command": r.channel = .Command
	case "graphql": r.channel = .GraphQL
	case: return {}, fault("unknown channel")
	}
	r.manager = ranged(q.field_value(input, "manager"), 0, 2) or_return
	r.key = ranged(q.field_value(input, "key"), 0, 3) or_return
	r.body = ranged(q.field_value(input, "body"), 0, 2) or_return
	r.src = ranged(q.field_value(input, "src"), 0, 16) or_return
	r.rev = ranged(q.field_value(input, "rev"), 0, 8) or_return
	r.value = ranged(q.field_value(input, "value"), 0, max(int)) or_return
	r.limit = ranged(q.field_value(input, "limit"), 0, MAX_ROWS) or_return
	r.refuse = q.expect_bool(q.field_value(input, "refuse")) or_return
	r.stop = q.expect_bool(q.field_value(input, "stop")) or_return
	return
}

decode_pub :: proc(v: q.Value) -> (p: Pub, err: q.Decode_Error) {
	row := q.expect_record(v) or_return
	q.require_exact_fields(row, PUB_FIELDS[:]) or_return
	kind := q.expect_string(q.field_value(row, "kind")) or_return
	switch kind {
	case "send": p.kind = .Send
	case "replay": p.kind = .Replay
	case "retry": p.kind = .Retry
	case: return {}, fault("unknown publication kind")
	}
	status := q.expect_string(q.field_value(row, "status")) or_return
	switch status {
	case "pending": p.status = .Pending
	case "delivered": p.status = .Delivered
	case "failed": p.status = .Failed
	case: return {}, fault("unknown publication status")
	}
	p.manager = ranged(q.field_value(row, "manager"), 1, 2) or_return
	p.key = ranged(q.field_value(row, "key"), 1, 3) or_return
	p.body = ranged(q.field_value(row, "body"), 0, 2) or_return
	p.src = ranged(q.field_value(row, "src"), 0, 16) or_return
	p.rev = ranged(q.field_value(row, "rev"), 1, 8) or_return
	p.spent = q.expect_bool(q.field_value(row, "spent")) or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Out, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	out := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(out, OUT_FIELDS[:]) or_return
	code := q.expect_string(q.field_value(out, "code")) or_return
	switch code {
	case "MISSING": r.missing = true
	case "FORBIDDEN": r.forbidden = true
	case:
		known := false
		for c in mp.Code {
			if mp.code_name(c) == code { r.code, known = c, true }
		}
		if !known { return {}, fault("unknown code") }
	}
	activity := q.expect_string(q.field_value(out, "activity")) or_return
	if activity != "" {
		for c in sv.Activity {
			if sv.activity_name(c) == activity { r.activity, r.classed = c, true }
		}
		if !r.classed { return {}, fault("unknown activity") }
	}
	r.replayed = q.expect_bool(q.field_value(out, "replayed")) or_return
	r.admitted = q.expect_bool(q.field_value(out, "admitted")) or_return
	r.claim = ranged(q.field_value(out, "claim"), 0, 2) or_return
	r.head = ranged(q.field_value(out, "head"), 1, 8) or_return
	r.terminal = q.expect_bool(q.field_value(out, "terminal")) or_return
	rows := q.expect_list(q.field_value(out, "rows")) or_return
	if len(rows) > MAX_ROWS { return {}, fault("too many rows") }
	for v, i in rows {
		r.rows[i] = ranged(v, 1, 5) or_return
	}
	r.count = len(rows)
	pubs := q.expect_list(q.field_value(out, "pubs")) or_return
	if len(pubs) > MAX_PUBS { return {}, fault("too many publications") }
	for v, i in pubs {
		r.pubs[i] = decode_pub(v) or_return
	}
	r.published = len(pubs)
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.verb != .Init { return false }
	s^ = {}
	s.out.head = 1
	return true
}

// The production list selection over runs 1 to 5, newest first. Runs 1, 3 and
// 4 failed.
apply_page :: proc(s: ^State, action: Action) -> bool {
	rows: [5]sd.Row
	for &row, i in rows {
		id := u64(i + 1)
		row = {run_id = id, start_ms = id, status = .Failed if id == 1 || id == 3 || id == 4 else .Completed}
		if !sd.row_set_workflow(&row, "flow") { return false }
	}
	request := sd.Request{op = .List, limit = action.limit, after = u64(action.value), status = sd.Status.Failed}
	if MUTANT == "early" { request.status = nil }
	page, reason := sd.select(rows[:], request)
	if reason != .None {
		s.out.missing = true
		return true
	}
	if MUTANT == "inclusive" && action.value != 0 && action.limit > 0 {
		s.out.rows[0], s.out.count = action.value, 1
	}
	for item in page.items[:page.count] {
		if MUTANT == "early" && item.status != .Failed { continue }
		if s.out.count >= action.limit { break }
		s.out.rows[s.out.count] = int(item.run_id)
		s.out.count += 1
	}
	return true
}

apply_write :: proc(s: ^State, action: Action) -> bool {
	if action.manager == 0 || action.key == 0 { return false }
	op: mp.Op = .Send if action.verb == .Send else .Replay if action.verb == .Replay else .Retry
	req := mp.Request{
		op = op, run_id = 1, workflow = DIGEST, manager = MANAGERS[action.manager], revision = u64(action.rev),
		key = KEYS[action.key], body = BODIES[action.body], source = SOURCES[action.src],
	}
	frame: [512]u8
	n, framed := mp.canonical(req, frame[:])
	if !framed { return false }
	terminal := s.out.terminal && MUTANT != "fence"
	facts := mp.Facts{
		head_revision = u64(s.out.head), terminal = terminal, workflow_ok = true,
		node_ok = true, attachment_ok = true, last_order = i64(s.out.published),
	}
	facts.claim = .Absent if s.out.claim == 0 else .Same if s.out.claim == action.manager else .Other
	found := -1
	if s.out.claim == action.manager {
		for i in 0 ..< s.out.published {
			if s.out.pubs[i].kind == op && s.out.pubs[i].key == action.key { found = i }
		}
	}
	if found >= 0 {
		facts.hit = .Same if string(s.frames[found][:s.lengths[found]]) == string(frame[:n]) else .Changed
	}
	if action.src >= 1 && action.src <= s.out.published {
		source := s.out.pubs[action.src - 1]
		switch source.status {
		case .Pending: facts.source = .Pending
		case .Delivered: facts.source = .Delivered
		case .Failed: facts.source = .Failed_Spent if source.spent && MUTANT != "retry" else .Failed_Open
		}
	}
	d := mp.admit(action.channel, req, facts)
	if d.code != .None {
		s.out.code = d.code
		return true
	}
	at := found
	if d.fresh {
		at = s.out.published
		if at >= MAX_PUBS { return false }
		s.out.pubs[at] = {kind = op, manager = action.manager, key = action.key, body = action.body, src = action.src, rev = action.rev}
		s.frames[at], s.lengths[at] = frame, n
		s.out.published += 1
		if op == .Retry && action.src >= 1 { s.out.pubs[action.src - 1].spent = true }
	}
	if at < 0 || at >= s.out.published { return false }
	p := &s.out.pubs[at]
	if !action.stop && mp.due(p.status, u64(p.rev), u64(s.out.head), terminal, false) {
		p.status = mp.settle(p.status, action.refuse)
	}
	s.out.claim = action.manager
	s.out.replayed = d.replayed
	s.out.code = mp.outcome(p.status)
	return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	s.out.code, s.out.missing, s.out.forbidden = .None, false, false
	s.out.replayed, s.out.admitted, s.out.classed, s.out.activity = false, false, false, .Unknown
	s.out.rows, s.out.count = {}, 0
	switch action.verb {
	case .Init: return false
	case .Grant:
		admitted := sv.activity_admit(.Health, {
			principal_ok = true, tuple_ok = true, is_query = true,
			args_ok = action.value == 7 || MUTANT == "grant", field = "sessionHealth",
		})
		s.out.admitted, s.out.forbidden = admitted, !admitted
	case .Page: return apply_page(s, action)
	case .Age:
		s.out.activity, s.out.classed = sv.activity_of(u64(action.value), true), true
	case .Send, .Replay, .Retry: return apply_write(s, action)
	case .Advance: s.out.head += 1
	case .Finish: s.out.terminal = true
	}
	return true
}

compare :: proc(s: ^State, expected: Out, diffs: ^[dynamic]q.Field_Diff) -> bool {
	got := s.out
	ok := q.check_field(diffs, "code", expected.code, got.code)
	ok = q.check_field(diffs, "missing", expected.missing, got.missing) && ok
	ok = q.check_field(diffs, "forbidden", expected.forbidden, got.forbidden) && ok
	ok = q.check_field(diffs, "replayed", expected.replayed, got.replayed) && ok
	ok = q.check_field(diffs, "admitted", expected.admitted, got.admitted) && ok
	ok = q.check_field(diffs, "rows", expected.rows, got.rows) && ok
	ok = q.check_field(diffs, "row_count", expected.count, got.count) && ok
	ok = q.check_field(diffs, "classed", expected.classed, got.classed) && ok
	ok = q.check_field(diffs, "activity", expected.activity, got.activity) && ok
	ok = q.check_field(diffs, "claim", expected.claim, got.claim) && ok
	ok = q.check_field(diffs, "head", expected.head, got.head) && ok
	ok = q.check_field(diffs, "terminal", expected.terminal, got.terminal) && ok
	ok = q.check_field(diffs, "published", expected.published, got.published) && ok
	ok = q.check_field(diffs, "pubs", expected.pubs, got.pubs) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch action.verb {
	case .Init: return "init"
	case .Grant: return "grant"
	case .Page: return "page"
	case .Age: return "age"
	case .Send: return "send"
	case .Replay: return "replay"
	case .Retry: return "retry"
	case .Advance: return "advance"
	case .Finish: return "finish"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Out, Action){
		name            = "session_activity_delivery",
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
