package main

import "core:fmt"
import "core:os"
import fr "../../../odin/flowrun"
import rc "../../../odin/recovery"
import rh "../../../odin/runhost"
import rp "../../../odin/runprogress"
import rs "../../../odin/runstate"
import q "../../../vendor/raven/quint-odin"
import wp "../witness"

POLICY :: rc.Policy{
	enabled = true, check_ms = 1000, stall_ms = 2000, grace_ms = 2000,
	max_nudges = 1, max_replacements = 1, final_limit = fr.MAX_TEXT_BYTES,
}

Line :: struct {
	engine: rc.Engine,
	key: rs.Key,
	generation: u32,
	owner, dispatch, producer, collected: u64,
	right: rh.Right,
	launch, started: bool,
	session: rc.Session,
}

Replay :: struct {
	plan: wp.Plan,
	spaces: [2]rs.Workspace,
	head, scratch: ^rs.Workspace,
	engine_scratch: rc.Engine,
	budget: rp.Watch_Budget,
	keys: [4]rs.Key,
	lines: [3]Line,
	slots: [2]^Line,
	old_a: ^Line,
	seen: [64]rs.Record,
	count: int,
	owner, launches: u64,
	status, reason: string,
}

identity :: proc() -> rs.Identity {
	return {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}
}

configure :: proc(r: ^Replay) -> bool {
	doc: [2048]u8
	source, ok := wp.plan_source(doc[:], 3, 2, false)
	if !ok || !wp.open_normal_plan(&r.plan, source, context.allocator) {return false}
	header := rs.Header{identity = identity(), limit = 6, deadline_ms = 20_000,
	                    monitored = true, stall_ms = POLICY.stall_ms, watch = .Normal}
	r.head, r.scratch = &r.spaces[0], &r.spaces[1]
	r.budget = {limit = header.limit, replacement_cap = POLICY.max_replacements}
	r.owner = 1
	return rs.create(r.head, r.plan.plan, header)
}

status_text :: proc(verdict: rc.Status) -> string {
	return fmt.tprintf("%v", verdict)
}

refused :: proc(r: ^Replay, why: string) -> bool {
	r.status, r.reason = "Refused", why
	return true
}

select_record :: proc(r: ^Replay, sample: rs.Sample, cmd: rs.Command, charge := rp.Watch_Debit.None) -> bool {
	debit := charge
	d := rs.prepare(r.head, r.plan.plan, identity(), r.head.revision, sample, cmd, r.scratch)
	if d.status == .Idle {return true}
	if d.status != .Prepared || r.count >= len(r.seen) {return false}
	last := d.record
	count := u32(1)
	if last.event.op == .Reserve && last.issued_count != 0 {
		debit, count = .Issue, last.issued_count
	}
	if debit != .None {
		budget, granted := rp.watch_debit(r.budget, debit, count)
		if granted != .Applied {return refused(r, fmt.tprintf("%v", granted))}
		r.budget = budget
	}
	for i in 0 ..< last.issued_count {
		key := last.issued[i]
		serial := key.ticket.serial
		if serial == 0 || serial > len(r.keys) {return false}
		r.keys[serial - 1] = key
	}
	r.seen[r.count] = last
	r.count += 1
	r.head, r.scratch = r.scratch, r.head
	r.status = "Applied"
	return true
}

active :: proc(r: ^Replay, key: rs.Key) -> (rs.Active, bool) {
	for entry in rs.active_view(r.head) {
		if entry.key == key {return entry, true}
	}
	return {}, false
}

auth :: proc(r: ^Replay, req: rc.Request, key: rs.Key, input_rev: u64) -> rc.Auth {
	// The public recovery seam accepts opaque references. Use distinct
	// fixture references per engine request, scoped to the selected head.
	return {request = req.id, key = key, input_rev = input_rev, route = 1, revision = r.head.revision,
	        grant_ref = 2 * req.id, charge_ref = 2 * req.id + 1, units = 1, limit = r.head.header.limit}
}

attempt :: proc(line: ^Line) -> rc.Attempt {
	if line.engine.attempt_n == 0 {return {}}
	return line.engine.attempts[line.engine.attempt_n - 1]
}

scalar :: proc(r: ^Replay, l: ^Line, input: rc.Watch_Replay_Input) -> (rc.Result, bool) {
	wire, encoded := rc.encode_watch_input(input)
	if !encoded {return {}, false}
	decoded, valid := rc.decode_watch_input(wire[:])
	if !valid || decoded != input {return {}, false}
	result := rc.replay_watch_input(&l.engine, &r.engine_scratch, r.head, decoded)
	return result, true
}

worker :: proc(r: ^Replay, l: ^Line, a: wp.Action, sample: rs.Sample) -> bool {
	parent := attempt(l)
	req := rc.Request{id = l.engine.revision + 1, key = l.key, seq = parent.last_seq + 1}
	event := rs.Event{op = .Watch_Meta, key = l.key}
	input := rc.Watch_Replay_Input{sample = sample, route = 1, session = l.session}
	cmd: rs.Command
	switch a.op {
	case "Dispatch":
		if a.grant != r.owner {return refused(r, "Grant")}
		_, text, found := rs.reservation_input(r.head, r.plan.plan, l.key)
		if !found {return false}
		req.seq, req.op, req.input_rev, req.final_bytes = 0, .Claim, 1, u64(len(text))
		req.auth = auth(r, req, l.key, req.input_rev)
		event.op = .Dispatch
	case "Start":
		if !l.right.spent {return false}
		req.op = .Start
	case "Heartbeat":
		req.op = .Heartbeat
		input.session = {state = .Live_Conversational, bound = l.dispatch}
	case "Progress":
		if l.producer <= l.collected || l.producer != a.seq {return false}
		input.producer_first, input.producer_count = l.collected + 1, l.producer - l.collected
		req.op, req.progress = .Progress, .Output
		event.op = .Progress
	case "Complete":
		req.op, req.outcome = .Complete, .Success
		event.op, event.outcome = .Complete, .Success
		cmd.payload = transmute([]u8)string("result")
	case "Tick":
		req = {id = req.id, op = .Tick}
		if l.session.state == .Live_Conversational {req.auth = auth(r, req, l.key, parent.input_rev)}
	case:
		return false
	}
	input.request, cmd.event = req, event
	result, ok := scalar(r, l, input)
	if !ok {return false}
	if !result.committed {
		r.status, r.reason = status_text(result.status), fmt.tprintf("%v", result.reason)
		return true
	}
	debit := rp.Watch_Debit.Nudge if result.effect.kind == .Send_Nudge else rp.Watch_Debit.None
	if !select_record(r, sample, cmd, debit) || r.status != "Applied" {return false}
	l.engine = r.engine_scratch
	if req.op == .Claim {
		entry, found := active(r, l.key)
		if !found {return false}
		l.dispatch = entry.dispatch_revision
		l.launch = result.effect.kind == .Launch
		l.right = {key = l.key, owner_token = l.owner, dispatch_revision = l.dispatch,
		           slot_generation = l.dispatch, present = l.launch}
	} else if req.op == .Start {
		l.started = true
	} else if req.op == .Heartbeat {
		l.session = input.session
	} else if req.op == .Progress {
		l.collected = l.producer
	}
	return true
}

ingress :: proc(r: ^Replay, l: ^Line, a: wp.Action, sample: rs.Sample) -> bool {
	if a.epoch == max(u64) || a.token == max(u64) || a.binding == max(u64) {return false}
	key: rs.Key
	if a.key.serial == l.key.ticket.serial && a.key.item == int(l.key.ticket.item) &&
	   a.key.attempt == l.generation {
		key = l.key
	} else if old := r.old_a; old != nil && a.key.serial == old.key.ticket.serial &&
	          a.key.item == int(old.key.ticket.item) && a.key.attempt == old.generation {
		key = old.key
	}
	stamp := rp.Watch_Ingress_Stamp{l.owner, l.dispatch, l.dispatch}
	packet_stamp := rp.Watch_Ingress_Stamp{
		owner = a.owner,
		job_token = a.token + 1 if a.token != 0 else 0,
		dispatch_revision = a.epoch + 1 if a.epoch != 0 else 0,
	}
	generation := a.binding + 1 if a.binding != 0 else 0
	bound := rp.Watch_Bound{
		bound = {live = true, dispatched = l.dispatch != 0, started = l.started, generation = l.dispatch,
		         key = l.key, last_seq = l.producer},
		stamp = stamp, spent_start = l.right.spent,
	}
	kind := rp.Kind.Heartbeat if a.op == "Heartbeat" else rp.Kind.Output
	msg := rp.Watch_Ingress{packet_stamp, {kind, generation, key, a.seq, 1}}
	req, verdict := rp.watch_admit(bound, msg, l.engine.revision + 1, attempt(l).last_seq + 1)
	if verdict == .Liveness {
		if !worker(r, l, a, sample) {return false}
		l.producer, l.collected = msg.evidence.seq, msg.evidence.seq
	} else if verdict == .Progress {
		if req.key != l.key || req.op != .Progress || req.seq != attempt(l).last_seq + 1 {return false}
		l.producer = msg.evidence.seq
	} else if req != {} {return false}
	r.status = fmt.tprintf("%v", verdict)
	return true
}

apply :: proc(r: ^Replay, a: wp.Action) -> bool {
	if a.op == "Stutter" {return true}
	r.status, r.reason = "Idle", "None"
	if a.op == "configure" {return configure(r)}
	if r.head == nil {return false}
	sample := rs.Sample{now_ms = a.at, cancel = a.cancelled}
	if a.op == "Reserve" {
		if !select_record(r, sample, {event = {op = .Reserve}}) {return false}
		if a.slot >= 0 && r.status == "Applied" && r.head.terminal.cause == .None {
			key := r.seen[r.count - 1].issued[0]
			if key.ticket.item >= len(r.lines) {return false}
			l := &r.lines[key.ticket.item]
			l.key, l.generation, l.owner = key, 1, r.owner
			if rc.init(&l.engine, r.head.header, POLICY, key, r.head.revision, sample.now_ms) != .Ok {return false}
			r.slots[a.slot] = l
		}
		return true
	}
	if a.slot < 0 {
		switch a.op {
		case "Dispatch": return select_record(r, sample, {event = {op = .Dispatch, key = r.keys[0]}})
		case "Complete": return select_record(r, sample, {event = {op = .Complete, key = r.keys[0], outcome = .Success}})
		case "Reopen":
			cmd := rs.Command{event = {op = .Recover}}
			if a.lost {cmd.event = {op = .Stop, reason = .Clock_Lost}}
			if r.head.terminal.cause == .None && !select_record(r, sample, cmd) {return false}
			r.status = "Reopened"
			return true
		}
		return false
	}
	l := r.slots[a.slot]
	if l == nil {return false}
	switch a.op {
	case "Recover":
		if !select_record(r, sample, {event = {op = .Recover}}) {return false}
		key := r.keys[l.key.ticket.serial - 1]
		if key.ticket != l.key.ticket || key.attempt <= l.key.attempt {return false}
		r.owner += 1
		l.key, l.owner, l.generation = key, r.owner, l.generation + 1
		return true
	case "Consume_Dispatch":
		entry, found := active(r, l.key)
		published := a.outcome == "receipt" || a.outcome == "late"
		consumed := rh.consume_start(&l.right, {
			live_key = l.key, has_live = found && entry.phase == .Dispatched,
			dispatch_revision = entry.dispatch_revision, owner_ok = published && a.owner == r.owner,
			has_authority = a.grant == r.owner && l.launch, remaining_ok = true, clock_ok = true,
		})
		if !consumed {return refused(r, "Spent" if l.right.spent else "Receipt")}
		r.launches += 1
		r.status = "Applied"
		return true
	case "Output", "Heartbeat": return ingress(r, l, a, sample)
	case "Dispatch", "Start", "Complete", "Progress", "Tick":
		ok := worker(r, l, a, sample)
		if ok && a.op == "Complete" && r.status == "Applied" {
			if a.slot == 0 {r.old_a = l}
			r.slots[a.slot] = nil
		}
		return ok
	}
	return false
}

check_value :: proc(path: string, step: int, op, field: string, expected, actual: $T) -> bool {
	if expected == actual {return true}
	fmt.eprintf("%s step %d %s %s expected %v got %v\n", path, step, op, field, expected, actual)
	return false
}

check_state :: proc(r: ^Replay, state: q.Record, path: string, step: int, op: string) -> bool {
	head, he := wp.decode_head(state)
	status, se := q.expect_string(q.field_value(state, "status"))
	reason, re := q.expect_string(q.field_value(state, "reason"))
	launches, le := q.expect_int(q.field_value(state, "launchCount"), u64)
	if he != nil || se != nil || re != nil || le != nil {return false}
	if !check_value(path, step, op, "head.rev", head.rev, u64(r.count)) ||
	   !check_value(path, step, op, "head.i", head.issued, r.budget.issued) ||
	   !check_value(path, step, op, "head.n", head.nudges, r.budget.nudges) ||
	   !check_value(path, step, op, "head.r", head.replacements, r.budget.replacements) ||
	   !check_value(path, step, op, "status", status, r.status) ||
	   !check_value(path, step, op, "reason", reason, r.reason) ||
	   !check_value(path, step, op, "launchCount", launches, r.launches) {return false}

	if r.head != nil && (r.head.revision != head.rev + 1 || r.head.scheduler.used != head.issued) {return false}
	for raw, i in head.rows {
		record, err := q.expect_record(raw)
		model, decoded := wp.decode_row(record)
		if err != nil || decoded != nil {return false}
		native := r.seen[i]
		count := native.issued_count if native.event.op == .Reserve else 0
		if !check_value(path, step, op, "row.sample", model.sample, native.now_ms) ||
		   !check_value(path, step, op, "row.issuedCount", model.issued_count, count) {return false}
	}
	slots, slot_err := q.expect_list(q.field_value(state, "slots"))
	if slot_err != nil || len(slots) != len(r.slots) {return false}
	for raw, i in slots {
		rec, err := q.expect_record(raw)
		key, ke := wp.decode_key(q.field_value(rec, "key"))
		producer, pe := q.expect_int(q.field_value(rec, "producer"), u64)
		collected, ce := q.expect_int(q.field_value(rec, "collected"), u64)
		progress, pr := q.expect_int(q.field_value(rec, "progress"), u64)
		heartbeat, hb := q.expect_int(q.field_value(rec, "heartbeat"), u64)
		if err != nil || ke != nil || pe != nil || ce != nil || pr != nil || hb != nil {return false}
		l := r.slots[i]
		actual_key := wp.Key{item = -1}
		a: rc.Attempt
		actual_producer, actual_collected: u64
		if l != nil {
			actual_key = {l.key.ticket.serial, int(l.key.ticket.item), l.generation}
			a = attempt(l)
			actual_producer, actual_collected = l.producer, l.collected
		}
		if !check_value(path, step, op, "slot.key", key, actual_key) ||
		   !check_value(path, step, op, "slot.producer", producer, actual_producer) ||
		   !check_value(path, step, op, "slot.collected", collected, actual_collected) ||
		   !check_value(path, step, op, "slot.progress", progress, a.last_progress_ms) ||
		   !check_value(path, step, op, "slot.heartbeat", heartbeat, a.last_heartbeat_ms) {return false}
	}
	return true
}

replay :: proc(path: string) -> bool {
	defer free_all(context.temp_allocator)
	qtrace: q.Trace
	defer q.destroy_trace(&qtrace)
	err, io := q.read_trace(&qtrace, path, context.allocator)
	if err != nil || io != nil || len(qtrace.states) < 1 {
		fmt.eprintf("%s invalid ITF (%v %v)\n", path, err, io)
		return false
	}
	r, alloc := new(Replay)
	if alloc != nil {return false}
	defer free(r)
	defer wp.close_plan(&r.plan)
	for raw, step in qtrace.states {
		record, e := q.expect_record(raw)
		a, ae := wp.decode_action(record, .Delivery)
		state, se := q.expect_record(q.field_value(record, "s"))
		if e != nil || ae != nil || se != nil {
			fmt.eprintf("%s step %d invalid delivery record (%v %v %v)\n", path, step, e, ae, se)
			return false
		}
		if step == 0 {
			if a.op != "init" {return false}
			r.status, r.reason = "Idle", "None"
		} else if !apply(r, a) {
			fmt.eprintf("%s step %d %s has no applicable native transition\n", path, step, a.op)
			return false
		}
		if !check_state(r, state, path, step, a.op) {return false}
	}
	return true
}

main :: proc() {
	args := os.args[1:]
	if len(args) == 0 {
		fmt.eprintln("usage: watchproof-replay DELIVERY.itf.json ...")
		os.exit(2)
	}
	failed := false
	for path in args {
		if !replay(path) {failed = true}
	}
	if failed {os.exit(1)}
}
