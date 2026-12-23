package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import q "../../../vendor/raven/quint-odin"
import fr "../../../odin/flowrun"
import rp "../../../odin/reviewpersist"
import rs "../../../odin/runstate"
import st "../../../odin/runstore"

// Replays tests/review_skip/skip.qnt through the public production decisions on
// a real private journal. Each step prepares, appends or reopens. The expected
// state is only compared and never written into production.

PLAN :: `{"format":"noko-local-v1","id":"rv","entryStepId":"start",
 "nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
 "steps":[{"id":"start","nodeId":"seed"},{"id":"v","nodeId":"ag"},{"id":"r","nodeId":"ag"},{"id":"p","nodeId":"ag"},{"id":"a","nodeId":"ag"}],
 "transitions":[
 {"fromStepId":"start","target":{"kind":"local","toStepId":"v"}},
 {"fromStepId":"v","target":{"kind":"local","toStepId":"r"}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"a","otherwise":true}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"p","equals":"x"}},
 {"fromStepId":"p","target":{"kind":"local","toStepId":"a"}}]}`

DEADLINE :: 1000

// The order here is the order of field_names and of the model state record.
Field :: enum {
	limit, used, rev, claim, content, pending, verified, approved, accepted,
	visits, streak, prev, stop, cause, live, lclaim, tree, published,
}
Snap :: [Field]u64

field_names := [len(Field)]string{
	"limit", "used", "rev", "claim", "content", "pending", "verified", "approved", "accepted",
	"visits", "streak", "prev", "stop", "cause", "live", "lclaim", "tree", "published",
}
input_names := [10]string{"op", "limit", "rev", "claim", "content", "tree", "proof", "fs", "ord", "at"}
known_ops := [11]string{"init", "reserve", "dispatch", "reopen", "verify", "pass", "reject", "repair", "accept", "skip", "invalidate"}

Action :: struct {
	op, at: string,
	limit, rev, claim, content, tree, proof, fs, ord: u64,
}

Expected :: struct {
	st: Snap,
	status: string,
}

Blob :: struct {
	ref: rs.Ref,
	data: []u8,
}

State :: struct {
	plan: ^fr.Plan,
	head, spare, probe: ^rs.Review_Workspace,
	header: rs.Review_Header,
	path: [18]u8,
	root: posix.FD,
	owner: st.Owner,
	token: u64,
	stamp: st.Stamp,
	blobs: [dynamic]Blob,
	clock: u64,
	status: string,
	snap: Snap,
	known: [3]rp.Digest,
}

count, ran: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

number :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

decode_input :: proc(r: q.Record) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(r, input_names[:]) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.at = q.expect_string(q.field_value(r, "at")) or_return
	v.limit = number(r, "limit") or_return
	v.rev = number(r, "rev") or_return
	v.claim = number(r, "claim") or_return
	v.content = number(r, "content") or_return
	v.tree = number(r, "tree") or_return
	v.proof = number(r, "proof") or_return
	v.fs = number(r, "fs") or_return
	v.ord = number(r, "ord") or_return
	known := false
	for op in known_ops {
		if op == v.op {known = true}
	}
	if !known || (v.at != "now" && v.at != "deadline" && v.at != "cancel") || v.limit > 12 || v.rev > 4096 ||
	   v.claim > 64 || v.content > 16 || v.tree > 7 || v.proof > 7 || v.fs > 2 || v.ord > 1 {
		return {}, bad("input outside model")
	}
	return v, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"inp", "st", "status"}) or_return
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
	return e, nil
}

digest :: proc(id: u64) -> (d: [32]u8) {
	d[0] = u8(id)
	return
}

// Order one reverses the two tuples and repeats one of them.
finding_set :: proc(id, order: u64) -> (set: []u8, sum: rp.Digest, ok: bool) {
	defects := [3]string{"", "D1", "D2"}
	first := rp.Finding{rule = "R1", location = "src/a.odin", severity = .High, defect = "D0"}
	second := rp.Finding{rule = "R2", location = "src/b.odin", severity = .Low, defect = defects[id]}
	plain := [2]rp.Finding{first, second}
	again := [3]rp.Finding{second, first, second}
	list := plain[:] if order == 0 else again[:]
	bytes, value, err := rp.canonical_set(list)
	return bytes, value, err == .None
}

put_blob :: proc(s: ^State, data: []u8) -> rs.Ref {
	ref := st.review_payload_ref(data)
	stored := make([]u8, len(data))
	copy(stored, data)
	append(&s.blobs, Blob{ref, stored})
	return ref
}

read_blob :: proc(ctx: rawptr, key: rs.Key, ref: rs.Ref, dst: []u8) -> (int, st.Reason) {
	s := (^State)(ctx)
	for blob in s.blobs {
		if blob.ref != ref {continue}
		if len(dst) < len(blob.data) {return 0, .Bad_Result}
		return copy(dst, blob.data), .None
	}
	return 0, .Missing_Result
}

acquire_owner :: proc(s: ^State) -> bool {
	info: posix.stat_t
	if posix.fstat(s.root, &info) != .OK {return false}
	s.owner = {}
	status: st.Status
	s.token, status = st.acquire(&s.owner, i32(s.root), u64(u32(info.st_dev)), u64(info.st_ino))
	return status.reason == .None
}

previous_id :: proc(s: ^State) -> u64 {
	if !s.head.conv.has_previous {return 0}
	for id in 1..=2 {
		if s.head.conv.previous == s.known[id] {return u64(id)}
	}
	// A digest this model never names.
	return 99
}

observe :: proc(s: ^State) -> bool {
	w := s.head
	if w.active_n < 0 || w.active_n > 1 {return false}
	o: Snap
	o[.limit] = u64(w.header.base.limit)
	o[.used] = u64(w.scheduler.used)
	o[.rev] = w.revision
	o[.claim] = w.conv.claim
	o[.content] = w.gate.revision
	o[.pending] = u64(w.gate.pending)
	o[.verified] = 1 if w.gate.verified else 0
	o[.approved] = 1 if w.gate.approved else 0
	o[.accepted] = 1 if w.gate.accepted else 0
	o[.visits] = u64(w.conv.visits)
	o[.streak] = u64(w.conv.streak)
	o[.prev] = previous_id(s)
	o[.stop] = u64(w.stop)
	o[.cause] = u64(w.terminal.cause)
	if w.active_n == 1 {
		o[.live] = 1 if w.active[0].phase == .Reserved else 2
		o[.lclaim] = w.active_claim
	}
	o[.tree] = u64(w.tree[0])
	o[.published] = 1 if w.terminal.sink.size > 0 else 0
	s.snap = o
	return true
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" || a.limit < 3 || (count > 0 && ran == 0) {return false}
	for f in Field {
		if fmt.tprintf("%v", f) != field_names[int(f)] {return false}
	}
	count += 1
	ran = 0
	plan, code := fr.plan_compile(transmute([]u8)string(PLAN), context.allocator)
	if code != .None {return false}
	s.plan = plan
	s.head, s.spare, s.probe = new(rs.Review_Workspace), new(rs.Review_Workspace), new(rs.Review_Workspace)
	s.header = {
		base = {identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = u32(a.limit), deadline_ms = DEADLINE},
		steps = {1, 2, 3, 4}, contract = {0 = 3},
		max_visits = rp.MAX_VISITS, max_equal = rp.MAX_EQUAL, device = 5, inode = 6,
	}
	for id in 1..=2 {
		set, sum, ok := finding_set(u64(id), 0)
		if !ok {return false}
		delete(set)
		s.known[id] = sum
	}
	s.path = {'.', 'r', 'a', 'v', 'e', 'n', '/', 's', 'k', 'r', '-', 'X', 'X', 'X', 'X', 'X', 'X', 0}
	if posix.mkdtemp(&s.path[0]) == nil {return false}
	s.root = posix.open(cstring(&s.path[0]), {.DIRECTORY})
	if s.root < 0 || !acquire_owner(s) {return false}
	result, stamp := st.review_create(&s.owner, s.token, s.header, s.plan, s.head)
	if result.status.reason != .None {return false}
	s.stamp = stamp
	s.status = "Created"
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

adopt :: proc(s: ^State, stamp: st.Stamp) {
	s.head, s.spare = s.spare, s.head
	s.stamp = stamp
}

// Drop the owner, take it again and run the production open, claim and recover.
reopen :: proc(s: ^State) -> string {
	_ = st.close(&s.owner, s.token)
	if !acquire_owner(s) {return "acquire failed"}
	head, stamp, opened := st.review_open(&s.owner, s.token, s.header, s.plan, read_blob, s, s.head, s.spare)
	if opened.reason != .None {return fmt.tprintf("open %v", opened.reason)}
	if head != s.head {s.head, s.spare = s.spare, s.head}
	s.stamp = stamp
	if s.head.terminal.cause != .None {return "Frozen"}
	s.clock += 1
	claimed, after_claim := st.review_claim(&s.owner, s.token, s.stamp, s.head, s.plan, {now_ms = s.clock}, s.spare)
	if claimed.status.reason != .None {return fmt.tprintf("claim %v", claimed.status.reason)}
	adopt(s, after_claim)
	s.clock += 1
	recovered, after := st.review_recover(&s.owner, s.token, s.stamp, s.head, s.plan, {now_ms = s.clock}, s.spare)
	if recovered.status.reason != .None {return fmt.tprintf("recover %v", recovered.status.reason)}
	if recovered.outcome == .Committed {adopt(s, after)}
	return "Prepared"
}

live_key :: proc(s: ^State) -> rs.Key {
	if s.head.active_n != 1 {return {}}
	return s.head.active[0].key
}

// Build the public command and store the payloads that a success names.
command :: proc(s: ^State, a: Action) -> (c: rs.Review_Command, ok: bool) {
	switch a.op {
	case "reserve": c.op = .Reserve
	case "dispatch": c.op, c.key, c.claim = .Dispatch, live_key(s), a.claim
	case "invalidate":
		c.op = .Invalidate
		c.evidence.tree = digest(a.tree)
	case "skip":
		c.op, c.claim, c.content = .Skip, a.claim, a.content
		c.evidence = {tree = digest(a.tree), proof = digest(a.proof)}
	case "verify", "pass", "reject", "repair", "accept":
		c.op, c.key, c.claim, c.content = .Complete, live_key(s), a.claim, a.content
		c.outcome = .Success
		e := rs.Review_Evidence{input = digest(1), tree = digest(a.tree)}
		if a.op != "repair" {e.proof = digest(a.tree)}
		switch a.op {
		case "verify", "pass": c.verdict = .Passed
		case "reject":
			c.verdict = .Rejected
			set, sum, built := finding_set(a.fs, a.ord)
			if !built {return {}, false}
			e.findings = sum
			e.findings_ref = put_blob(s, set)
			delete(set)
		case "repair": c.verdict = .Repaired
		case "accept": c.verdict = .Accepted
		}
		c.evidence = e
		payload := st.encode_review_payload(s.head.gate.pending, c.verdict, c.key, c.claim, c.content, e)
		c.output = put_blob(s, payload[:])
	case: return {}, false
	}
	return c, true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if s.head == nil || a.op == "init" {return false}
	ran += 1
	if a.op == "reopen" {
		s.status = reopen(s)
		return observe(s)
	}
	cmd, built := command(s, a)
	if !built {return false}
	s.clock += 1
	sample := rs.Sample{now_ms = DEADLINE if a.at == "deadline" else s.clock, cancel = a.at == "cancel"}
	proposed := rs.review_prepare(s.head, s.plan, s.header.base.identity, a.rev, sample, cmd, s.probe)
	s.status = status_name(proposed.status)
	if proposed.status == .Prepared {
		result, stamp := st.review_append(&s.owner, s.token, s.stamp, s.head, s.plan, sample, cmd, read_blob, s, s.spare)
		if result.status.reason != .None {
			s.status = fmt.tprintf("append %v", result.status.reason)
		} else {
			adopt(s, stamp)
		}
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
	if s.owner.live {_ = st.close(&s.owner, s.token)}
	if s.root > 0 {
		posix.unlinkat(s.root, "0000000000000007/journal", {})
		posix.unlinkat(s.root, "0000000000000007/pending", {})
		posix.unlinkat(s.root, "0000000000000007", {.REMOVEDIR})
		posix.unlinkat(s.root, "owner.lock", {})
		posix.close(s.root)
		posix.rmdir(cstring(&s.path[0]))
	}
	for blob in s.blobs {delete(blob.data)}
	delete(s.blobs)
	if s.plan != nil {fr.plan_release(&s.plan)}
	if s.head != nil {free(s.head)}
	if s.spare != nil {free(s.spare)}
	if s.probe != nil {free(s.probe)}
}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name = "review-skip", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if count == 0 || ran == 0 {os.exit(1)}
}
