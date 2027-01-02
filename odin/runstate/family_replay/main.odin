package main

// External replay of odin/runstate/family_model.qnt. It imports only the public
// family decisions. Every Quint action is decoded, turned into one public
// family_prepare call and the committed record is folded again through
// family_apply on a second workspace. Both heads are observed after every step
// and compared with the model, so a divergence names the step and the field.

import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import fc "../../flowcore"
import rs ".."

PARENT :: `{"format":"noko-local-v1","id":"parent","entryStepId":"a","nodes":[{"id":"lit","kind":"literal","text":"seed"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"lit"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}},{"fromStepId":"b","target":{"kind":"local","toStepId":"c"}}]}`
CHILD :: `{"format":"noko-local-v1","id":"child","entryStepId":"a","nodes":[{"id":"p","kind":"pass"},{"id":"lit","kind":"literal","text":"child-sink"}],"steps":[{"id":"a","nodeId":"p"},{"id":"b","nodeId":"lit"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}`

SEED :: "seed"
CHILD_TEXT :: "child-sink"
DEADLINE_MS :: 40
CHILD_NO :: 3
POLICY_NO :: 2
CHILD_POLICY_NO :: 4

Field :: enum {
	id, limit, rev, clock, charged, term, cterm, link, lcause, lsink, psink,
	pused, pact, cused, cact, rres, rstart, rsettle,
}

Snapshot :: [Field]u64

fields := [Field]string{
	.id = "id", .limit = "limit", .rev = "rev", .clock = "clock", .charged = "charged",
	.term = "term", .cterm = "cterm", .link = "link", .lcause = "lcause", .lsink = "lsink",
	.psink = "psink", .pused = "pused", .pact = "pact", .cused = "cused", .cact = "cact",
	.rres = "rres", .rstart = "rstart", .rsettle = "rsettle",
}

input_names := [?]string{"op", "limit", "id", "dg", "rev", "key", "now", "cancel"}

Action :: struct {
	op, key: string,
	limit, id, dg, rev, now: u64,
	cancel: bool,
}

Expected :: struct {
	cur, prev: Snapshot,
	status: string,
}

State :: struct {
	pp, cp: ^fc.Plan,
	head, scratch: ^rs.Family_Workspace,
	mirror, mirror_scratch: ^rs.Family_Workspace,
	prev, cur, folded: Snapshot,
	status: string,
}

count, steps: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

number :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "prev", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, input_names[:]) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.key = q.expect_string(q.field_value(r, "key")) or_return
	v.limit = number(r, "limit") or_return
	v.id = number(r, "id") or_return
	v.dg = number(r, "dg") or_return
	v.rev = number(r, "rev") or_return
	v.now = number(r, "now") or_return
	v.cancel = q.expect_bool(q.field_value(r, "cancel")) or_return
	if v.id < 1 || v.id > 2 || v.limit < 2 || v.limit > 6 || v.dg > 1 || v.rev > rs.MAX_REVISION ||
	   v.now > 45 || (v.key != "live" && v.key != "stale") {
		return {}, bad("input outside model")
	}
	return v, nil
}

snapshot :: proc(row: q.Record, name: string) -> (s: Snapshot, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, name)) or_return
	names: [32]string
	n := 0
	for f in Field {
		names[n] = fields[f]
		n += 1
	}
	q.require_exact_fields(r, names[:n]) or_return
	for f in Field {s[f] = number(r, fields[f]) or_return}
	return s, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.cur = snapshot(row, "cur") or_return
	e.prev = snapshot(row, "prev") or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

// Public-only input reference: SHA-256 and byte length of the literal, the same
// definition the production journal uses, built here from core:crypto/sha2.
digest_ref :: proc(text: string) -> (ref: rs.Ref) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)text)
	sha2.final(&ctx, ref.hash[:])
	ref.size = u32(len(text))
	return
}

identity :: proc(id, dg: u64) -> rs.Identity {
	return {run_id = id, definition = {0 = u8(1 + dg)}, policy = {0 = POLICY_NO}}
}

sink_code :: proc(r: rs.Ref) -> u64 {
	if r == (rs.Ref{}) {return 0}
	if r == digest_ref(CHILD_TEXT) {return 1}
	return 9
}

// A member's job as the model sees it. A terminal run holds no active job.
active_code :: proc(w: ^rs.Workspace, family_stopped: bool) -> u64 {
	if family_stopped || w.terminal.cause != .None || w.active_n == 0 {return 0}
	return 1 if w.active[0].phase == .Reserved else 2
}

// Every observable comes from the public workspace and the public view.
observe :: proc(w: ^rs.Family_Workspace) -> (o: Snapshot, ok: bool) {
	v, viewed := rs.family_view(w)
	if !viewed {return {}, false}
	stopped := w.parent.terminal.cause != .None
	o[.id] = w.header.root.identity.run_id
	o[.limit] = u64(w.header.root.limit)
	o[.rev] = v.revision
	o[.clock] = w.last_ms
	o[.charged] = u64(v.charged)
	o[.term] = u64(w.parent.terminal.cause)
	o[.cterm] = u64(w.child.terminal.cause) if v.child_started else 0
	o[.link] = u64(v.link.phase)
	o[.lcause] = u64(v.link.cause)
	o[.lsink] = sink_code(v.link.sink)
	o[.psink] = sink_code(w.parent.terminal.sink)
	o[.pused] = u64(w.parent.scheduler.used)
	o[.pact] = active_code(&w.parent, false)
	o[.cused] = u64(w.child.scheduler.used)
	o[.cact] = active_code(&w.child, stopped)
	o[.rres] = v.link.reserved
	o[.rstart] = v.link.started
	o[.rsettle] = v.link.settled
	return o, true
}

make_heads :: proc(s: ^State, a: Action) -> bool {
	pp, pcode := fc.plan_compile(transmute([]u8)string(PARENT), context.allocator)
	if pcode != .None {return false}
	s.pp = pp
	cp, ccode := fc.plan_compile_seeded(transmute([]u8)string(CHILD), context.allocator)
	if ccode != .None {return false}
	s.cp = cp
	call, shaped := rs.family_shape(s.pp, s.cp)
	if !shaped {return false}
	s.head, s.scratch = new(rs.Family_Workspace), new(rs.Family_Workspace)
	s.mirror, s.mirror_scratch = new(rs.Family_Workspace), new(rs.Family_Workspace)
	h := rs.Family_Header{
		root = {identity = identity(a.id, 0), limit = u32(a.limit), deadline_ms = DEADLINE_MS},
		child_definition = {0 = CHILD_NO}, child_policy = {0 = CHILD_POLICY_NO},
		input = digest_ref(SEED),
		call_step = call,
	}
	return rs.family_create(s.head, s.pp, s.cp, h) && rs.family_create(s.mirror, s.pp, s.cp, h)
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" || a.cancel || a.rev != 0 || a.now != 0 || a.dg != 0 || (count > 0 && steps == 0) {return false}
	count += 1
	steps = 0
	if !make_heads(s, a) {return false}
	s.status = "Created"
	o, ok := observe(s.head)
	s.cur, s.folded = o, o
	return ok
}

// The live key of the member the operation addresses. A missing job gets an
// unrelated key so the command is still well formed and is refused as stale.
member_key :: proc(s: ^State, op: string, stale: bool) -> rs.Key {
	k := rs.Key{identity = s.head.header.root.identity, attempt = 1}
	child_op := op == "c_dispatch" || op == "c_complete" || op == "c_fail"
	if child_op {
		if s.head.link.phase >= .Started && s.head.child.active_n > 0 {k = s.head.child.active[0].key}
	} else if s.head.parent.active_n > 0 {
		k = s.head.parent.active[0].key
	}
	if stale {k.attempt += 9}
	return k
}

command :: proc(op: string, key: rs.Key) -> (c: rs.Family_Command, ok: bool) {
	switch op {
	case "p_reserve": c = {op = .Parent, event = {op = .Reserve}}
	case "p_dispatch": c = {op = .Parent, event = {op = .Dispatch, key = key}}
	case "p_complete": c = {op = .Parent, event = {op = .Complete, key = key, outcome = .Success}}
	case "p_fail": c = {op = .Parent, event = {op = .Complete, key = key, outcome = .Failed}}
	case "call": c = {op = .Reserve_Call, key = key}
	case "start": c = {op = .Start_Child, key = key}
	case "c_reserve": c = {op = .Child, event = {op = .Reserve}}
	case "c_dispatch": c = {op = .Child, event = {op = .Dispatch, key = key}}
	case "c_complete": c = {op = .Child, event = {op = .Complete, key = key, outcome = .Success}}
	case "c_fail": c = {op = .Child, event = {op = .Complete, key = key, outcome = .Failed}}
	case "publish": c = {op = .Publish_Call, key = key}
	case "cancel": c = {op = .Stop, event = {op = .Stop, reason = .Cancel}}
	case "poll": c = {op = .Stop, event = {op = .Poll}}
	case: return {}, false
	}
	return c, true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if s.head == nil || a.limit != s.cur[.limit] {return false}
	cmd, known := command(a.op, member_key(s, a.op, a.key == "stale"))
	if !known {return false}
	s.prev = s.cur
	d := rs.family_prepare(
		s.head, s.pp, s.cp, identity(a.id, a.dg), a.rev, {now_ms = a.now, cancel = a.cancel}, cmd, s.scratch)
	switch d.status {
	case .Invalid: return false
	case .Prepared:
		// The same record must rebuild the same head without launch authority.
		if !rs.family_apply(s.mirror, s.pp, s.cp, d.record, s.mirror_scratch) {return false}
		s.head, s.scratch = s.scratch, s.head
		s.mirror, s.mirror_scratch = s.mirror_scratch, s.mirror
		s.status = "Prepared"
	case .Rejected_Identity: s.status = "Rejected_Identity"
	case .Rejected_Revision: s.status = "Rejected_Revision"
	case .Frozen: s.status = "Frozen"
	case .Stale: s.status = "Stale"
	case .Idle: s.status = "Idle"
	}
	steps += 1
	ok1, ok2: bool
	s.cur, ok1 = observe(s.head)
	s.folded, ok2 = observe(s.mirror)
	return ok1 && ok2
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
	for f in Field {
		ok = q.check_field(diffs, fmt.tprintf("cur.%s", fields[f]), e.cur[f], s.cur[f]) && ok
		ok = q.check_field(diffs, fmt.tprintf("prev.%s", fields[f]), e.prev[f], s.prev[f]) && ok
		// The journal fold must land on the same head as the live decision.
		ok = q.check_field(diffs, fmt.tprintf("fold.%s", fields[f]), e.cur[f], s.folded[f]) && ok
	}
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^State) {
	if s.pp != nil {fc.plan_release(&s.pp)}
	if s.cp != nil {fc.plan_release(&s.cp)}
	if s.head != nil {free(s.head)}
	if s.scratch != nil {free(s.scratch)}
	if s.mirror != nil {free(s.mirror)}
	if s.mirror_scratch != nil {free(s.mirror_scratch)}
}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name = "runstate-family", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if count == 0 || steps == 0 {os.exit(1)}
}
