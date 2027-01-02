// Replays Quint traces of odin/memory/model.qnt through the production
// decision of odin/memory. Expected values come only from the trace. Each
// input drives decide, stage, select and reopen. The simulated storage
// effects derive only from those decisions and the decoded inputs. Heads,
// history, published blobs, pending state, receipts and the outcome are
// compared at every step including init. Run through the Raven runner as
// RAVEN_RUNNER=odin/memory/replay raven quint test odin/memory/model.qnt.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import memory ".."

MAX_ROWS :: 8

SCOPES := [2]string{"scope-one", "scope-two"}
DELIVERIES := [4]string{"d1", "d2", "d3", "d4"}
KEY :: "k"

Action :: struct {
	op:                        string,
	sc, verb, exp, dl, dig:    u64,
}

Rcpt :: struct {
	used: bool,
	sc:   int,
	verb: memory.Verb,
	rev:  memory.Revision,
}

// Everything the simulated store holds. Nothing else decides an outcome.
Sim :: struct {
	hist:      [2][MAX_ROWS]memory.Revision,
	n:         [2]int,
	blob:      [2]bool,
	rc:        [4]Rcpt,
	pend:      memory.Pending,
	pend_sc:   int,
	pend_dl:   int,
	pend_verb: memory.Verb,
	status:    string,
	started:   bool,
}

Text :: struct {
	h:    [2]string,
	blob: string,
	rc:   string,
	pend: string,
}

Expected :: struct {
	cur, prev: Text,
	status:    string,
}

runs, steps: int
digests: [2]memory.Digest

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "prev", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "sc", "verb", "exp", "dl", "dig"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.sc = num(r, "sc") or_return
	v.verb = num(r, "verb") or_return
	v.exp = num(r, "exp") or_return
	v.dl = num(r, "dl") or_return
	v.dig = num(r, "dig") or_return
	if v.sc > 2 || v.verb > 2 || v.exp > MAX_ROWS + 1 || v.dl > 4 || v.dig > 2 {
		return {}, bad("input outside model")
	}
	return v, nil
}

rev_text :: proc(v: q.Value, a: mem.Allocator) -> (text: string, err: q.Decode_Error) {
	r := q.expect_record(v) or_return
	q.require_exact_fields(r, {"ver", "par", "st", "dig"}) or_return
	ver := num(r, "ver") or_return
	par := num(r, "par") or_return
	st := num(r, "st") or_return
	dig := num(r, "dig") or_return
	return fmt.aprintf("%d:%d:%d:%d", ver, par, st, dig, allocator = a), nil
}

decode_text :: proc(row: q.Record, name: string, a: mem.Allocator) -> (t: Text, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, name)) or_return
	q.require_exact_fields(r, {"h", "blob", "rc", "pend"}) or_return
	hs := q.expect_list(q.field_value(r, "h")) or_return
	if len(hs) != 2 {return {}, bad("expected two scopes")}
	for scope, i in hs {
		rows := q.expect_list(scope) or_return
		parts := make([]string, len(rows), a)
		for item, j in rows {parts[j] = rev_text(item, a) or_return}
		t.h[i] = strings.join(parts, ",", a)
	}
	bl := q.expect_list(q.field_value(r, "blob")) or_return
	if len(bl) != 2 {return {}, bad("expected two blobs")}
	b0 := q.expect_bool(bl[0]) or_return
	b1 := q.expect_bool(bl[1]) or_return
	t.blob = fmt.aprintf("%v,%v", b0, b1, allocator = a)
	rcs := q.expect_list(q.field_value(r, "rc")) or_return
	if len(rcs) != 4 {return {}, bad("expected four receipts")}
	rparts := make([]string, 4, a)
	for item, i in rcs {
		rr := q.expect_record(item) or_return
		q.require_exact_fields(rr, {"used", "sc", "verb", "rev"}) or_return
		used := q.expect_bool(q.field_value(rr, "used")) or_return
		if !used {
			rparts[i] = "-"
			continue
		}
		sc := num(rr, "sc") or_return
		verb := num(rr, "verb") or_return
		rev := rev_text(q.field_value(rr, "rev"), a) or_return
		rparts[i] = fmt.aprintf("%d/%d/%s", sc, verb, rev, allocator = a)
	}
	t.rc = strings.join(rparts, ",", a)
	pr := q.expect_record(q.field_value(r, "pend")) or_return
	q.require_exact_fields(pr, {"act", "sc", "verb", "dl", "rev"}) or_return
	act := q.expect_bool(q.field_value(pr, "act")) or_return
	if !act {
		t.pend = "-"
	} else {
		sc := num(pr, "sc") or_return
		verb := num(pr, "verb") or_return
		dl := num(pr, "dl") or_return
		rev := rev_text(q.field_value(pr, "rev"), a) or_return
		t.pend = fmt.aprintf("%d/%d/%d/%s", sc, verb, dl, rev, allocator = a)
	}
	return t, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.cur = decode_text(row, "cur", a) or_return
	e.prev = decode_text(row, "prev", a) or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

// Digest index 1 or 2, zero for a tombstone and 9 for anything else.
dig_index :: proc(r: memory.Revision) -> int {
	if r.state == .Deleted {return 0 if r.digest == (memory.Digest{}) else 9}
	for d, i in digests {
		if r.digest == d {return i + 1}
	}
	return 9
}

sim_rev_text :: proc(r: memory.Revision) -> string {
	return fmt.tprintf("%d:%d:%d:%d", r.version, r.parent, int(r.state), dig_index(r))
}

sim_text :: proc(s: ^Sim) -> Text {
	t: Text
	for i in 0 ..< 2 {
		parts := make([]string, s.n[i], context.temp_allocator)
		for j in 0 ..< s.n[i] {parts[j] = sim_rev_text(s.hist[i][j])}
		t.h[i] = strings.join(parts, ",", context.temp_allocator)
	}
	t.blob = fmt.tprintf("%v,%v", s.blob[0], s.blob[1])
	rparts := make([]string, 4, context.temp_allocator)
	for r, i in s.rc {
		if !r.used {
			rparts[i] = "-"
		} else {
			rparts[i] = fmt.tprintf("%d/%d/%s", r.sc, int(r.verb), sim_rev_text(r.rev))
		}
	}
	t.rc = strings.join(rparts, ",", context.temp_allocator)
	if !s.pend.active {
		t.pend = "-"
	} else {
		t.pend = fmt.tprintf("%d/%d/%d/%s", s.pend_sc, int(s.pend_verb), s.pend_dl, sim_rev_text(s.pend.rev))
	}
	return t
}

apply_init :: proc(s: ^Sim, a: Action) -> bool {
	if a.op != "init" {return false}
	runs += 1
	s^ = {}
	for v, i in ([2]string{"alpha", "beta"}) {digests[i] = memory.digest_of(transmute([]u8)v)}
	s.status = "Init"
	s.started = true
	return true
}

head_of :: proc(s: ^Sim, sc: int) -> memory.Head {
	n := s.n[sc - 1]
	if n == 0 {return {}}
	r := s.hist[sc - 1][n - 1]
	return memory.Head{exists = true, version = r.version, state = r.state}
}

begin :: proc(s: ^Sim, a: Action) -> bool {
	if a.sc < 1 || a.dl < 1 {return false}
	if s.pend.active {
		s.status = "Busy"
		return true
	}
	sc, dl := int(a.sc), int(a.dl)
	req := memory.Request {
		scope    = SCOPES[sc - 1],
		key      = KEY,
		delivery = DELIVERIES[dl - 1],
		verb     = memory.Verb(a.verb),
		expected = a.exp,
	}
	if a.dig > 0 {req.digest = digests[a.dig - 1]}
	receipt: memory.Receipt
	if r := s.rc[dl - 1]; r.used {
		receipt = memory.Receipt{found = true, scope = SCOPES[r.sc - 1], key = KEY, verb = r.verb, rev = r.rev}
	}
	d := memory.decide(req, head_of(s, sc), receipt)
	switch d.outcome {
	case .Append:
		if s.n[sc - 1] >= MAX_ROWS {return false}
		s.pend = memory.stage(req, d)
		s.pend_sc, s.pend_dl, s.pend_verb = sc, dl, req.verb
		s.status = "Staged"
	case .Replay:
		if d.rev != receipt.rev {return false}
		s.status = "Replay"
	case .Conflict:
		s.status = "Conflict"
	case .Overflow:
		s.status = "Overflow"
	}
	return true
}

commit :: proc(s: ^Sim, a: Action, lost: bool) -> bool {
	if !s.pend.active {
		s.status = "NoPending"
		return true
	}
	if a.sc < 1 {return false}
	sc := int(a.sc)
	if !memory.select(s.pend, SCOPES[sc - 1], KEY, head_of(s, sc)) {
		s.status = "Mismatch"
		return true
	}
	// The blob, the row and the receipt publish together.
	p := s.pend
	i := s.pend_sc - 1
	if s.n[i] >= MAX_ROWS {return false}
	s.hist[i][s.n[i]] = p.rev
	s.n[i] += 1
	if p.rev.state == .Live {
		idx := dig_index(p.rev)
		if idx < 1 || idx > 2 {return false}
		s.blob[idx - 1] = true
	}
	s.rc[s.pend_dl - 1] = Rcpt{used = true, sc = s.pend_sc, verb = s.pend_verb, rev = p.rev}
	s.pend = {}
	s.status = "Lost" if lost else "Ok"
	return true
}

apply_step :: proc(s: ^Sim, a: Action) -> bool {
	if !s.started {return false}
	steps += 1
	switch a.op {
	case "begin":
		return begin(s, a)
	case "commit":
		return commit(s, a, false)
	case "commit_lost":
		return commit(s, a, true)
	case "reopen":
		s.pend = memory.reopen(s.pend)
		s.status = "Reopened"
		return true
	}
	return false
}

compare_text :: proc(diffs: ^[dynamic]q.Field_Diff, label: string, want, got: Text) -> bool {
	ok := q.check_field(diffs, fmt.tprintf("%s.h1", label), want.h[0], got.h[0])
	ok = q.check_field(diffs, fmt.tprintf("%s.h2", label), want.h[1], got.h[1]) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.blob", label), want.blob, got.blob) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.rc", label), want.rc, got.rc) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.pend", label), want.pend, got.pend) && ok
	return ok
}

compare :: proc(s: ^Sim, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = compare_text(diffs, "cur", e.cur, sim_text(s)) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

main :: proc() {
	driver := q.Driver(Sim, Expected, Action){
		name = "memory", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if runs == 0 || steps == 0 {os.exit(1)}
}
