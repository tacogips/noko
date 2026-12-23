package main

// ITF replay runner for odin/managerpolicy/model.qnt. Trace text is untrusted.
// Only the recorded inputs are decoded into actions. Every outcome comes from
// the production decide, canonical, due, settle and outcome procedures.
// Expected variables are decoded separately, compared and never copied into the
// state. -define:MANAGER_MUTANT=NAME builds one targeted control (mutant.odin).

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import mp ".."

MAX_PUBS :: 16
DIGEST :: "0000000000000000000000000000000000000000000000000000000000000000"

STATE_VARS := [?]string {
	"op", "inManager", "inKey", "inIntent", "inRev", "inSource", "inLink", "inRefuse", "inStop",
	"code", "replayed", "order", "claim", "runHead", "terminal", "pubs", "kept",
}

PUB_VARS := [?]string{"kind", "key", "intent", "rev", "src", "status", "spent"}

Verb :: enum u8 {Init, Send, Replay, Retry, Advance, Finish}

Pub :: struct {
	kind:   mp.Op,
	key:    int,
	intent: int,
	rev:    int,
	src:    int,
	status: mp.Status,
	spent:  bool,
}

Book :: struct {
	pubs:  [MAX_PUBS]Pub,
	count: int,
}

State :: struct {
	book:     Book,
	frames:   [MAX_PUBS][512]u8, // canonical bytes of each recorded request
	lengths:  [MAX_PUBS]int,
	claim:    int,
	head:     int,
	terminal: bool,
	code:     string,
	replayed: bool,
	order:    int,
	kept:     bool,
}

Action :: struct {
	verb:                            Verb,
	manager, key, intent, rev, src:  int,
	link, refuse, stop:              bool,
}

Expected :: struct {
	book:     Book,
	code:     mp.Code,
	replayed: bool,
	order:    int,
	claim:    int,
	head:     int,
	terminal: bool,
	kept:     bool,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: int) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < lo || x > hi { return 0, fault("integer outside the model alphabet") }
	return x, nil
}

decode_verb :: proc(name: string) -> (Verb, bool) {
	switch name {
	case "init": return .Init, true
	case "send": return .Send, true
	case "replay": return .Replay, true
	case "retry": return .Retry, true
	case "advance": return .Advance, true
	case "finish": return .Finish, true
	}
	return .Init, false
}

decode_code :: proc(name: string) -> (mp.Code, bool) {
	for c in mp.Code {
		if mp.code_name(c) == name { return c, true }
	}
	return .None, false
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (r: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	name := q.expect_string(q.field_value(row, "op")) or_return
	verb, known := decode_verb(name)
	if !known { return {}, fault("unknown op") }
	r.verb = verb
	r.manager = ranged(q.field_value(row, "inManager"), 0, 2) or_return
	r.key = ranged(q.field_value(row, "inKey"), 0, 3) or_return
	r.intent = ranged(q.field_value(row, "inIntent"), 0, 2) or_return
	r.rev = ranged(q.field_value(row, "inRev"), 0, 8) or_return
	r.src = ranged(q.field_value(row, "inSource"), 0, 16) or_return
	r.link = q.expect_bool(q.field_value(row, "inLink")) or_return
	r.refuse = q.expect_bool(q.field_value(row, "inRefuse")) or_return
	r.stop = q.expect_bool(q.field_value(row, "inStop")) or_return
	return
}

decode_pub :: proc(v: q.Value) -> (p: Pub, err: q.Decode_Error) {
	row := q.expect_record(v) or_return
	q.require_exact_fields(row, PUB_VARS[:]) or_return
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
	p.key = ranged(q.field_value(row, "key"), 1, 3) or_return
	p.intent = ranged(q.field_value(row, "intent"), 0, 2) or_return
	p.rev = ranged(q.field_value(row, "rev"), 1, 8) or_return
	p.src = ranged(q.field_value(row, "src"), 0, 16) or_return
	p.spent = q.expect_bool(q.field_value(row, "spent")) or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	name := q.expect_string(q.field_value(row, "code")) or_return
	code, known := decode_code(name)
	if !known { return {}, fault("unknown code") }
	r.code = code
	r.replayed = q.expect_bool(q.field_value(row, "replayed")) or_return
	r.order = ranged(q.field_value(row, "order"), 0, 16) or_return
	r.claim = ranged(q.field_value(row, "claim"), 0, 2) or_return
	r.head = ranged(q.field_value(row, "runHead"), 1, 8) or_return
	r.terminal = q.expect_bool(q.field_value(row, "terminal")) or_return
	r.kept = q.expect_bool(q.field_value(row, "kept")) or_return
	list := q.expect_list(q.field_value(row, "pubs")) or_return
	if len(list) > MAX_PUBS { return {}, fault("too many publications") }
	for v, i in list {
		r.book.pubs[i] = decode_pub(v) or_return
	}
	r.book.count = len(list)
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.verb != .Init { return false }
	s^ = {head = 1, kept = true}
	return true
}

MANAGERS := [3]string{"", "m1", "m2"}
KEYS := [4]string{"", "k1", "k2", "k3"}
BODIES := [3]string{"", "b1", "b2"}
SOURCES := [17]string{"", "p1", "p2", "p3", "p4", "p5", "p6", "p7", "p8", "p9", "p10", "p11", "p12", "p13", "p14", "p15", "p16"}

publish :: proc(s: ^State, action: Action) -> bool {
	if action.manager == 0 || action.key == 0 { return false }
	op: mp.Op = .Send if action.verb == .Send else .Replay if action.verb == .Replay else .Retry
	req := mp.Request{
		op = op, run_id = 1, workflow = DIGEST, manager = MANAGERS[action.manager], revision = u64(action.rev),
		key = KEYS[action.key], body = BODIES[action.intent], source = SOURCES[action.src],
	}
	frame: [512]u8
	n, framed := mp.canonical(req, frame[:])
	if !framed { return false }
	facts := mp.Facts{
		head_revision = u64(s.head), terminal = s.terminal, workflow_ok = true,
		node_ok = action.link, attachment_ok = true, last_order = i64(s.book.count),
	}
	facts.claim = .Absent if s.claim == 0 else .Same if s.claim == action.manager else .Other
	found := -1
	if s.claim == action.manager {
		for i in 0 ..< s.book.count {
			if s.book.pubs[i].kind == op && s.book.pubs[i].key == action.key { found = i }
		}
	}
	if found >= 0 {
		facts.hit = .Same if string(s.frames[found][:s.lengths[found]]) == string(frame[:n]) else .Changed
	}
	if action.src >= 1 && action.src <= s.book.count {
		source := s.book.pubs[action.src - 1]
		switch source.status {
		case .Pending: facts.source = .Pending
		case .Delivered: facts.source = .Delivered
		case .Failed: facts.source = .Failed_Spent if source.spent else .Failed_Open
		}
	}
	mutate_facts(&facts)
	d := mp.decide(req, facts)
	if d.code != .None {
		s.code, s.replayed, s.order = mp.code_name(d.code), false, 0
		return true
	}
	at := found
	if d.fresh {
		at = fresh_slot(s.book.count)
		if at >= MAX_PUBS { return false }
		s.book.pubs[at] = Pub{kind = op, key = action.key, intent = action.intent, rev = action.rev, src = action.src}
		s.frames[at] = frame
		s.lengths[at] = n
		s.book.count = at + 1
		if op == .Retry && action.src >= 1 { s.book.pubs[action.src - 1].spent = true }
		if s.claim == 0 { s.claim = action.manager }
	}
	if at < 0 || at >= s.book.count { return false }
	p := &s.book.pubs[at]
	if !action.stop && mp.due(p.status, u64(p.rev), u64(s.head), s.terminal, false) {
		p.status = mp.settle(p.status, action.refuse)
	}
	s.code, s.replayed, s.order = mp.code_name(mp.outcome(p.status)), d.replayed, int(d.order) if d.fresh else at + 1
	return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	before := s.book
	switch action.verb {
	case .Init:
		return false
	case .Send, .Replay, .Retry:
		if !publish(s, action) { return false }
	case .Advance:
		s.head += 1
		s.code, s.replayed, s.order = "", false, 0
	case .Finish:
		s.terminal = true
		s.code, s.replayed, s.order = "", false, 0
	}
	// Recorded history never changes, except that pending delivery settles.
	if s.book.count < before.count { s.kept = false }
	for i in 0 ..< min(before.count, s.book.count) {
		old, now := before.pubs[i], s.book.pubs[i]
		if old.kind != now.kind || old.key != now.key || old.intent != now.intent || old.rev != now.rev || old.src != now.src ||
		   (old.status != .Pending && old.status != now.status) {
			s.kept = false
		}
	}
	return true
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "code", mp.code_name(expected.code), s.code)
	ok = q.check_field(diffs, "replayed", expected.replayed, s.replayed) && ok
	ok = q.check_field(diffs, "order", expected.order, s.order) && ok
	ok = q.check_field(diffs, "claim", expected.claim, s.claim) && ok
	ok = q.check_field(diffs, "head", expected.head, s.head) && ok
	ok = q.check_field(diffs, "terminal", expected.terminal, s.terminal) && ok
	ok = q.check_field(diffs, "kept", expected.kept, s.kept) && ok
	ok = q.check_field(diffs, "count", expected.book.count, s.book.count) && ok
	ok = q.check_field(diffs, "pubs", expected.book.pubs, s.book.pubs) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch action.verb {
	case .Init: return "init"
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
	driver := q.Driver(State, Expected, Action){
		name            = "managerpolicy",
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
