// Replays Quint traces of odin/workboard/tree.qnt through the production
// planner, board domain and read view. Expected values come only from the
// trace. Each action is built as a typed workplan request, decided by
// wp.decide with facts from the image, and dispatched to wb.apply or
// wb.handover_apply. Reads go through wv.project. The compared fields are the
// reason, the changed flag, version, statuses, revisions, managed phases,
// prerequisite matrix, link order and identifiers, the blockers of every slot
// and every read output.
package main

import "core:crypto/ed25519"
import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import wb ".."
import wp "../../workplan"
import wv "../../workview"

Model :: struct {
	ver, nl:      u64,
	st, rev, ph:  [5]u64,
	dm:           [16]u64,
	lk, lid:      [dynamic]u64,
}
Read :: struct {
	tn, te, tt, dd, bk, rd: u64,
}
Action :: struct {
	op:                                      string,
	slot, other, tgt, rev, ver, depth: u64,
}
Expected :: struct {
	cur, prev: Model,
	status:    string,
	chg:       bool,
	read:      Read,
	blk:       [4]u64,
}
Actor :: struct {
	priv: ed25519.Private_Key,
	key:  wb.Key,
}
Replay_State :: struct {
	board:                   wb.State,
	ids:                     [6]wb.Task_ID,
	owner, worker, reviewer: Actor,
	cur, prev:               Model,
	status:                  string,
	chg:                     bool,
	read:                    Read,
	blk:                     [4]u64,
	started:                 bool,
}

runs, steps: int

NONCE :: [16]u8{9, 8, 7, 6, 5, 4, 3, 2, 1, 2, 3, 4, 5, 6, 7, 8}
PAYLOAD := []u8{1, 2, 3}

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

list_into :: proc(r: q.Record, field: string, dst: []u64) -> q.Decode_Error {
	xs := q.expect_list(q.field_value(r, field)) or_return
	if len(xs) != len(dst) {return bad("wrong list length")}
	for x, i in xs {dst[i] = q.expect_int(x, u64) or_return}
	return nil
}

list_dyn :: proc(r: q.Record, field: string, a: mem.Allocator) -> (out: [dynamic]u64, err: q.Decode_Error) {
	xs, lerr := q.expect_list(q.field_value(r, field))
	if lerr != nil {return out, lerr}
	out = make([dynamic]u64, 0, len(xs), a)
	for x in xs {
		v, verr := q.expect_int(x, u64)
		if verr != nil {return out, verr}
		append(&out, v)
	}
	return out, nil
}

VARS := []string{"cur", "prev", "inp", "status", "chg", "rd", "blk"}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, VARS) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "slot", "other", "tgt", "rev", "ver", "depth"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.slot = num(r, "slot") or_return
	v.other = num(r, "other") or_return
	v.tgt = num(r, "tgt") or_return
	v.rev = num(r, "rev") or_return
	v.ver = num(r, "ver") or_return
	v.depth = num(r, "depth") or_return
	if v.slot > 6 || v.other > 6 || v.tgt > 10 || v.depth > 4 {return {}, bad("input outside model")}
	return v, nil
}

decode_model :: proc(row: q.Record, name: string, a: mem.Allocator) -> (m: Model, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, name)) or_return
	q.require_exact_fields(r, {"ver", "st", "rev", "ph", "dm", "lk", "lid", "nl"}) or_return
	m.ver = num(r, "ver") or_return
	m.nl = num(r, "nl") or_return
	list_into(r, "st", m.st[:]) or_return
	list_into(r, "rev", m.rev[:]) or_return
	list_into(r, "ph", m.ph[:]) or_return
	list_into(r, "dm", m.dm[:]) or_return
	m.lk = list_dyn(r, "lk", a) or_return
	m.lid = list_dyn(r, "lid", a) or_return
	return m, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.cur = decode_model(row, "cur", a) or_return
	e.prev = decode_model(row, "prev", a) or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	e.chg = q.expect_bool(q.field_value(row, "chg")) or_return
	r := q.expect_record(q.field_value(row, "rd")) or_return
	q.require_exact_fields(r, {"tn", "te", "tt", "dd", "bk", "rd"}) or_return
	e.read.tn = num(r, "tn") or_return
	e.read.te = num(r, "te") or_return
	e.read.tt = num(r, "tt") or_return
	e.read.dd = num(r, "dd") or_return
	e.read.bk = num(r, "bk") or_return
	e.read.rd = num(r, "rd") or_return
	list_into(row, "blk", e.blk[:]) or_return
	return e, nil
}

topic :: proc(text: string) -> wb.Topic_ID {
	t, _ := wb.topic_make(text)
	return t
}

actor_make :: proc(seed: u8) -> Actor {
	a: Actor
	raw: [32]u8
	for i in 0 ..< 32 {raw[i] = seed + u8(i)}
	_ = ed25519.private_key_set_bytes(&a.priv, raw[:])
	pub: ed25519.Public_Key
	ed25519.public_key_set_priv(&pub, &a.priv)
	ed25519.public_key_bytes(&pub, a.key[:])
	return a
}

// Real identifier of a model slot. Slot 6 and any other value name an absent task.
slot_id :: proc(s: ^Replay_State, slot: u64) -> wb.Task_ID {
	if slot >= 1 && slot <= 5 {return s.ids[slot]}
	return 99
}

slot_of :: proc(s: ^Replay_State, id: wb.Task_ID) -> u64 {
	for slot in 1 ..= 5 {
		if s.ids[slot] == id && id != 0 {return u64(slot)}
	}
	return 99
}

reason_name :: proc(r: wb.Reason) -> string {
	if r == .None {return "Ok"}
	return fmt.tprintf("%v", r)
}

cleanup :: proc(s: ^Replay_State) {
	delete(s.cur.lk)
	delete(s.cur.lid)
	delete(s.prev.lk)
	delete(s.prev.lid)
	if s.started {wb.state_release(&s.board)}
	s^ = {}
}

make_one :: proc(st: ^Replay_State, slot: int, tp: wb.Topic_ID, parent: wb.Task_ID) -> bool {
	r := wb.apply(&st.board, st.board.version, wb.Create{tp, .Task, "item", parent})
	st.ids[slot] = r.task
	return r.reason == .None
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init" {return false}
	runs += 1
	cleanup(s)
	s.board = wb.state_init()
	s.started = true
	ta, tb := topic("topic:alpha"), topic("topic:beta")
	// A diamond below slot 1: 1 over 2 and 3, and slot 4 under both.
	if !make_one(s, 1, ta, 0) || !make_one(s, 2, ta, s.ids[1]) || !make_one(s, 3, ta, s.ids[1]) || !make_one(s, 4, ta, s.ids[2]) {return false}
	if wb.apply(&s.board, s.board.version, wb.Locate{s.ids[4], s.ids[3]}).reason != .None {return false}
	if !make_one(s, 5, tb, 0) {return false}
	s.board.handover.device, s.board.handover.inode = 7, 9
	s.owner, s.worker, s.reviewer = actor_make(1), actor_make(40), actor_make(80)
	s.status = "Ok"
	if !observe(s) {return false}
	s.prev, s.cur = s.cur, s.prev
	return observe(s)
}

signed_action :: proc(op: string) -> (wb.Action, wp.Operation) {
	switch op {
	case "assign": return .Assign, .Assign
	case "deliver": return .Deliver, .Deliver
	case "accept": return .Accept, .Accept
	case "reopen": return .Reopen, .Reopen
	}
	return .None, .Register
}

// Typed request, operation and capability for one input row.
build :: proc(s: ^Replay_State, a: Action) -> (req: wp.Request, cap: wp.Capability, ok: bool) {
	ta := topic("topic:alpha")
	id, other := slot_id(s, a.slot), slot_id(s, a.other)
	op: wp.Operation
	switch a.op {
	case "status": req, op = wp.Status_Req{ta, id, wb.Status(a.tgt), a.rev}, .Status
	case "unblock": req, op = wp.Unblock_Req{ta, id, a.rev}, .Unblock
	case "depend": req, op = wp.Depend_Req{ta, id, other}, .Depend
	case "undepend": req, op = wp.Undepend_Req{ta, id, other}, .Undepend
	case "link": req, op = wp.Link_Req{ta, id, other}, .Link
	case "unlink": req, op = wp.Unlink_Req{ta, id, other}, .Unlink
	case "tree": return wp.Tree_Req{ta, id, int(a.depth)}, wp.Capability{store = true}, true
	case "deps": return wp.Dependencies_Req{ta, id}, wp.Capability{store = true}, true
	case "assign", "deliver", "accept", "reopen":
		action, sop := signed_action(a.op)
		op = sop
		who := &s.owner
		if action == .Deliver {who = &s.worker}
		if action == .Accept {who = &s.reviewer}
		sreq := wb.Request {
			action  = action,
			topic   = ta,
			task    = id,
			actor   = who.key,
			nonce   = NONCE,
			device  = 7,
			inode   = 9,
			version = s.board.version,
		}
		if ti := wb.find_task(&s.board, id); ti >= 0 {
			sreq.revision = s.board.tasks[ti].revision
			sreq.content = wb.task_content(&s.board.tasks[ti])
		}
		if mi := wb.managed_index(&s.board.handover, id); mi >= 0 {
			m := s.board.handover.tasks[mi]
			sreq.generation, sreq.attempt, sreq.prev = m.generation, m.attempt, m.head
			if action == .Accept {sreq.ref = m.delivery}
		}
		if action == .Assign || action == .Reopen {sreq.worker, sreq.reviewer = s.worker.key, s.reviewer.key}
		if action == .Deliver {sreq.payload = PAYLOAD}
		canon := wb.request_canonical(&sreq)
		defer delete(canon)
		sig: wb.Signature
		ed25519.sign(&who.priv, canon, sig[:])
		req = wp.Handover_Req{sreq, sig}
	case: return {}, {}, false
	}
	cap = wp.Capability{store = true, profile = .Local, target = .Local, write = true, op_grant = .Named, op = op, topic = ta, has_expected = true, expected = a.ver}
	return req, cap, true
}

mask_of :: proc(s: ^Replay_State, ids: []wb.Task_ID) -> u64 {
	m: u64
	for id in ids {
		if slot := slot_of(s, id); slot >= 1 && slot <= 4 {m |= 1 << (slot - 1)}
	}
	return m
}

run_read :: proc(s: ^Replay_State, q_: wp.Query) {
	vq := wv.Query{topic = topic("topic:alpha"), task = q_.task}
	#partial switch q_.op {
	case .Tree: vq.kind, vq.depth = .Tree, q_.depth
	case .Dependencies: vq.kind = .Dependencies
	case:
		s.status = "Denied_Operation"
		return
	}
	view := wv.project(&s.board, vq, context.allocator)
	defer wv.view_release(&view)
	switch view.status {
	case .Ok:
		s.status = "Ok"
		if vq.kind == .Tree {
			s.read.tn, s.read.te = u64(len(view.tree.nodes)), u64(len(view.tree.edges))
			s.read.tt = view.tree.truncated ? 1 : 0
		} else {
			s.read.dd = mask_of(s, view.deps.direct)
			s.read.bk = mask_of(s, view.deps.blockers)
			s.read.rd = view.deps.ready ? 1 : 0
		}
	case .Missing_Task: s.status = "Missing_Task"
	case .Scope_Mismatch: s.status = "Scope_Mismatch"
	case .Missing_Topic: s.status = "Missing_Topic"
	case .No_Anchor: s.status = "No_Anchor"
	case .Failed: s.status = reason_name(view.reason)
	}
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	// Reuse the older observation's buffers while retaining the last step.
	s.prev, s.cur = s.cur, s.prev
	s.chg, s.read = false, {}
	req, cap, ok := build(s, a)
	if !ok {return false}
	switch d in wp.decide(req, cap, wp.facts_of(&s.board, req)) {
	case wp.Reject:
		s.status = d.why == .Stale_Store ? "Stale_Version" : fmt.tprintf("%v", d.why)
		if d.why == .Stale_Store {
			// The domain repeats the version check on its own.
			if probe, pok := wb.state_clone(&s.board); pok {
				pr := wb.apply(&probe, a.ver, wb.Remove_Link{topic("topic:alpha"), slot_id(s, a.slot), slot_id(s, a.other)})
				wb.state_release(&probe)
				if pr.reason != .Stale_Version {s.status = fmt.tprintf("Domain_%v", pr.reason)}
			}
		}
	case wp.Query: run_read(s, d)
	case wp.Dispatch:
		r := wb.apply(&s.board, d.expected, d.command)
		s.status, s.chg = reason_name(r.reason), r.reason == .None && r.changed
	case wp.Signed_Dispatch:
		r := wb.handover_apply(&s.board, d.expected, d.req, d.sig)
		s.status, s.chg = reason_name(r.reason), r.reason == .None && r.changed
	}
	steps += 1
	return observe(s)
}

observe :: proc(s: ^Replay_State) -> bool {
	m := &s.cur
	clear(&m.lk)
	clear(&m.lid)
	m^ = {lk = m.lk, lid = m.lid}
	m.ver, m.nl = s.board.version, s.board.next_link
	for slot in 1 ..= 5 {
		id := s.ids[slot]
		ti := wb.find_task(&s.board, id)
		if ti < 0 {continue}
		t := &s.board.tasks[ti]
		m.st[slot - 1], m.rev[slot - 1] = u64(t.status), t.revision
		if mi := wb.managed_index(&s.board.handover, id); mi >= 0 {
			m.ph[slot - 1] = phase_code(s.board.handover.tasks[mi].phase)
		}
	}
	for d in s.board.deps {
		x, y := slot_of(s, d.task), slot_of(s, d.required)
		if x >= 1 && x <= 4 && y >= 1 && y <= 4 {m.dm[(x - 1) * 4 + (y - 1)] = 1}
	}
	for l in s.board.links {
		if _, err := append(&m.lk, slot_of(s, l.from) * 10 + slot_of(s, l.to)); err != nil {return false}
		if _, err := append(&m.lid, u64(l.id)); err != nil {return false}
	}
	for slot in 1 ..= 4 {
		list, why := wb.blockers(&s.board, s.ids[slot], context.temp_allocator)
		s.blk[slot - 1] = why == .None ? mask_of(s, list) : 1 << 20
	}
	return true
}

cmp_model :: proc(diffs: ^[dynamic]q.Field_Diff, label: string, want, got: Model) -> bool {
	ok := q.check_field(diffs, fmt.tprintf("%s.ver", label), want.ver, got.ver)
	ok = q.check_field(diffs, fmt.tprintf("%s.nl", label), want.nl, got.nl) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.st", label), want.st, got.st) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.rev", label), want.rev, got.rev) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.ph", label), want.ph, got.ph) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.dm", label), want.dm, got.dm) && ok
	ok = q.check_list(diffs, fmt.tprintf("%s.lk", label), want.lk[:], got.lk[:]) && ok
	ok = q.check_list(diffs, fmt.tprintf("%s.lid", label), want.lid[:], got.lid[:]) && ok
	return ok
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "chg", e.chg, s.chg) && ok
	ok = cmp_model(diffs, "cur", e.cur, s.cur) && ok
	ok = cmp_model(diffs, "prev", e.prev, s.prev) && ok
	ok = q.check_field(diffs, "blk", e.blk, s.blk) && ok
	ok = q.check_field(diffs, "read.tn", e.read.tn, s.read.tn) && ok
	ok = q.check_field(diffs, "read.te", e.read.te, s.read.te) && ok
	ok = q.check_field(diffs, "read.tt", e.read.tt, s.read.tt) && ok
	ok = q.check_field(diffs, "read.dd", e.read.dd, s.read.dd) && ok
	ok = q.check_field(diffs, "read.bk", e.read.bk, s.read.bk) && ok
	ok = q.check_field(diffs, "read.rd", e.read.rd, s.read.rd) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

phase_code :: proc(phase: wb.Phase) -> u64 {
	switch phase {
	case .Active: return 1
	case .Pending: return 2
	case .Accepted: return 3
	case .Returned: return 4
	case .Suspended: return 5
	case .Interrupted: return 6
	case .Cancelled: return 7
	}
	unreachable()
}

main :: proc() {
	phases := [?]wb.Phase{.Active, .Pending, .Accepted, .Returned, .Suspended, .Interrupted, .Cancelled}
	for phase, i in phases {
		if phase_code(phase) != u64(i + 1) {os.exit(1)}
	}
	driver := q.Driver(Replay_State, Expected, Action){
		name = "worktree", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if runs == 0 {os.exit(1)}
	if steps == 0 {
		prefix := os.get_env("NOKO_TEST_REPLAY_PREFIX", context.temp_allocator) == "1"
		if !prefix || len(os.args) != 2 || runs != 1 {os.exit(1)}
	}
}
