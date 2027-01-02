// Replays traces of odin/workboard/delegation.qnt through the public production
// decision. Inputs come from the trace. Every request is signed with synthetic
// keys and built from the current board, except for the one fence the trace
// marks stale.
package main

import q "../../../vendor/raven/quint-odin"
import wb "../../../odin/workboard"
import "core:crypto/ed25519"
import "core:fmt"
import "core:mem"
import "core:os"

Row :: struct {
	phase:                                 string,
	epoch, attempt, deadline, name, policy: u64,
}
Expected :: struct {
	now:                              u64,
	tasks:                            [3]Row,
	policy_rev, executions, committed: u64,
	active:                           bool,
	status:                           string,
}
Action :: struct {
	op:                      string,
	task, name, bad, step:   u64,
	stop:                    bool,
}

State :: struct {
	s:                     wb.State,
	keys:                  [4]ed25519.Private_Key,
	pubs:                  [4]wb.Key,
	topics:                [2]wb.Topic_ID,
	ids:                   [3]wb.Task_ID,
	now, rev, base:        u64,
	executions, sequence:  u64,
	active, started:       bool,
	status:                string,
	last:                  wb.Request,
	last_sig:              wb.Signature,
}

NAMES := [2]string{"alpha", "beta"}

runs, steps: int

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "task", "name", "bad", "stop", "step"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.task = num(r, "task") or_return
	v.name = num(r, "name") or_return
	v.bad = num(r, "bad") or_return
	v.step = num(r, "step") or_return
	v.stop = q.expect_bool(q.field_value(r, "stop")) or_return
	if v.task > 2 || v.name > 1 || v.bad > 4 {return {}, q.Decode_Fault{.Type_Mismatch, "input outside model", 0}}
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, {"now", "tasks", "nextAttempt", "policyRev", "active", "executions", "committed", "status", "inp"}) or_return
	e.now = num(row, "now") or_return
	e.policy_rev = num(row, "policyRev") or_return
	e.executions = num(row, "executions") or_return
	e.committed = num(row, "committed") or_return
	e.active = q.expect_bool(q.field_value(row, "active")) or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	list := q.expect_list(q.field_value(row, "tasks")) or_return
	if len(list) != 3 {return {}, q.Decode_Fault{.Type_Mismatch, "expected three tasks", 0}}
	for x, i in list {
		r := q.expect_record(x) or_return
		t := &e.tasks[i]
		t.phase = q.expect_string(q.field_value(r, "phase")) or_return
		t.epoch = num(r, "epoch") or_return
		t.attempt = num(r, "attempt") or_return
		t.deadline = num(r, "deadline") or_return
		t.name = num(r, "name") or_return
		t.policy = num(r, "policy") or_return
	}
	return e, nil
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" {return false}
	wb.state_release(&s.s)
	s^ = {}
	runs += 1
	s.s = wb.state_init(context.allocator)
	s.s.handover.device, s.s.handover.inode = 11, 12
	s.topics[0], _ = wb.topic_make("topic:a")
	s.topics[1], _ = wb.topic_make("topic:b")
	for i in 0 ..< 4 {
		seed: [32]u8
		seed[0] = u8(i + 1)
		if !ed25519.private_key_set_bytes(&s.keys[i], seed[:]) {return false}
		pub: ed25519.Public_Key
		ed25519.public_key_set_priv(&pub, &s.keys[i])
		ed25519.public_key_bytes(&pub, s.pubs[i][:])
	}
	for i in 0 ..< 3 {
		topic := s.topics[i == 2 ? 1 : 0]
		r := wb.apply(&s.s, s.s.version, wb.Create{topic = topic, kind = .Task, title = "t"})
		if r.reason != .None {return false}
		s.ids[i] = r.task
		if wb.apply(&s.s, s.s.version, wb.Set_Status{id = r.task, status = .Todo, expected_revision = 0}).reason != .None {return false}
	}
	s.now, s.rev, s.base, s.active, s.started, s.status = 100, 1, s.s.version, true, true, "None"
	return true
}

role_of :: proc(route: wb.Route) -> int {
	#partial switch route {
	case .Renew, .Run, .Handover, .Release, .Retry: return 1
	case .Accept, .Reject: return 2
	}
	return 0
}

route_of :: proc(op: string) -> (wb.Route, bool) {
	switch op {
	case "delegate": return .Delegate, true
	case "renew": return .Renew, true
	case "run": return .Run, true
	case "handover": return .Handover, true
	case "release": return .Release, true
	case "resume": return .Resume, true
	case "retry": return .Retry, true
	case "answer": return .Answer, true
	case "cancel": return .Cancel, true
	case "accept": return .Accept, true
	case "reject": return .Reject, true
	}
	return .None, false
}

build :: proc(s: ^State, a: Action, route: wb.Route) -> (req: wb.Request) {
	id := s.ids[a.task]
	t := &s.s.tasks[wb.find_task(&s.s, id)]
	req.action = wb.route_action(route)
	req.topic, req.task = t.topic, id
	req.actor = s.pubs[role_of(route)]
	req.device, req.inode = 11, 12
	req.version, req.revision = s.s.version, t.revision
	req.content = wb.task_content(t)
	if s.s.handover.bound {req.nonce = s.s.handover.nonce} else {req.nonce[0] = 7}
	if route == .Delegate || route == .Run {req.payload = transmute([]u8)string("ready")}
	if route == .Handover {req.payload = transmute([]u8)string("continue?")}
	if route == .Answer {req.payload = transmute([]u8)string("yes")}
	d := &req.delegation
	d.present, d.route = true, route
	s.sequence += 1
	d.id[0], d.id[1] = u8(s.sequence), u8(s.sequence >> 8)
	d.bot, d.topic_device, d.topic_inode, d.policy = 42, 21, 22, s.rev
	d.edit_version = t.edit_version
	d.owner = s.pubs[0]
	name := a.name
	i := wb.managed_index(&s.s.handover, id)
	if i >= 0 {
		m := s.s.handover.tasks[i]
		req.generation, req.attempt, req.prev = m.generation, m.attempt, m.head
		req.worker, req.reviewer = m.worker, m.reviewer
		d.name, d.epoch, d.prior_deadline, d.snapshot = m.name, m.epoch, m.deadline, m.snapshot
		d.question_id = m.question_id
		if route == .Accept || route == .Reject {req.ref = m.delivery}
		if route == .Retry {req.ref_seq = m.finding}
	} else {
		req.worker, req.reviewer = s.pubs[1], s.pubs[2]
		d.name, _ = wb.name_make(NAMES[name])
		pre, _ := wb.predecessors(&s.s, id)
		d.snapshot = wb.snapshot_digest(req.payload, pre)
	}
	if route == .Delegate {d.name, _ = wb.name_make(NAMES[name])}
	if route == .Run {req.ref = wb.sha256(req.payload)}
	if route == .Reject {req.finding = "redo"}
	if route == .Handover {d.question_id, d.choices = 1, {.Continue, .Stop}}
	if route == .Answer {d.choice = a.stop ? .Stop : .Continue}
	lease := route == .Delegate || route == .Resume || route == .Retry || route == .Renew || (route == .Answer && !a.stop)
	if lease {d.deadline = s.now + 10}
	// A stale fence needs an existing lease. The model ignores it otherwise.
	if i >= 0 {
		switch a.bad {
		case 1: d.name, _ = wb.name_make("gamma")
		case 2: d.epoch += 1
		case 3: d.snapshot[0] ~= 1
		case 4: d.owner = s.pubs[3]
		}
	}
	return
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if !s.started {return false}
	steps += 1
	s.status = "None"
	switch a.op {
	case "tick": s.now += a.step;return true
	case "toggle": s.active = !s.active;return true
	case "bump": s.rev += 1;return true
	}
	facts := wb.Policy_Facts{device = 21, inode = 22, bot = 42, revision = s.rev, active = s.active}
	req: wb.Request
	sig: wb.Signature
	route: wb.Route
	if a.op == "repeat" {
		req, sig = s.last, s.last_sig
		route = req.delegation.route
	} else {
		ok: bool
		route, ok = route_of(a.op)
		if !ok {return false}
		req = build(s, a, route)
		canon := wb.request_canonical(&req, context.temp_allocator)
		ed25519.sign(&s.keys[role_of(route)], canon, sig[:])
	}
	r := wb.delegation_apply(&s.s, req.version, req, sig, s.now, facts)
	if r.replayed {
		s.status = "Replayed"
	} else {
		s.status = fmt.aprintf("%v", r.reason, allocator = context.temp_allocator)
	}
	if r.reason == .None && r.changed {
		s.last, s.last_sig = req, sig
		if route == .Run {s.executions += 1}
	}
	return true
}

phase_name :: proc(p: wb.Phase) -> string {
	switch p {
	case .Active: return "active"
	case .Pending: return "pending"
	case .Returned: return "returned"
	case .Accepted: return "accepted"
	case .Suspended: return "suspended"
	case .Interrupted: return "interrupted"
	case .Cancelled: return "cancelled"
	}
	return "?"
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "now", e.now, s.now) && ok
	ok = q.check_field(diffs, "policyRev", e.policy_rev, s.rev) && ok
	ok = q.check_field(diffs, "active", e.active, s.active) && ok
	ok = q.check_field(diffs, "executions", e.executions, s.executions) && ok
	ok = q.check_field(diffs, "committed", e.committed, s.s.version - s.base) && ok
	for want, i in e.tasks {
		got := Row{phase = "none"}
		delivery := false
		if k := wb.managed_index(&s.s.handover, s.ids[i]); k >= 0 {
			m := s.s.handover.tasks[k]
			name := m.name
			index: u64 = wb.name_string(&name) == NAMES[1] ? 1 : 0
			got = Row{phase_name(m.phase), m.epoch, m.attempt, m.deadline, index, m.policy}
			delivery = m.delivery != (wb.Digest{})
		}
		ok = q.check_field(diffs, fmt.tprintf("task%d", i), want, got) && ok
		evidence := want.phase == "pending" || want.phase == "accepted" || want.phase == "returned"
		ok = q.check_field(diffs, fmt.tprintf("task%d.evidence", i), evidence, delivery) && ok
	}
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^State) {
	wb.state_release(&s.s)
	s^ = {}
}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name = "delegation", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if runs == 0 || steps == 0 {os.exit(1)}
}
