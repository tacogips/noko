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
	launch, started, joined: bool,
	reservation_epoch: u64,
	session: rc.Session,
}

Replay :: struct {
	plan: wp.Plan,
	source: [2048]u8,
	input_now: u64,
	spaces, rebuilt: [2]rs.Workspace,
	head, scratch: ^rs.Workspace,
	engine_scratch, usage_scratch: rc.Engine,
	budget: rp.Watch_Budget,
	keys: [4]rs.Key,
	lines: [3]Line,
	slots: [2]^Line,
	old_a: ^Line,
	seen: [64]Selected_Row,
	staged: rs.Record,
	staged_rev: u64,
	count: int,
	owner, launches, receipt, reopens: u64,
	pending: u32,
	due, previous_now: u64,
	step_end, next_tick, delay: u64,
	clipped: bool,
	effect: rc.Effect_Kind,
	status, reason: string,
}

Selected_Row :: struct {
	record: rs.Record,
	view: wp.Trace_Row,
	payload: []u8, // Replay uses immutable fixture literals.
}

identity :: proc() -> rs.Identity {
	return {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}
}

configure :: proc(r: ^Replay, clipped: bool) -> bool {
	r.clipped = clipped
	source, ok := wp.plan_source(r.source[:], 3, 2, false)
	if !ok || !wp.open_normal_plan(&r.plan, source, context.allocator) {return false}
	header := rs.Header{identity = identity(), limit = 6, deadline_ms = 20_000,
	                    monitored = true, stall_ms = POLICY.stall_ms, watch = .Normal}
	r.head, r.scratch = &r.spaces[0], &r.spaces[1]
	r.budget = {limit = header.limit, replacement_cap = POLICY.max_replacements}
		return rs.create(r.head, r.plan.plan, header)
}

refused :: proc(r: ^Replay, why: string) -> bool {
	r.status, r.reason = "Refused", why
	return true
}

select_record :: proc(r: ^Replay, sample: rs.Sample, cmd: rs.Command, charge := rp.Watch_Debit.None) -> bool {
	debit := charge
	d := rs.prepare(r.head, r.plan.plan, identity(), r.head.revision, sample, cmd, r.scratch)
	if d.status == .Idle || d.status == .Frozen {return true}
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
	view := wp.Trace_Row{
		kind = fmt.tprintf("%v", last.event.op), sample = last.now_ms, key = {item = -1}, cost = "none",
	}
	key := last.event.key
	if last.event.op == .Reserve || last.event.op == .Recover {
		if last.issued_count > 0 {key = last.issued[0]}
		if last.event.op == .Reserve {view.issued_count = last.issued_count}
	}
	view.key = model_key(r, key)
	if last.event.op == .Dispatch {view.epoch = last.revision - 1}
	r.seen[r.count] = {last, view, cmd.payload}
	r.staged = {}
	r.count += 1
	r.head, r.scratch = r.scratch, r.head
	r.status = "Applied"
	return true
}

model_key :: proc(r: ^Replay, key: rs.Key) -> wp.Key {
	if key == {} {return {item = -1}}
	item := int(key.ticket.item) if key.ticket.wave != 0 else -1
	generation: u32
	for &selected in r.seen[:r.count] {
		for issued in selected.record.issued[:selected.record.issued_count] {
			if issued.ticket != key.ticket {continue}
			generation += 1
			if issued == key {return {key.ticket.serial, item, generation}}
		}
	}
	// The current row has not been inserted yet.
	return {key.ticket.serial, item, generation + 1}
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

// Attach observations only after the scheduler selects the same event.
observe_engine :: proc(r: ^Replay, l: ^Line, input: rc.Watch_Replay_Input, result: rc.Result, usage: rc.Request) {
	row := &r.seen[r.count - 1].view
	row.epoch = l.dispatch - 1
	row.engine_id = result.revision
	switch input.request.op {
	case .Start: row.kind = "Start"
	case .Heartbeat: row.kind = "Heartbeat"
	case .Nudge_Result: row.kind = "Nudge_Result"
	case .Tick:
		row.kind = "Nudge" if result.effect.kind == .Send_Nudge else "Stop_Attempt"
	case .Progress, .Claim, .Complete, .Stop_Confirmed, .Usage, .None, .Retry:
	}
	switch input.request.op {
	case .Heartbeat, .Progress, .Complete, .Nudge_Result, .Stop_Confirmed:
		row.route = input.route
	case .Tick:
		if result.effect.kind == .Send_Nudge {row.route = input.route}
	case .None, .Start, .Claim, .Retry, .Usage:
	}
	if row.route != 0 && input.session.state == .Live_Conversational {row.session = 1}
	if input.request.op == .Stop_Confirmed {
		row.teardown = input.teardown.joined && input.teardown.exited && input.teardown.retired &&
		               input.teardown.effects == .None_Outstanding
		row.cost = "unknown"
	}
	if usage != {} {
		row.usage_id = usage.id
		row.cost = "reported" if usage.cost.present else "absent"
		row.units = usage.cost.units
	}
}

record_engine :: proc(r: ^Replay, l: ^Line, input: rc.Watch_Replay_Input,
                      result: rc.Result, cmd: rs.Command, charge: rp.Watch_Debit,
                      cost: rc.Cost = {}, settle: bool = false) -> bool {
	usage: rc.Watch_Replay_Input
	if settle {
		usage = input
		usage.request = {id = result.revision + 1, op = .Usage, key = l.key, cost = cost}
		wire, encoded := rc.encode_watch_input(usage)
		if !encoded {return false}
		decoded, decoded_ok := rc.decode_watch_input(wire[:])
		if !decoded_ok || decoded != usage {return false}
		accounting := rc.replay_watch_input(&r.engine_scratch, &r.usage_scratch, r.head, decoded)
		if accounting.status != .Applied || !accounting.committed {return false}
	}
	if !select_record(r, input.sample, cmd, charge) || r.status != "Applied" {return false}
	if r.seen[r.count - 1].record.event != cmd.event {return false}
	l.engine = r.usage_scratch if settle else r.engine_scratch
	if input.request.op == .Claim {
		entry, found := active(r, l.key)
		if !found {return false}
		l.dispatch = entry.dispatch_revision
		l.launch = result.effect.kind == .Launch
		l.right = {key = l.key, owner_token = l.owner, dispatch_revision = l.dispatch,
		           slot_generation = l.dispatch, present = l.launch}
	}
	observe_engine(r, l, input, result, usage.request)
	r.status, r.reason = fmt.tprintf("%v", result.status), fmt.tprintf("%v", result.reason)
	// Claim is a proposal. Only consume_start observes a launch.
	if result.effect.kind != .Launch {r.effect = result.effect.kind}
	return true
}

wake :: proc(r: ^Replay, at, delay, cadence: u64) {
	r.delay = delay
	r.next_tick = at + min(cadence, max(u64) - at)
}

clock_stop :: proc(r: ^Replay, sample: rs.Sample, lost: bool) -> (stopped, ok: bool) {
	priority := rs.decide_priority(r.head.header, r.head.last_ms, rs.active_view(r.head), sample, lost, false)
	if priority.priority == .Proceed {return false, true}
	use := sample
	cmd := rs.Command{event = {op = .Poll}}
	if lost {
		use.now_ms = r.head.last_ms
		cmd.event = {op = .Stop, reason = .Clock_Lost}
	}
	return true, select_record(r, use, cmd)
}

worker :: proc(r: ^Replay, l: ^Line, a: wp.Action, sample: rs.Sample) -> bool {
	parent := attempt(l)
	req := rc.Request{id = l.engine.revision + 1, key = l.key, seq = parent.last_seq + 1}
	event := rs.Event{op = .Watch_Meta, key = l.key}
	input := rc.Watch_Replay_Input{sample = sample, route = 1, session = l.session}
	cmd: rs.Command
	cost: rc.Cost
	settle := false
	switch a.op {
	case "Dispatch":
		if a.grant != r.owner {
			r.input_now = r.previous_now
			return refused(r, "Grant")
		}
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
		input.session = {}
		cmd.payload = transmute([]u8)string("result")
		cost, settle = {present = true, units = u64(l.key.ticket.item)}, true
		if a.outcome == "Timeout" {
			mapped := rp.map_job({
				valid = true, reason = .Timed_Out, cleanup = .Succeeded if a.cleanup_ok else .Failed,
				turn_ran = true, turn_completed = a.terminal_receipt, tools_ran = a.tools_ran,
			})
			if mapped.outcome != .Timeout || mapped.effects != .None_Outstanding {return false}
			req.outcome, event.outcome, cost, cmd.payload = mapped.outcome, .Timeout, {}, nil
		}
	case "Stop_Confirmed":
		return confirm_stop(r, l, a)
	case "Tick":
		stopped, ok := clock_stop(r, sample, a.lost)
		if stopped || !ok {return ok}
		if parent.phase != .Started || r.pending != 0 || sample.now_ms < r.next_tick ||
		   sample.now_ms >= r.step_end {return true}
		req = {id = req.id, op = .Tick}
		if l.session.state == .Live_Conversational {req.auth = auth(r, req, l.key, parent.input_rev)}
	case:
		return false
	}
	input.request, cmd.event = req, event
	result, ok := scalar(r, l, input)
	if !ok {return false}
	if !result.committed {
		r.status, r.reason = fmt.tprintf("%v", result.status), fmt.tprintf("%v", result.reason)
		if req.op == .Tick && result.status == .Idle {
			wake(r, sample.now_ms, result.delay_ms, POLICY.check_ms)
		}
		return true
	}
	if a.outcome == "Stage" {
		decision := rs.prepare(r.head, r.plan.plan, identity(), r.head.revision, sample, cmd, r.scratch)
		if decision.status != .Prepared || result.effect.kind != .Send_Nudge {return false}
		r.staged, r.staged_rev = decision.record, decision.record.revision - 1
		r.status = "Staged"
		return true
	}
	debit := rp.Watch_Debit.Nudge if result.effect.kind == .Send_Nudge else rp.Watch_Debit.None
	if !record_engine(r, l, input, result, cmd, debit, cost, settle) {return false}
	if req.op == .Start {
		l.started = true
		if a.slot == 0 {
			r.step_end = min(r.head.header.deadline_ms, parent.claim_ms + 8000) if r.clipped else r.head.header.deadline_ms
			wake(r, sample.now_ms, POLICY.check_ms, POLICY.check_ms)
		}
	} else if req.op == .Heartbeat {
		l.session = input.session
		wake(r, sample.now_ms, result.delay_ms, result.delay_ms)
	} else if req.op == .Progress {
		l.collected = l.producer
		wake(r, sample.now_ms, result.delay_ms, result.delay_ms)
	} else if req.op == .Tick {
		delay := min(POLICY.check_ms, result.delay_ms)
		wake(r, sample.now_ms, delay, max(u64(1), delay))
		if debit == .Nudge {
			r.pending = result.effect.ordinal
			r.due = min(sample.now_ms + POLICY.grace_ms, r.step_end)
		}
	} else if req.op == .Complete && a.outcome == "Timeout" {
		l.joined = true
	}
	return true
}

// This covers the recovery engine's typed teardown boundary. Physical
// job identity and replacement expiry arbitration belong to the host tests.
confirm_stop :: proc(r: ^Replay, l: ^Line, a: wp.Action) -> bool {
	if a.selected_at != a.at || a.outcome != "none" {return false}
	teardown := rc.Teardown{key = l.key, exited = true, joined = true, retired = true, effects = .None_Outstanding}
	switch a.missing {
	case "none":
	case "exit": teardown.exited = false
	case "join": teardown.joined = false
	case "retire": teardown.retired = false
	case "effects": teardown.effects = .Unknown
	case: return false
	}
	input := rc.Watch_Replay_Input{
		sample = {now_ms = a.at}, route = 1, teardown = teardown,
		request = {id = l.engine.revision + 1, key = l.key, op = .Stop_Confirmed},
	}
	result, ok := scalar(r, l, input)
	if !ok || !result.committed {return false}
	command := rs.Command{event = {op = .Watch_Meta, key = l.key}}
	charge := rp.Watch_Debit.None
	if result.status == .Applied {
		summary := rc.inspect(&r.engine_scratch)
		facts := rp.Stop_Facts{
			stop_confirmed = true, effects_safe = teardown.effects == .None_Outstanding,
			next_eligible = summary.next == .Rerun || summary.next == .Handover,
			old_attempt = r.engine_scratch.attempt_n, attempt_bound = rc.MAX_ATTEMPTS,
			allowance_used = r.engine_scratch.allowance_used, max_replacements = POLICY.max_replacements,
			root_used = r.budget.issued + r.budget.nudges + r.budget.replacements, root_limit = r.budget.limit,
		}
		if rp.replacement_allowed(facts) != .None {return false}
		charge = .Rerun if summary.next == .Rerun else .Handover
		command.event.op = .Replace_Reserve
	}
	if !record_engine(r, l, input, result, command, charge, settle = result.status == .Applied) {return false}
	if command.op == .Replace_Reserve {
		old := l.key
		replacement := r.seen[r.count - 1].record.issued[0]
		if replacement.ticket != old.ticket || replacement.attempt <= old.attempt {return false}
		l.key, l.generation = replacement, l.generation + 1
		l.dispatch, l.producer, l.collected, l.reservation_epoch = 0, 0, 0, 0
		l.launch, l.started, l.joined, l.right, l.session = false, false, false, {}, {}
	}
	return true
}

Prefix_Reader :: struct {
	rows: []Selected_Row,
	index: int,
}

read_prefix :: proc(ctx: rawptr) -> (rs.Record, []u8, rs.Read_Status) {
	reader := (^Prefix_Reader)(ctx)
	if reader.index == len(reader.rows) {return {}, nil, .End}
	row := &reader.rows[reader.index]
	reader.index += 1
	return row.record, row.payload, .Next
}

verify_prefix :: proc(r: ^Replay) -> bool {
	reader := Prefix_Reader{rows = r.seen[:r.count]}
	head, ok := rs.rebuild(&r.rebuilt[0], &r.rebuilt[1], r.plan.plan, r.head.header,
	                       identity(), r.head.revision, read_prefix, &reader)
	return ok && head != nil && head^ == r.head^
}

ingress :: proc(r: ^Replay, l: ^Line, a: wp.Action) -> bool {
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
	if verdict == .Progress {
		if req.key != l.key || req.op != .Progress || req.seq != attempt(l).last_seq + 1 {return false}
		l.producer = msg.evidence.seq
	} else if req != {} {return false}
	r.status = fmt.tprintf("%v", verdict)
	return true
}

apply :: proc(r: ^Replay, a: wp.Action) -> bool {
	if a.op == "Stutter" {return true}
	r.status, r.reason, r.effect = "Idle", "None", .None
	r.previous_now, r.input_now = r.input_now, a.at
	if a.op == "configure" {return configure(r, a.clipped)}
	if r.head == nil {return false}
	sample := rs.Sample{now_ms = a.at, cancel = a.cancelled}
	if a.op == "Reserve" {
		if !select_record(r, sample, {event = {op = .Reserve}}) {return false}
		if a.slot >= 0 && r.status == "Applied" && r.head.terminal.cause == .None {
			key := r.seen[r.count - 1].record.issued[0]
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
			if !verify_prefix(r) {return false}
			r.staged = {}
			if r.head.terminal.cause == .None {
				stopped, ok := clock_stop(r, sample, a.lost)
				if !ok || (!stopped && !select_record(r, sample, {event = {op = .Recover}})) {return false}
			}
			r.reopens += 1
			r.status = "Reopened"
			return true
		}
		return false
	}
	l := r.slots[a.slot]
	if l == nil {return false}
	if a.op != "Output" && !(a.op == "Heartbeat" && a.outcome != "session_open") &&
	   a.key != model_key(r, l.key) {return false}
	switch a.op {
	case "Publish":
		if !a.cancelled {return false}
		stopped, ok := clock_stop(r, sample, a.lost)
		return stopped && ok
	case "Map_Job":
		return map_job(r, a)
	case "Recover":
		if !select_record(r, sample, {event = {op = .Recover}}) {return false}
		key := r.keys[l.key.ticket.serial - 1]
		if key.ticket != l.key.ticket || key.attempt <= l.key.attempt {return false}
		r.owner += 1
		r.reopens += 1
		l.reservation_epoch = r.head.revision
		l.key, l.owner, l.generation = key, r.owner, l.generation + 1
		return true
	case "Consume_Dispatch":
		entry, found := active(r, l.key)
		published := a.outcome == "receipt" || a.outcome == "late"
		consumed := rh.consume_start(&l.right, {
			live_key = l.key, has_live = found && entry.phase == .Dispatched,
			dispatch_revision = entry.dispatch_revision, owner_ok = published && a.owner == r.owner && l.dispatch == r.head.revision,
			has_authority = a.grant == r.owner && l.launch, remaining_ok = true, clock_ok = true,
		})
		if !consumed {return refused(r, "Spent" if l.right.spent else "Receipt")}
		r.launches += 1
		r.receipt, r.effect = l.dispatch - 1, .Launch
		r.status = "Applied"
		return true
	case "Output": return ingress(r, l, a)
	case "Heartbeat":
		return worker(r, l, a, sample) if a.outcome == "session_open" else ingress(r, l, a)
	case "Dispatch", "Start", "Complete", "Progress", "Tick", "Stop_Confirmed":
		ok := worker(r, l, a, sample)
		if ok && a.op == "Complete" && a.outcome != "Timeout" && r.status == "Applied" {
			if a.slot == 0 {r.old_a = l}
			r.slots[a.slot] = nil
		}
		return ok
	}
	return false
}

map_job :: proc(r: ^Replay, a: wp.Action) -> bool {
	reason: fr.Reason_Class
	switch a.outcome {
	case "Completed": reason = .Completed
	case "Cancelled": reason = .Cancelled
	case "Timed_Out": reason = .Timed_Out
	case "Provider_Refused": reason = .Provider_Refused
	case "Failed": reason = .Failed
	case "Other": reason = .Other
	case: return false
	}
	mapped := rp.map_job({
		valid = true, reason = reason, cleanup = .Succeeded if a.cleanup_ok else .Failed,
		turn_ran = true, turn_completed = a.terminal_receipt, tools_ran = a.tools_ran,
	})
	r.status, r.reason = fmt.tprintf("%v", mapped.outcome), fmt.tprintf("%v", mapped.effects)
	return true
}

check_value :: proc(path: string, step: int, op, field: string, expected, actual: $T) -> bool {
	if expected == actual {return true}
	fmt.eprintf("%s step %d %s %s expected %v got %v\n", path, step, op, field, expected, actual)
	return false
}

check_field :: proc(path: string, step: int, op: string, state: q.Record, field: string, actual: $T) -> bool {
	raw := q.field_value(state, field)
	when T == string {
		expected, err := q.expect_string(raw)
	} else when T == bool {
		expected, err := q.expect_bool(raw)
	} else {
		expected, err := q.expect_int(raw, T)
	}
	return err == nil && check_value(path, step, op, field, expected, actual)
}

check_outstanding :: proc(r: ^Replay, state: q.Record, path: string, step: int, op: string) -> bool {
	keys, err := q.expect_set(q.field_value(state, "outstanding"))
	if err != nil {return false}
	count := r.head.terminal.uncertain_count if r.head != nil else 0
	if !check_value(path, step, op, "outstanding count", len(keys), int(count)) {return false}
	matched: [fr.MAX_CONCURRENCY]bool
	for raw in keys {
		expected, decode := wp.decode_key(raw)
		if decode != nil {return false}
		found := false
		for i in 0 ..< count {
			if !matched[i] && model_key(r, r.head.terminal.uncertain[i]) == expected {
				matched[i], found = true, true
				break
			}
		}
		if !found {
			fmt.eprintf("%s step %d %s outstanding key %v missing from terminal receipts\n", path, step, op, expected)
			return false
		}
	}
	return true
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

	term := rs.Cause.None
	frozen_rev: u64
	if r.head != nil {
		if r.head.revision != head.rev + 1 || r.head.scheduler.used != head.issued {return false}
		term = r.head.terminal.cause
		if term != .None {frozen_rev = r.head.terminal.revision - 1}
	}
	remaining_run, _ := fr.remaining_ms(0, r.input_now, 20_000)
	remaining_step, _ := fr.remaining_ms(0, r.input_now, r.step_end)
	if !check_field(path, step, op, state, "term", fmt.tprintf("%v", term)) ||
	   !check_field(path, step, op, state, "effect", fmt.tprintf("%v", r.effect)) ||
	   !check_field(path, step, op, state, "receipt", r.receipt) ||
	   !check_field(path, step, op, state, "owner", r.owner) ||
	   !check_field(path, step, op, state, "reopens", r.reopens) ||
	   !check_field(path, step, op, state, "now", r.input_now) ||
	   !check_field(path, step, op, state, "remainingRun", remaining_run) ||
	   !check_field(path, step, op, state, "remainingStep", remaining_step) ||
	   !check_field(path, step, op, state, "frozenRev", frozen_rev) ||
	   !check_field(path, step, op, state, "nextTick", r.next_tick) ||
	   !check_field(path, step, op, state, "delay", r.delay) ||
	   !check_field(path, step, op, state, "pending", u64(r.pending)) ||
	   !check_field(path, step, op, state, "due", r.due) ||
	   !check_field(path, step, op, state, "stagedRev", r.staged_rev) ||
	   !check_field(path, step, op, state, "provisional", "candidate" if r.staged != {} else "none") {return false}
	if !check_outstanding(r, state, path, step, op) {return false}
	ordinal: u32
	claimed_at: u64
	nudge := "None"
	if l := r.slots[0]; l != nil && l.engine.attempt_n != 0 {
		last := l.engine.attempt_n - 1
		ordinal = l.engine.attempts[last].nudges
		if ordinal != 0 {
			selected := l.engine.nudges[last][ordinal - 1]
			claimed_at, nudge = selected.claim_ms, fmt.tprintf("%v", selected.state)
		}
	}
	if !check_field(path, step, op, state, "ordinal", ordinal) ||
	   !check_field(path, step, op, state, "claim", claimed_at) ||
	   !check_field(path, step, op, state, "nudge", nudge) {return false}
	units: u64
	for &line in r.lines {
		totals := rc.inspect(&line.engine).totals
		if totals.overflow || totals.units > max(u64) - units {return false}
		units += totals.units
	}
	if !check_field(path, step, op, state, "units", units) {return false}
	for raw, i in head.rows {
		record, err := q.expect_record(raw)
		model, decoded := wp.decode_row(record)
		if err != nil || decoded != nil {return false}
		native := r.seen[i]
		if !check_value(path, step, op, fmt.tprintf("row[%d]", i), model, native.view) {return false}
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
		slot_phase, right := "empty", "none"
		session := rc.Session_State.Absent
		owner, epoch, claim, token, seq: u64
		fenced, joined: bool
		if l != nil {
			slot_phase = "reserved"
			owner, claim, joined = l.owner, a.claim_ms, l.joined
			session = l.session.state
			if l.reservation_epoch != 0 {epoch = l.reservation_epoch - 1}
			if l.dispatch != 0 {epoch = l.dispatch - 1}
			if l.right.spent {
				token, right = l.dispatch - 1, "spent"
			}
			seq = l.engine.revision - 2 if l.engine.revision >= 2 else 0
			for receipt in l.engine.receipts[:l.engine.receipt_n] {
				if receipt.intent.op == .Stop_Confirmed && receipt.status == .Denied {seq -= 1}
			}
			if a.key != l.key {
				claim, a = 0, {}
			}
			#partial switch a.phase {
			case .Claimed: slot_phase = "dispatched"
			case .Started, .Closed: slot_phase = "started"
			case .Fenced, .Stopping:
				slot_phase = "stopping"
				fenced = true
			}
		}
		if !check_field(path, step, op, rec, "phase", slot_phase) ||
		   !check_field(path, step, op, rec, "owner", owner) ||
		   !check_field(path, step, op, rec, "epoch", epoch) ||
		   !check_field(path, step, op, rec, "claim", claim) ||
		   !check_field(path, step, op, rec, "token", token) ||
		   !check_field(path, step, op, rec, "binding", token) ||
		   !check_field(path, step, op, rec, "right", right) ||
		   !check_field(path, step, op, rec, "start", a.start_ms) ||
		   !check_field(path, step, op, rec, "engineSeq", seq - 2 if joined else seq) ||
		   !check_field(path, step, op, rec, "session", fmt.tprintf("%v", session)) ||
		   !check_field(path, step, op, rec, "fenced", fenced) ||
		   !check_field(path, step, op, rec, "joined", joined) ||
		   !check_value(path, step, op, "slot.key", key, actual_key) ||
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
			r.owner, r.step_end, r.clipped = 1, 20_000, true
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
