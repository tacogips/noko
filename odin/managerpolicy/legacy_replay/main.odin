package main

// ITF replay runner for odin/managerpolicy/legacy.qnt. Trace text is untrusted.
// Only the recorded inputs are decoded into actions. Every outcome comes from
// the production resolve_claim, canonical, admit, due, settle and wire_outcome
// procedures. -define:MANAGER_LEGACY_MUTANT=NAME builds one targeted control:
//
//   spend    a spent failure can be consumed again
//   pending  an undelivered publication reports success
//   adopt    a first public name does not take over private history

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import mp ".."

MUTANT :: #config(MANAGER_LEGACY_MUTANT, "")
MAX_PUBS :: 32
DIGEST :: "0000000000000000000000000000000000000000000000000000000000000000"
PRIVATE_OWNER :: -1

STATE_VARS := [?]string{
	"op", "inManager", "inKey", "inVariant", "inRev", "inSource", "inRefuse", "inStop",
	"code", "replayed", "order", "owner", "runHead", "terminal", "pubs", "kept",
}

PUB_VARS := [?]string{"kind", "key", "named", "variant", "src", "rev", "status", "spent"}

Verb :: enum u8 {Init, Send, Replay, Retry, Advance, Finish}

Pub :: struct {
	kind:                          mp.Op,
	key, named, variant, src, rev: int,
	status:                        mp.Status,
	spent:                         bool,
}

Book :: struct {
	pubs:  [MAX_PUBS]Pub,
	count: int,
}

State :: struct {
	book:     Book,
	frames:   [MAX_PUBS][512]u8,
	lengths:  [MAX_PUBS]int,
	owner:    int,
	head:     int,
	terminal: bool,
	code:     string,
	replayed: bool,
	order:    int,
	kept:     bool,
}

Action :: struct {
	verb:                             Verb,
	manager, key, variant, rev, src:  int,
	refuse, stop:                     bool,
}

Expected :: struct {
	book:     Book,
	code:     mp.Code,
	replayed: bool,
	order:    int,
	owner:    int,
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
	r.key = ranged(q.field_value(row, "inKey"), 0, 2) or_return
	r.variant = ranged(q.field_value(row, "inVariant"), 0, 2) or_return
	r.rev = ranged(q.field_value(row, "inRev"), 0, 8) or_return
	r.src = ranged(q.field_value(row, "inSource"), 0, MAX_PUBS) or_return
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
	p.key = ranged(q.field_value(row, "key"), 0, 2) or_return
	p.named = ranged(q.field_value(row, "named"), 0, 2) or_return
	p.variant = ranged(q.field_value(row, "variant"), 0, 2) or_return
	p.src = ranged(q.field_value(row, "src"), 0, MAX_PUBS) or_return
	p.rev = ranged(q.field_value(row, "rev"), 1, 8) or_return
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
	r.order = ranged(q.field_value(row, "order"), 0, MAX_PUBS) or_return
	r.owner = ranged(q.field_value(row, "owner"), PRIVATE_OWNER, 2) or_return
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
KEYS := [3]string{"", "k1", "k2"}
BODIES := [3]string{"", "b1", "b2"}

publish :: proc(s: ^State, action: Action) -> bool {
	op: mp.Op = .Send if action.verb == .Send else .Replay if action.verb == .Replay else .Retry
	source_buf: [4]u8
	source := ""
	if action.src > 0 {
		source_buf = {'p', u8('0' + action.src / 10), u8('0' + action.src % 10), 0}
		source = string(source_buf[:3])
	}
	req := mp.Request{
		op = op, run_id = 1, workflow = DIGEST, revision = u64(action.rev),
		manager = MANAGERS[action.manager], key = KEYS[action.key], body = BODIES[action.variant], source = source,
		wire = mp.Wire{named = action.manager != 0, keyed = action.key != 0, texted = action.variant != 0},
	}
	frame: [512]u8
	n, framed := mp.canonical(req, frame[:])
	if !framed { return false }
	holder := mp.Holder.None
	if s.owner == PRIVATE_OWNER {
		holder = .Private
	} else if s.owner != 0 {
		holder = .Same_Name if s.owner == action.manager else .Other_Name
	}
	claim, adopting := mp.resolve_claim(action.manager != 0, holder, false)
	facts := mp.Facts{
		claim = claim, head_revision = u64(s.head), terminal = s.terminal,
		workflow_ok = true, node_ok = true, attachment_ok = true,
	}
	found := -1
	if s.owner != 0 && claim != .Other {
		facts.last_order = i64(s.book.count)
		if action.key != 0 {
			for i in 0 ..< s.book.count {
				if s.book.pubs[i].kind == op && s.book.pubs[i].key == action.key { found = i }
			}
		}
		if found >= 0 {
			facts.hit = .Same if string(s.frames[found][:s.lengths[found]]) == string(frame[:n]) else .Changed
		}
		if action.src >= 1 && action.src <= s.book.count {
			from := s.book.pubs[action.src - 1]
			switch from.status {
			case .Pending: facts.source = .Pending
			case .Delivered: facts.source = .Delivered
			case .Failed: facts.source = .Failed_Spent if from.spent else .Failed_Open
			}
		}
	}
	when MUTANT == "spend" {
		if facts.source == .Failed_Spent { facts.source = .Failed_Open }
	}
	d := mp.admit(.GraphQL, req, facts)
	if d.code != .None {
		s.code, s.replayed, s.order = mp.code_name(d.code), false, 0
		return true
	}
	at := found
	if d.fresh {
		at = s.book.count
		if at >= MAX_PUBS { return false }
		s.book.pubs[at] = Pub{kind = op, key = action.key, named = action.manager, variant = action.variant, src = action.src, rev = action.rev}
		s.frames[at] = frame
		s.lengths[at] = n
		s.book.count = at + 1
		if op == .Retry && action.src >= 1 { s.book.pubs[action.src - 1].spent = true }
		if s.owner == 0 {
			s.owner = action.manager if action.manager != 0 else PRIVATE_OWNER
		} else if adopting {
			when MUTANT != "adopt" { s.owner = action.manager }
		}
	}
	if at < 0 || at >= s.book.count { return false }
	p := &s.book.pubs[at]
	if !action.stop && mp.due(p.status, u64(p.rev), u64(s.head), s.terminal, false) {
		p.status = mp.settle(p.status, action.refuse)
	}
	result := mp.wire_outcome(p.status)
	when MUTANT == "pending" { result = mp.outcome(p.status) }
	s.code, s.replayed, s.order = mp.code_name(result), d.replayed, int(d.order) if d.fresh else at + 1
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
	if s.book.count < before.count { s.kept = false }
	for i in 0 ..< min(before.count, s.book.count) {
		old, now := before.pubs[i], s.book.pubs[i]
		if old.kind != now.kind || old.key != now.key || old.named != now.named || old.variant != now.variant ||
		   old.src != now.src || old.rev != now.rev || (old.status != .Pending && old.status != now.status) {
			s.kept = false
		}
	}
	return true
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "code", mp.code_name(expected.code), s.code)
	ok = q.check_field(diffs, "replayed", expected.replayed, s.replayed) && ok
	ok = q.check_field(diffs, "order", expected.order, s.order) && ok
	ok = q.check_field(diffs, "owner", expected.owner, s.owner) && ok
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
		name            = "managerlegacy",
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
