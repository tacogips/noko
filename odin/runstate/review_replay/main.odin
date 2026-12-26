package main

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import fc "../../flowcore"
import rp "../../reviewpersist"
import rs ".."

// Replays the independent Quint model of review_persist.qnt through the public
// durable review decisions only. It owns the traces, a plan, a header and two
// workspaces. Every step compares the inputs it sent, the status, the effect
// and all observable state. No test-only alternative exists in production.

PLAN :: `{"format":"noko-local-v1","id":"rv","entryStepId":"start",
 "nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
 "steps":[{"id":"start","nodeId":"seed"},{"id":"v","nodeId":"ag"},{"id":"r","nodeId":"ag"},{"id":"p","nodeId":"ag"},{"id":"a","nodeId":"ag"}],
 "transitions":[
 {"fromStepId":"start","target":{"kind":"local","toStepId":"v"}},
 {"fromStepId":"v","target":{"kind":"local","toStepId":"r"}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"a","otherwise":true}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"p","equals":"x"}},
 {"fromStepId":"p","target":{"kind":"local","toStepId":"a"}}]}`

// The order here is the order of field_names and of the model state record.
Field :: enum {
	limit, used, rev, claim, content, pending,
	gv, ga, accepted, visits, streak, prev, cstop, stop,
	live, lclaim, lserial, lattempt, high,
	vp, vtree, vproof, ap, aproof, tree,
	cause, uncertain, published, closed, succ,
}
Snap :: [Field]u64

field_names := [len(Field)]string{
	"limit", "used", "rev", "claim", "content", "pending",
	"gv", "ga", "accepted", "visits", "streak", "prev", "cstop", "stop",
	"live", "lclaim", "lserial", "lattempt", "high",
	"vp", "vtree", "vproof", "ap", "aproof", "tree",
	"cause", "uncertain", "published", "closed", "succ",
}

input_names := [14]string{
	"op", "limit", "rev", "serial", "attempt", "krole", "claim", "content",
	"verdict", "outcome", "tree", "proof", "fs", "ord",
}

known_ops := [10]string{"init", "claim", "reserve", "dispatch", "complete", "cancel", "recover", "poll", "invalidate", "skip"}
known_verdicts := [6]string{"", "pass", "reject", "repair", "accept", "invalid"}
known_outcomes := [6]string{"", "ok", "failed", "timeout", "cancelled", "lost"}

Action :: struct {
	op: string,
	limit, rev, serial, attempt, krole, claim, content: u64,
	verdict, outcome: string,
	tree, proof, fs, ord: u64,
}

Effect :: struct {issued, closed: u64}

// What this consumer handed to the production decision.
Sent :: struct {op, rev, serial, attempt, step, claim, content, outcome, verdict, tree, proof, fs: u64}

Expected :: struct {
	st: Snap,
	status: string,
	fx: Effect,
	inp: Action,
}

State :: struct {
	plan: ^fc.Plan,
	cur, scratch: ^rs.Review_Workspace,
	header: rs.Review_Header,
	clock: u64,
	status: string,
	fx: Effect,
	sent: Sent,
	snap: Snap,
	// Order zero digests of finding sets one to three, used to name a stored set.
	known: [4]rp.Digest,
}

count, ran: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

number :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

index_of :: proc(list: []string, text: string) -> int {
	for item, i in list {
		if item == text {return i}
	}
	return -1
}

decode_input :: proc(r: q.Record) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(r, input_names[:]) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.verdict = q.expect_string(q.field_value(r, "verdict")) or_return
	v.outcome = q.expect_string(q.field_value(r, "outcome")) or_return
	v.limit = number(r, "limit") or_return
	v.rev = number(r, "rev") or_return
	v.serial = number(r, "serial") or_return
	v.attempt = number(r, "attempt") or_return
	v.krole = number(r, "krole") or_return
	v.claim = number(r, "claim") or_return
	v.content = number(r, "content") or_return
	v.tree = number(r, "tree") or_return
	v.proof = number(r, "proof") or_return
	v.fs = number(r, "fs") or_return
	v.ord = number(r, "ord") or_return
	if index_of(known_ops[:], v.op) < 0 || index_of(known_verdicts[:], v.verdict) < 0 ||
	   index_of(known_outcomes[:], v.outcome) < 0 || v.limit > 12 || v.rev > 4096 || v.serial > 16 ||
	   v.attempt > 64 || v.krole > 3 || v.claim > 64 || v.content > 16 || v.tree > 7 || v.proof > 7 ||
	   v.fs > 3 || v.ord > 1 {
		return {}, bad("input outside model")
	}
	return v, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"inp", "st", "status", "fx"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	return decode_input(r)
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	s := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(s, field_names[:]) or_return
	for f in Field {
		e.st[f] = number(s, field_names[int(f)]) or_return
	}
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	x := q.expect_record(q.field_value(row, "fx")) or_return
	q.require_exact_fields(x, {"issued", "closed"}) or_return
	e.fx.issued = number(x, "issued") or_return
	e.fx.closed = number(x, "closed") or_return
	i := q.expect_record(q.field_value(row, "inp")) or_return
	e.inp = decode_input(i) or_return
	return e, nil
}

flag :: proc(on: bool) -> u64 {
	return 1 if on else 0
}

digest :: proc(id: u64) -> (d: [32]u8) {
	d[0] = u8(id)
	return
}

verdict_of :: proc(text: string) -> fc.Review_Verdict {
	switch text {
	case "pass": return .Passed
	case "reject": return .Rejected
	case "repair": return .Repaired
	case "accept": return .Accepted
	}
	return .Invalid
}

outcome_of :: proc(text: string) -> rs.Outcome {
	switch text {
	case "ok": return .Success
	case "failed": return .Failed
	case "timeout": return .Timeout
	case "cancelled": return .Cancelled
	case "lost": return .Lost
	}
	return .None
}

// Two tuples per set. The second defect names the set. Order one swaps them.
finding_digest :: proc(id, order: u64) -> (d: rp.Digest, ok: bool) {
	defects := [4]string{"", "D1", "D2", "D3"}
	list := [2]rp.Finding{
		{rule = "R1", location = "src/a.odin", severity = .High, defect = "D0"},
		{rule = "R2", location = "src/b.odin", severity = .Low, defect = defects[id]},
	}
	if order == 1 {list[0], list[1] = list[1], list[0]}
	bytes, sum, err := rp.canonical_set(list[:])
	if err != .None {return {}, false}
	delete(bytes)
	return sum, true
}

// What the model says should have been sent for this decoded action.
want_sent :: proc(a: Action) -> Sent {
	w := Sent{op = u64(index_of(known_ops[:], a.op)), rev = a.rev}
	switch a.op {
	case "dispatch":
		w.serial, w.attempt, w.step, w.claim = a.serial, a.attempt, a.krole + 1, a.claim
	case "invalidate":
		w.tree = a.tree
	case "complete":
		w.serial, w.attempt, w.step, w.claim, w.content = a.serial, a.attempt, a.krole + 1, a.claim, a.content
		w.outcome = u64(outcome_of(a.outcome))
		if a.outcome == "ok" {
			w.verdict = u64(verdict_of(a.verdict))
			w.tree, w.proof, w.fs = a.tree, a.proof, a.fs
		}
	}
	return w
}

// Build the public command from the decoded action and record what was built.
command :: proc(s: ^State, a: Action) -> (c: rs.Review_Command, sent: Sent, ok: bool) {
	key := rs.Key{
		identity = s.header.base.identity,
		ticket = {run_id = 7, serial = u32(a.serial), step = u32(a.krole) + 1},
		attempt = a.attempt,
	}
	sent = Sent{op = u64(index_of(known_ops[:], a.op)), rev = a.rev}
	switch a.op {
	case "claim": c.op = .Claim
	case "reserve": c.op = .Reserve
	case "recover": c.op = .Recover
	case "poll": c.op = .Poll
	case "cancel": c.op, c.reason = .Stop, .Cancel
	case "dispatch":
		c.op, c.key, c.claim = .Dispatch, key, a.claim
		sent.serial, sent.attempt = u64(c.key.ticket.serial), c.key.attempt
		sent.step, sent.claim = u64(c.key.ticket.step), c.claim
	case "invalidate":
		c.op = .Invalidate
		c.evidence.tree = digest(a.tree)
		sent.tree = u64(c.evidence.tree[0])
	case "complete":
		c.op, c.key, c.claim, c.content = .Complete, key, a.claim, a.content
		c.outcome = outcome_of(a.outcome)
		sent.serial, sent.attempt = u64(c.key.ticket.serial), c.key.attempt
		sent.step, sent.claim, sent.content = u64(c.key.ticket.step), c.claim, c.content
		sent.outcome = u64(c.outcome)
		if c.outcome == .Success {
			c.verdict = verdict_of(a.verdict)
			c.evidence = {input = digest(1), tree = digest(a.tree), proof = digest(a.proof)}
			if a.fs != 0 {
				sum, found := finding_digest(a.fs, a.ord)
				if !found {return {}, {}, false}
				c.evidence.findings = sum
				c.evidence.findings_ref = {size = 40, hash = digest(100 + a.fs)}
			}
			c.output = {size = 40, hash = digest(77)}
			sent.verdict, sent.fs = u64(c.verdict), a.fs
			sent.tree, sent.proof = u64(c.evidence.tree[0]), u64(c.evidence.proof[0])
		}
	case: return {}, {}, false
	}
	return c, sent, true
}

previous_id :: proc(s: ^State) -> u64 {
	if !s.cur.conv.has_previous {return 0}
	for id in 1..=3 {
		if s.cur.conv.previous == s.known[id] {return u64(id)}
	}
	// A digest this model never names. It cannot equal a model value.
	return 99
}

observe :: proc(s: ^State) -> bool {
	w := s.cur
	if w == nil || w.active_n < 0 || w.active_n > 1 {return false}
	o: Snap
	o[.limit] = u64(w.header.base.limit)
	o[.used] = u64(w.scheduler.used)
	o[.rev] = w.revision
	o[.claim] = w.conv.claim
	o[.content] = w.gate.revision
	o[.pending] = u64(w.gate.pending)
	o[.gv] = flag(w.gate.verified)
	o[.ga] = flag(w.gate.approved)
	o[.accepted] = flag(w.gate.accepted)
	o[.visits] = u64(w.conv.visits)
	o[.streak] = u64(w.conv.streak)
	o[.prev] = previous_id(s)
	o[.cstop] = flag(w.conv.stopped)
	o[.stop] = u64(w.stop)
	o[.lclaim] = w.active_claim
	o[.high] = w.highest_attempt
	if w.active_n == 1 {
		entry := w.active[0]
		o[.live] = 1 if entry.phase == .Reserved else 2
		o[.lserial] = u64(entry.key.ticket.serial)
		o[.lattempt] = entry.key.attempt
	}
	o[.vp] = flag(w.verify.present)
	o[.vtree] = u64(w.verify.tree[0])
	o[.vproof] = u64(w.verify.proof[0])
	o[.ap] = flag(w.approval.present)
	o[.aproof] = u64(w.approval.proof[0])
	o[.tree] = u64(w.tree[0])
	o[.cause] = u64(w.terminal.cause)
	o[.uncertain] = u64(w.terminal.uncertain_count)
	o[.published] = flag(w.terminal.sink.size > 0)
	for i in 0 ..< len(w.receipts) {
		if w.receipts[i].disposition != .Absent {o[.closed] += 1}
		if w.receipts[i].disposition == .Success {o[.succ] += 1}
	}
	s.snap = o
	return true
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" || a.limit < 3 || a.limit > 12 || (count > 0 && ran == 0) {return false}
	for f in Field {
		if fmt.tprintf("%v", f) != field_names[int(f)] {return false}
	}
	count += 1
	ran = 0
	plan, code := fc.plan_compile(transmute([]u8)string(PLAN), context.allocator)
	if code != .None {return false}
	s.plan = plan
	s.cur, s.scratch = new(rs.Review_Workspace), new(rs.Review_Workspace)
	s.header = {
		base = {identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = u32(a.limit), deadline_ms = 1000},
		steps = {1, 2, 3, 4}, contract = {0 = 3},
		max_visits = rp.MAX_VISITS, max_equal = rp.MAX_EQUAL, device = 5, inode = 6,
	}
	if !rs.review_create(s.cur, plan, s.header) {return false}
	for id in 1..=3 {
		sum, found := finding_digest(u64(id), 0)
		if !found {return false}
		s.known[id] = sum
	}
	s.status = "Created"
	s.fx = {}
	s.sent = {}
	return observe(s)
}

status_name :: proc(status: rs.Status) -> string {
	switch status {
	case .Invalid: return "Invalid"
	case .Prepared: return "Prepared"
	case .Rejected_Identity: return "Rejected_Identity"
	case .Rejected_Revision: return "Rejected_Revision"
	case .Frozen: return "Frozen"
	case .Stale: return "Stale"
	case .Idle: return "Idle"
	}
	return "?"
}

skip_name :: proc(next: rp.Next) -> string {
	switch next {
	case .Rejected_State: return "Rejected_State"
	case .Repair: return "Repair"
	case .Stop_Cap: return "Stop_Cap"
	case .Stop_Repeat: return "Stop_Repeat"
	}
	return "?"
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if s.cur == nil || a.op == "init" {return false}
	ran += 1
	s.fx = {}
	if a.op == "skip" {
		// The host never calls a skip. The kernel is called directly on the live state.
		s.sent = Sent{op = u64(index_of(known_ops[:], a.op)), rev = a.rev}
		s.status = skip_name(rp.conv_skip(&s.cur.conv))
		return observe(s)
	}
	cmd, sent, built := command(s, a)
	if !built {return false}
	s.sent = sent
	s.clock += 1
	d := rs.review_prepare(s.cur, s.plan, s.header.base.identity, a.rev, {now_ms = s.clock}, cmd, s.scratch)
	s.status = status_name(d.status)
	if d.status == .Prepared {
		s.cur, s.scratch = s.scratch, s.cur
		if d.record.has_issued {s.fx.issued = d.record.issued.attempt}
		if d.record.has_closed {s.fx.closed = u64(d.record.closed.disposition)}
	}
	return observe(s)
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "fx.issued", e.fx.issued, s.fx.issued) && ok
	ok = q.check_field(diffs, "fx.closed", e.fx.closed, s.fx.closed) && ok
	if e.inp.op != "init" {
		ok = q.check_field(diffs, "sent", fmt.tprintf("%v", want_sent(e.inp)), fmt.tprintf("%v", s.sent)) && ok
	}
	for f in Field {
		ok = q.check_field(diffs, fmt.tprintf("st.%v", f), e.st[f], s.snap[f]) && ok
	}
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^State) {
	if s.plan != nil {fc.plan_release(&s.plan)}
	if s.cur != nil {free(s.cur)}
	if s.scratch != nil {free(s.scratch)}
}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name = "review-persist", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if count == 0 || ran == 0 {os.exit(1)}
}
