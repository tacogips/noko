package main

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import fc "../../flowcore"
import rp "../../reviewpersist"
import rs ".."

// Replays the independent Quint model of review_targets.qnt through public
// production calls only. Finding sets come from canonical_set, decisions from
// review_prepare and a restart from review_rebuild over the committed records.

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
	limit, used, rev, claim, content, pending, active,
	dvisits, dstreak, dprev, ivisits, istreak, iprev,
	dorigin, iorigin, vgate, agate, accepted, stop, cause,
	live, lserial, lattempt, lclaim, high,
}
Snap :: [Field]u64

field_names := [len(Field)]string{
	"limit", "used", "rev", "claim", "content", "pending", "active",
	"dvisits", "dstreak", "dprev", "ivisits", "istreak", "iprev",
	"dorigin", "iorigin", "vgate", "agate", "accepted", "stop", "cause",
	"live", "lserial", "lattempt", "lclaim", "high",
}

input_names := [13]string{
	"op", "limit", "rev", "serial", "attempt", "krole", "claim", "content",
	"verdict", "gate", "dest", "fs", "ord",
}

known_ops := [8]string{"init", "claim", "reserve", "recover", "restart", "dispatch", "complete", "poll"}
known_verdicts := [5]string{"", "pass", "reject", "repair", "accept"}

Action :: struct {
	op, verdict: string,
	limit, rev, serial, attempt, krole, claim, content, gate, dest, fs, ord: u64,
}

Expected :: struct {
	st: Snap,
	status: string,
}

State :: struct {
	plan: ^fc.Plan,
	cur, scratch: ^rs.Review_Workspace,
	header: rs.Review_Header,
	records: [dynamic]rs.Review_Record,
	next: int,
	clock: u64,
	status: string,
	snap: Snap,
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

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"inp", "st", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, input_names[:]) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.verdict = q.expect_string(q.field_value(r, "verdict")) or_return
	v.limit = number(r, "limit") or_return
	v.rev = number(r, "rev") or_return
	v.serial = number(r, "serial") or_return
	v.attempt = number(r, "attempt") or_return
	v.krole = number(r, "krole") or_return
	v.claim = number(r, "claim") or_return
	v.content = number(r, "content") or_return
	v.gate = number(r, "gate") or_return
	v.dest = number(r, "dest") or_return
	v.fs = number(r, "fs") or_return
	v.ord = number(r, "ord") or_return
	if index_of(known_ops[:], v.op) < 0 || index_of(known_verdicts[:], v.verdict) < 0 ||
	   v.limit > 16 || v.krole > 3 || v.gate > 2 || v.dest > 2 || v.fs > 3 || v.ord > 1 || v.content > 16 {
		return {}, bad("input outside model")
	}
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	s := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(s, field_names[:]) or_return
	for f in Field {
		e.st[f] = number(s, field_names[int(f)]) or_return
	}
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

digest :: proc(id: u64) -> (d: [32]u8) {
	d[0] = u8(id)
	return
}

// Two tuples per set. The second defect names the set. Order one swaps them.
finding_digest :: proc(target: rp.Target, id, order: u64) -> (d: rp.Digest, ok: bool) {
	defects := [4]string{"", "D1", "D2", "D3"}
	list := [2]rp.Finding{
		{rule = "R1", location = "src/a.odin", severity = .High, defect = "D0"},
		{rule = "R2", location = "src/b.odin", severity = .Low, defect = defects[id]},
	}
	if order == 1 {list[0], list[1] = list[1], list[0]}
	set, _, err := rp.canonical_set(list[:])
	if err != .None {return {}, false}
	defer delete(set)
	return rp.target_set_digest(target, set), true
}

// Name a stored history digest. An unknown digest never equals a model value.
previous_id :: proc(target: rp.Target, h: rp.Conv) -> u64 {
	if !h.has_previous {return 0}
	for id in u64(1)..=3 {
		sum, ok := finding_digest(target, id, 0)
		if ok && h.previous == sum {return id}
	}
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
	o[.active] = u64(w.target)
	o[.dvisits] = u64(w.paired.design.visits)
	o[.dstreak] = u64(w.paired.design.streak)
	o[.dprev] = previous_id(.Design, w.paired.design)
	o[.ivisits] = u64(w.paired.implementation.visits)
	o[.istreak] = u64(w.paired.implementation.streak)
	o[.iprev] = previous_id(.Implementation, w.paired.implementation)
	o[.dorigin] = u64(w.sets[.Design].origin)
	o[.iorigin] = u64(w.sets[.Implementation].origin)
	o[.vgate] = u64(w.verify.gate) if w.verify.present else 0
	o[.agate] = u64(w.approval.gate) if w.approval.present else 0
	o[.accepted] = 1 if w.gate.accepted else 0
	o[.stop] = u64(w.stop)
	o[.cause] = u64(w.terminal.cause)
	o[.lclaim] = w.active_claim
	o[.high] = w.highest_attempt
	if w.active_n == 1 {
		entry := w.active[0]
		o[.live] = 1 if entry.phase == .Reserved else 2
		o[.lserial] = u64(entry.key.ticket.serial)
		o[.lattempt] = entry.key.attempt
	}
	s.snap = o
	return true
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" || a.limit < 3 || a.gate < 1 || (count > 0 && ran == 0) {return false}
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
		initial = rp.Target(a.gate),
	}
	if !rs.review_create(s.cur, plan, s.header) {return false}
	s.status = "Created"
	return observe(s)
}

command :: proc(s: ^State, a: Action) -> (c: rs.Review_Command, ok: bool) {
	key := rs.Key{
		identity = s.header.base.identity,
		ticket = {run_id = 7, serial = u32(a.serial), step = u32(a.krole) + 1},
		attempt = a.attempt,
	}
	switch a.op {
	case "claim": c.op = .Claim
	case "reserve": c.op = .Reserve
	case "recover": c.op = .Recover
	case "poll": c.op = .Poll
	case "dispatch": c.op, c.key, c.claim = .Dispatch, key, a.claim
	case "complete":
		c.op, c.key, c.claim, c.content = .Complete, key, a.claim, a.content
		c.outcome = .Success
		c.output = {size = 40, hash = digest(77)}
		tree := a.content + 1
		c.evidence = {input = digest(1), tree = digest(tree), proof = digest(21), gate = rp.Target(a.gate), destination = rp.Target(a.dest)}
		switch a.verdict {
		case "pass": c.verdict = .Passed
		case "reject": c.verdict = .Rejected
		case "repair":
			c.verdict = .Repaired
			c.evidence.tree, c.evidence.proof = digest(tree + 1), {}
		case "accept": c.verdict = .Accepted
		case: return {}, false
		}
		if a.fs != 0 {
			// The set binds its destination. Without one it binds the answering gate.
			bound := rp.Target(a.dest) if a.dest != 0 else rp.Target(a.gate)
			sum, found := finding_digest(bound, a.fs, a.ord)
			if !found {return {}, false}
			c.evidence.findings = sum
			c.evidence.findings_ref = {size = 40, hash = digest(100 + a.fs)}
		}
	case: return {}, false
	}
	return c, true
}

read_record :: proc(ctx: rawptr, current: ^rs.Review_Workspace) -> (record: rs.Review_Record, status: rs.Read_Status) {
	s := (^State)(ctx)
	if s.next == len(s.records) {return {}, .End}
	record = s.records[s.next]
	s.next += 1
	return record, .Next
}

// A fresh process has only the header and the committed records.
restart :: proc(s: ^State) -> bool {
	a, b := new(rs.Review_Workspace), new(rs.Review_Workspace)
	defer {
		free(a)
		free(b)
	}
	s.next = 0
	head, ok := rs.review_rebuild(a, b, s.plan, s.header, s.header.base.identity, s.cur.revision, read_record, s)
	if !ok {return false}
	s.cur^ = head^
	return true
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

apply_step :: proc(s: ^State, a: Action) -> bool {
	if s.cur == nil || a.op == "init" {return false}
	ran += 1
	if a.op == "restart" {
		s.status = "Restarted" if restart(s) else "Broken"
		return observe(s)
	}
	cmd, built := command(s, a)
	if !built {return false}
	s.clock += 1
	d := rs.review_prepare(s.cur, s.plan, s.header.base.identity, a.rev, {now_ms = s.clock}, cmd, s.scratch)
	s.status = status_name(d.status)
	if d.status == .Prepared {
		append(&s.records, d.record)
		s.cur, s.scratch = s.scratch, s.cur
	}
	return observe(s)
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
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
	delete(s.records)
}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name = "review-targets", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if count == 0 || ran == 0 {os.exit(1)}
}
