// Replays Quint traces of odin/memory/retention.qnt through the production
// decisions of odin/memory. Expected values come only from the trace. Each
// input drives decide, stage, select, reopen, decide_capture, decide_stage,
// decide_release, fresh, after_append, collectable and admit. The simulated
// storage effects derive only from those decisions and the decoded inputs.
// Heads, history, blobs, receipts, snapshots, outputs, the index, the
// generation, the plan and the outcome are compared at every step including
// init. Run through the Raven runner as
// RAVEN_RUNNER=odin/memory/retention_replay raven quint test odin/memory/retention.qnt.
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
SNAP_ID :: "snap-one"

Action :: struct {
	op:                     string,
	sc, verb, exp, dl, dig: u64,
}

Rcpt :: struct {
	used: bool,
	sc:   int,
	verb: memory.Verb,
	rev:  memory.Revision,
}

Snap_Sim :: struct {
	used: bool,
	seal: memory.Digest,
	ver:  u64,
	dig:  int,
	pin:  bool,
}

Out_Sim :: struct {
	out: memory.Output,
	dig: int,
}

Index_Sim :: struct {
	present, valid: bool,
	mark:           int,
	rows:           [2]int,
}

Plan_Sim :: struct {
	act:   bool,
	gen:   int,
	token: memory.Digest,
	cands: [3]bool,
}

// Everything the simulated store holds. Nothing else decides an outcome.
Sim :: struct {
	hist:      [2][MAX_ROWS]memory.Revision,
	n:         [2]int,
	blob:      [3]bool,
	rc:        [4]Rcpt,
	pend:      memory.Pending,
	pend_sc:   int,
	pend_dl:   int,
	pend_verb: memory.Verb,
	snap:      [2]Snap_Sim,
	out:       [2]Out_Sim,
	idx:       Index_Sim,
	gen:       int,
	plan:      Plan_Sim,
	status:    string,
	started:   bool,
}

Text :: struct {
	h:    [2]string,
	blob: string,
	rc:   string,
	pend: string,
	snap: string,
	out:  string,
	idx:  string,
	gen:  string,
	plan: string,
}

Expected :: struct {
	cur, prev: Text,
	status:    string,
}

runs, steps: int
digests: [3]memory.Digest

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
	if v.sc > 2 || v.verb > 2 || v.exp > MAX_ROWS + 1 || v.dl > 4 || v.dig > 3 {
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
	q.require_exact_fields(r, {"h", "blob", "rc", "pend", "snap", "out", "idx", "gen", "plan"}) or_return
	hs := q.expect_list(q.field_value(r, "h")) or_return
	if len(hs) != 2 {return {}, bad("expected two scopes")}
	for scope, i in hs {
		rows := q.expect_list(scope) or_return
		parts := make([]string, len(rows), a)
		for item, j in rows {parts[j] = rev_text(item, a) or_return}
		t.h[i] = strings.join(parts, ",", a)
	}
	bl := q.expect_list(q.field_value(r, "blob")) or_return
	if len(bl) != 3 {return {}, bad("expected three blobs")}
	b0 := q.expect_bool(bl[0]) or_return
	b1 := q.expect_bool(bl[1]) or_return
	b2 := q.expect_bool(bl[2]) or_return
	t.blob = fmt.aprintf("%v,%v,%v", b0, b1, b2, allocator = a)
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
	ss := q.expect_list(q.field_value(r, "snap")) or_return
	if len(ss) != 2 {return {}, bad("expected two snapshots")}
	sparts := make([]string, 2, a)
	for item, i in ss {
		sr := q.expect_record(item) or_return
		q.require_exact_fields(sr, {"used", "ver", "dig", "pin"}) or_return
		used := q.expect_bool(q.field_value(sr, "used")) or_return
		if !used {
			sparts[i] = "-"
			continue
		}
		ver := num(sr, "ver") or_return
		dig := num(sr, "dig") or_return
		pin := q.expect_bool(q.field_value(sr, "pin")) or_return
		sparts[i] = fmt.aprintf("%d:%d:%v", ver, dig, pin, allocator = a)
	}
	t.snap = strings.join(sparts, ",", a)
	os_ := q.expect_list(q.field_value(r, "out")) or_return
	if len(os_) != 2 {return {}, bad("expected two outputs")}
	oparts := make([]string, 2, a)
	for item, i in os_ {
		orr := q.expect_record(item) or_return
		q.require_exact_fields(orr, {"st", "dig"}) or_return
		st := num(orr, "st") or_return
		dig := num(orr, "dig") or_return
		oparts[i] = fmt.aprintf("%d/%d", st, dig, allocator = a)
	}
	t.out = strings.join(oparts, ",", a)
	ir := q.expect_record(q.field_value(r, "idx")) or_return
	q.require_exact_fields(ir, {"present", "valid", "mark", "rows"}) or_return
	present := q.expect_bool(q.field_value(ir, "present")) or_return
	valid := q.expect_bool(q.field_value(ir, "valid")) or_return
	mark := num(ir, "mark") or_return
	rows := q.expect_list(q.field_value(ir, "rows")) or_return
	if len(rows) != 2 {return {}, bad("expected two index rows")}
	r0 := q.expect_int(rows[0], u64) or_return
	r1 := q.expect_int(rows[1], u64) or_return
	t.idx = fmt.aprintf("%v/%v/%d/%d:%d", present, valid, mark, r0, r1, allocator = a)
	gen := num(r, "gen") or_return
	t.gen = fmt.aprintf("%d", gen, allocator = a)
	pl := q.expect_record(q.field_value(r, "plan")) or_return
	q.require_exact_fields(pl, {"act", "gen", "cands"}) or_return
	pact := q.expect_bool(q.field_value(pl, "act")) or_return
	if !pact {
		t.plan = "-"
	} else {
		pgen := num(pl, "gen") or_return
		cs := q.expect_list(q.field_value(pl, "cands")) or_return
		if len(cs) != 3 {return {}, bad("expected three candidate flags")}
		c0 := q.expect_bool(cs[0]) or_return
		c1 := q.expect_bool(cs[1]) or_return
		c2 := q.expect_bool(cs[2]) or_return
		t.plan = fmt.aprintf("%d/%v,%v,%v", pgen, c0, c1, c2, allocator = a)
	}
	return t, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.cur = decode_text(row, "cur", a) or_return
	e.prev = decode_text(row, "prev", a) or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

// Digest index 1 to 3, zero for a tombstone and 9 for anything else.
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
	t.blob = fmt.tprintf("%v,%v,%v", s.blob[0], s.blob[1], s.blob[2])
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
	sparts := make([]string, 2, context.temp_allocator)
	for sn, i in s.snap {
		sparts[i] = "-" if !sn.used else fmt.tprintf("%d:%d:%v", sn.ver, sn.dig, sn.pin)
	}
	t.snap = strings.join(sparts, ",", context.temp_allocator)
	t.out = fmt.tprintf("%d/%d,%d/%d", int(s.out[0].out.state), s.out[0].dig, int(s.out[1].out.state), s.out[1].dig)
	t.idx = fmt.tprintf("%v/%v/%d/%d:%d", s.idx.present, s.idx.valid, s.idx.mark, s.idx.rows[0], s.idx.rows[1])
	t.gen = fmt.tprintf("%d", s.gen)
	if !s.plan.act {
		t.plan = "-"
	} else {
		t.plan = fmt.tprintf("%d/%v,%v,%v", s.plan.gen, s.plan.cands[0], s.plan.cands[1], s.plan.cands[2])
	}
	return t
}

apply_init :: proc(s: ^Sim, a: Action) -> bool {
	if a.op != "init" {return false}
	runs += 1
	s^ = {}
	for v, i in ([3]string{"alpha", "beta", "gamma"}) {digests[i] = memory.digest_of(transmute([]u8)v)}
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

// Model index of the head digest, zero for none or a tombstone.
head_dig :: proc(s: ^Sim, sc: int) -> int {
	n := s.n[sc - 1]
	if n == 0 {return 0}
	r := s.hist[sc - 1][n - 1]
	if r.state != .Live {return 0}
	return dig_index(r)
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
	// The blob, the row and the receipt publish together, then validity clears.
	p := s.pend
	i := s.pend_sc - 1
	if s.n[i] >= MAX_ROWS {return false}
	s.hist[i][s.n[i]] = p.rev
	s.n[i] += 1
	if p.rev.state == .Live {
		idx := dig_index(p.rev)
		if idx < 1 || idx > 3 {return false}
		s.blob[idx - 1] = true
	}
	s.rc[s.pend_dl - 1] = Rcpt{used = true, sc = s.pend_sc, verb = s.pend_verb, rev = p.rev}
	s.pend = {}
	ix := memory.after_append(memory.Index{present = s.idx.present, valid = s.idx.valid})
	s.idx.valid = ix.valid
	s.gen += 1
	s.status = "Lost" if lost else "Ok"
	return true
}

// The seal of the head of one scope as the store computes it.
seal_of :: proc(s: ^Sim, sc: int) -> memory.Digest {
	n := s.n[sc - 1]
	frame := memory.seal_start(SCOPES[sc - 1], SNAP_ID, 1 if n > 0 else 0)
	if n > 0 {
		r := s.hist[sc - 1][n - 1]
		memory.seal_member(&frame, memory.Member{key = KEY, version = r.version, state = r.state, digest = r.digest})
	}
	return memory.frame_final(&frame)
}

// The mark formula is independent of the model text but equal to it.
mark_of :: proc(s: ^Sim) -> int {
	total := 0
	for sc in 1 ..= 2 {
		for j in 0 ..< s.n[sc - 1] {
			r := s.hist[sc - 1][j]
			total += sc * 17 + int(r.version) * 7 + dig_index(r) * 3 + 1
		}
	}
	return total
}

rows_of :: proc(s: ^Sim) -> [2]int {
	out: [2]int
	for sc in 1 ..= 2 {
		n := s.n[sc - 1]
		if n > 0 {
			out[sc - 1] = int(s.hist[sc - 1][n - 1].version) * 10 + head_dig_any(s, sc)
		}
	}
	return out
}

// Head digest index including a tombstone as zero.
head_dig_any :: proc(s: ^Sim, sc: int) -> int {
	return head_dig(s, sc)
}

mark_value :: proc(m: int) -> memory.Mark {
	b := [8]u8{}
	v := u64(m)
	for i in 0 ..< 8 {b[i] = u8(v >> u64(8 * i))}
	return memory.Mark{count = 0, digest = memory.digest_of(b[:])}
}

// Roots of one digest in one scope, from the simulated state.
roots_in :: proc(s: ^Sim, sc: int, d: int) -> memory.Roots {
	r: memory.Roots
	n := s.n[sc - 1]
	for j in 0 ..< n {
		rev := s.hist[sc - 1][j]
		if rev.state == .Live && dig_index(rev) == d {
			if j == n - 1 {
				r += memory.Roots{.Head}
			} else {
				r += memory.Roots{.Historical}
			}
		}
	}
	sn := s.snap[sc - 1]
	if sn.used && sn.dig == d {
		if sn.pin {
			r += memory.Roots{.Pinned}
		} else {
			r += memory.Roots{.Snapshot}
		}
	}
	o := s.out[sc - 1]
	if o.out.state == .Active && o.dig == d {
		r += memory.Roots{.Active}
	}
	return r
}

// The primary scope is the smallest one holding a revision of the digest.
// Its roots are local, every other root belongs to the others.
evidence_of :: proc(s: ^Sim, d: int) -> memory.Evidence {
	ev := memory.Evidence{verified = true, owned = true, complete = true, dated = true}
	primary := -1
	for sc in 1 ..= 2 {
		for j in 0 ..< s.n[sc - 1] {
			rev := s.hist[sc - 1][j]
			if rev.state == .Live && dig_index(rev) == d && primary < 0 {
				primary = sc
			}
		}
	}
	for sc in 1 ..= 2 {
		r := roots_in(s, sc, d)
		if sc == primary {
			ev.local = r
		} else {
			ev.others += r
		}
	}
	return ev
}

candidates :: proc(s: ^Sim) -> [3]bool {
	out: [3]bool
	for d in 1 ..= 3 {
		out[d - 1] = s.blob[d - 1] && memory.collectable(evidence_of(s, d))
	}
	return out
}

// Token over the generation and the candidate list.
token_of :: proc(gen: int, c: [3]bool) -> memory.Digest {
	f := memory.frame_start("noko.memory.gc.model")
	memory.frame_u64(&f, u64(gen))
	for flag, i in c {
		memory.frame_u64(&f, 1 if flag else 0)
		if flag {memory.frame_digest(&f, digests[i])}
	}
	return memory.frame_final(&f)
}

snapshot :: proc(s: ^Sim, a: Action) -> bool {
	if a.sc < 1 {return false}
	sc := int(a.sc)
	sn := s.snap[sc - 1]
	computed := seal_of(s, sc)
	switch memory.decide_capture(sn.used, sn.seal, computed) {
	case .Create:
		n := s.n[sc - 1]
		ver: u64
		if n > 0 {ver = s.hist[sc - 1][n - 1].version}
		s.snap[sc - 1] = Snap_Sim{used = true, seal = computed, ver = ver, dig = head_dig(s, sc)}
		s.gen += 1
		s.status = "Captured"
	case .Replay:
		s.status = "SnapReplay"
	case .Conflict:
		s.status = "SnapConflict"
	}
	return true
}

pin :: proc(s: ^Sim, a: Action, target: bool) -> bool {
	if a.sc < 1 {return false}
	i := int(a.sc) - 1
	if !s.snap[i].used {
		s.status = "NotFound"
	} else if s.snap[i].pin == target {
		s.status = "PinReplay"
	} else {
		s.snap[i].pin = target
		s.gen += 1
		s.status = "Pinned" if target else "Unpinned"
	}
	return true
}

stage_out :: proc(s: ^Sim, a: Action) -> bool {
	if a.sc < 1 || a.dig < 1 {return false}
	i, dg := int(a.sc) - 1, int(a.dig)
	switch memory.decide_stage(s.out[i].out, digests[dg - 1]) {
	case .Publish:
		s.blob[dg - 1] = true
		s.out[i] = Out_Sim{out = memory.Output{state = .Active, digest = digests[dg - 1]}, dig = dg}
		s.gen += 1
		s.status = "OutStaged"
	case .Replay:
		s.status = "OutReplay"
	case .Conflict:
		s.status = "OutConflict"
	}
	return true
}

release_out :: proc(s: ^Sim, a: Action) -> bool {
	if a.sc < 1 {return false}
	i := int(a.sc) - 1
	switch memory.decide_release(s.out[i].out) {
	case .Missing:
		s.status = "NotFound"
	case .End:
		s.out[i] = Out_Sim{out = memory.Output{state = .Released}}
		s.gen += 1
		s.status = "Released"
	case .Replay:
		s.status = "ReleaseReplay"
	}
	return true
}

query :: proc(s: ^Sim) -> bool {
	ix := memory.Index{present = s.idx.present, valid = s.idx.valid, mark = mark_value(s.idx.mark)}
	equal := s.idx.rows == rows_of(s)
	s.status = "Fresh" if memory.fresh(ix, mark_value(mark_of(s)), equal) else "Stale"
	return true
}

corrupt :: proc(s: ^Sim, a: Action) -> bool {
	if !s.idx.present {
		s.status = "NoIndex"
		return true
	}
	if a.verb == 0 {
		s.idx.mark += 1
	} else {
		if a.sc < 1 {return false}
		s.idx.rows[a.sc - 1] += 1
	}
	s.status = "Corrupted"
	return true
}

plan :: proc(s: ^Sim) -> bool {
	c := candidates(s)
	s.plan = Plan_Sim{act = true, gen = s.gen, token = token_of(s.gen, c), cands = c}
	s.status = "Planned"
	return true
}

apply_plan :: proc(s: ^Sim, lost: bool) -> bool {
	if !s.plan.act {
		s.status = "NoPlan"
		return true
	}
	now := candidates(s)
	if !memory.admit(s.plan.token, token_of(s.gen, now)) {
		s.status = "StalePlan"
		return true
	}
	// The planned list is what the admitted plan deletes.
	any_cand := false
	for flag, i in s.plan.cands {
		if flag {
			s.blob[i] = false
			any_cand = true
		}
	}
	if any_cand {
		s.gen += 1
		s.plan = {}
	}
	s.status = "AppliedLost" if lost else "Applied"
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
	// Every other store operation waits for the writer lock.
	if s.pend.active {
		switch a.op {
		case "snapshot", "pin", "unpin", "stage", "release", "rebuild", "rebuild_stop", "query", "corrupt", "plan", "apply", "apply_stop", "apply_lost":
			s.status = "Busy"
			return true
		}
		return false
	}
	switch a.op {
	case "snapshot":
		return snapshot(s, a)
	case "pin":
		return pin(s, a, true)
	case "unpin":
		return pin(s, a, false)
	case "stage":
		return stage_out(s, a)
	case "release":
		return release_out(s, a)
	case "rebuild":
		s.idx = Index_Sim{present = true, valid = true, mark = mark_of(s), rows = rows_of(s)}
		s.status = "Rebuilt"
		return true
	case "rebuild_stop", "apply_stop":
		s.status = "Stopped"
		return true
	case "query":
		return query(s)
	case "corrupt":
		return corrupt(s, a)
	case "plan":
		return plan(s)
	case "apply":
		return apply_plan(s, false)
	case "apply_lost":
		return apply_plan(s, true)
	}
	return false
}

compare_text :: proc(diffs: ^[dynamic]q.Field_Diff, label: string, want, got: Text) -> bool {
	ok := q.check_field(diffs, fmt.tprintf("%s.h1", label), want.h[0], got.h[0])
	ok = q.check_field(diffs, fmt.tprintf("%s.h2", label), want.h[1], got.h[1]) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.blob", label), want.blob, got.blob) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.rc", label), want.rc, got.rc) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.pend", label), want.pend, got.pend) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.snap", label), want.snap, got.snap) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.out", label), want.out, got.out) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.idx", label), want.idx, got.idx) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.gen", label), want.gen, got.gen) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.plan", label), want.plan, got.plan) && ok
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
		name = "memory-retention", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if runs == 0 || steps == 0 {os.exit(1)}
}
