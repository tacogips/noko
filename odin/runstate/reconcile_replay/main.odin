package main

// Replays reconcile.qnt traces through the exported runstate decisions only.
// It owns no transition logic. Every observable is read back from the
// production workspace, the production pending list and the production
// decision record after each step, including init.

import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import fc "../../flowcore"
import rs ".."

PLAN :: `{"format":"noko-local-v1","id":"runstate","entryStepId":"seed",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"child","kind":"agent"},{"id":"join","kind":"pass"}],
"steps":[{"id":"seed","nodeId":"seed"},{"id":"work","nodeId":"child"},{"id":"sink","nodeId":"join"}],
"transitions":[{"fromStepId":"seed","target":{"kind":"fanout","targetStepId":"work",
"joinStepId":"sink","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`

Action :: struct {
	op: string,
	id, budget, rev, slot, attempt, now: u64,
	cancel: bool,
	owner, evrev, evid, evdig: u64,
}

Host :: struct {owner, epoch, paused: u64, seen: [4]u64}

Snapshot :: struct {
	id, budget, rev, clock, high, used, terminal, decisive, joins: u64,
	phase, attempt, dispatched, drev, progress, closed, result, lost, grants, pending: [4]u64,
	proj: u64,
	host: Host,
}

Expected :: struct {cur, prev: Snapshot, status: string}

State :: struct {
	plan: ^fc.Plan,
	current, scratch: ^rs.Workspace,
	prev, cur: Snapshot,
	status, fault: string,
	keys: [4]rs.Key,
	ids: [4]rs.Operation_Id,
	grants: [4]u64,
	digest: [32]u8,
}

count, steps: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

number :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

four :: proc(r: q.Record, name: string) -> (v: [4]u64, err: q.Decode_Error) {
	list := q.expect_list(q.field_value(r, name)) or_return
	if len(list) != 4 {return {}, bad("expected four tickets")}
	for x, i in list {v[i] = q.expect_int(x, u64) or_return}
	return v, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "prev", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "id", "budget", "rev", "slot", "attempt", "now", "cancel",
	                           "owner", "evrev", "evid", "evdig"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.id = number(r, "id") or_return
	v.budget = number(r, "budget") or_return
	v.rev = number(r, "rev") or_return
	v.slot = number(r, "slot") or_return
	v.attempt = number(r, "attempt") or_return
	v.now = number(r, "now") or_return
	v.cancel = q.expect_bool(q.field_value(r, "cancel")) or_return
	v.owner = number(r, "owner") or_return
	v.evrev = number(r, "evrev") or_return
	v.evid = number(r, "evid") or_return
	v.evdig = number(r, "evdig") or_return
	if v.id < 1 || v.id > 2 || v.budget < 2 || v.budget > 4 || v.slot > 3 ||
	   v.rev > rs.MAX_REVISION || v.attempt > 2*rs.MAX_REVISION || v.now > 45 ||
	   v.owner < 1 || v.owner > 2 || v.evrev > rs.MAX_REVISION+1 || v.evid > 2 || v.evdig > 1 {
		return {}, bad("input outside model")
	}
	return v, nil
}

host :: proc(row: q.Record) -> (h: Host, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "host")) or_return
	q.require_exact_fields(r, {"owner", "epoch", "paused", "seen"}) or_return
	h.owner = number(r, "owner") or_return
	h.epoch = number(r, "epoch") or_return
	h.paused = number(r, "paused") or_return
	h.seen = four(r, "seen") or_return
	if h.owner < 1 || h.owner > 2 || h.paused > 1 {return {}, bad("host outside model")}
	return h, nil
}

snapshot :: proc(row: q.Record, name: string) -> (s: Snapshot, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, name)) or_return
	q.require_exact_fields(r, {"id","budget","rev","clock","high","used","terminal","decisive","joins",
	                           "phase","attempt","dispatched","drev","progress","closed","result",
	                           "lost","grants","pending","proj","host"}) or_return
	s.id = number(r, "id") or_return
	s.budget = number(r, "budget") or_return
	s.rev = number(r, "rev") or_return
	s.clock = number(r, "clock") or_return
	s.high = number(r, "high") or_return
	s.used = number(r, "used") or_return
	s.terminal = number(r, "terminal") or_return
	s.decisive = number(r, "decisive") or_return
	s.joins = number(r, "joins") or_return
	s.phase = four(r, "phase") or_return
	s.attempt = four(r, "attempt") or_return
	s.dispatched = four(r, "dispatched") or_return
	s.drev = four(r, "drev") or_return
	s.progress = four(r, "progress") or_return
	s.closed = four(r, "closed") or_return
	s.result = four(r, "result") or_return
	s.lost = four(r, "lost") or_return
	s.grants = four(r, "grants") or_return
	s.pending = four(r, "pending") or_return
	s.proj = number(r, "proj") or_return
	s.host = host(r) or_return
	return s, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.cur = snapshot(row, "cur") or_return
	e.prev = snapshot(row, "prev") or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

identity :: proc(id: u64) -> rs.Identity {
	return {run_id = id, definition = {0 = u8(id)}, policy = {0 = 7}}
}

digest_for :: proc(id: u64) -> [32]u8 {
	return {0 = u8(id), 31 = 0xd5}
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" || a.cancel || a.rev != 0 || a.slot != 0 || a.attempt != 0 || a.now != 0 ||
	   a.owner != 1 || a.evrev != 0 || a.evid != 0 || a.evdig != 0 || (count > 0 && steps == 0) {return false}
	count += 1
	steps = 0
	plan, code := fc.plan_compile(transmute([]u8)string(PLAN), context.allocator)
	if code != .None {return false}
	s.plan = plan
	s.current, s.scratch = new(rs.Workspace), new(rs.Workspace)
	h := rs.Header{identity = identity(a.id), limit = u32(a.budget), deadline_ms = 40, stall_ms = 5}
	if !rs.create_v2(s.current, plan, h) {return false}
	s.digest = digest_for(a.id)
	s.status = "Created"
	s.cur = {id = a.id, budget = a.budget, rev = s.current.revision}
	s.prev = {}
	s.fault = ""
	if !observe(s) {return false}
	return s.fault == ""
}

texts := [4]string{"go", "L", "R", `["L","R"]`}

fail_with :: proc(s: ^State, fault: string) {
	if s.fault == "" {s.fault = fault}
}

// Read the production pending list. Identities must be recomputable, distinct
// and stable across takeover. Rows must agree with the open entries.
list_pending :: proc(s: ^State, o: ^Snapshot) {
	w := s.current
	out: [fc.MAX_CONCURRENCY]rs.Pending
	n := rs.pending(w, s.digest, out[:])
	if n > len(out) {fail_with(s, "Bad_Pending"); return}
	last := u32(0)
	for i in 0..<n {
		p := out[i]
		serial := p.key.ticket.serial
		if serial == 0 || serial > 4 || serial <= last || p.id != rs.operation_id(s.digest, p.key) {
			fail_with(s, "Bad_Pending")
			return
		}
		last = serial
		slot := serial-1
		if s.ids[slot] != (rs.Operation_Id{}) && s.ids[slot] != p.id {fail_with(s, "Bad_Identity")}
		for j in 0..<4 {
			if u32(j) != slot && s.ids[j] == p.id {fail_with(s, "Bad_Identity")}
		}
		s.ids[slot] = p.id
		if p.dispatch_revision != o.drev[slot] || p.lost != (o.lost[slot] == 1) {fail_with(s, "Bad_Pending")}
		o.pending[i] = u64(serial)
	}
}

observe :: proc(s: ^State) -> bool {
	w := s.current
	o := Snapshot{
		id = w.header.identity.run_id, budget = u64(w.header.limit), rev = w.revision,
		clock = w.last_ms, high = w.highest_attempt, used = u64(w.scheduler.used),
		terminal = u64(w.terminal.cause), decisive = u64(w.terminal.decisive.ticket.serial),
		joins = u64(w.scheduler.joins), dispatched = s.prev.dispatched, drev = s.prev.drev,
		lost = s.prev.lost, grants = s.grants, proj = u64(rs.project(w)),
	}
	for entry in w.active[:w.active_n] {
		if entry.key.ticket.serial == 0 || entry.key.ticket.serial > 4 {return false}
		i := entry.key.ticket.serial-1
		s.keys[i] = entry.key
		o.attempt[i] = entry.key.attempt
		o.phase[i] = 1 if entry.phase == .Reserved else 2
		o.progress[i] = entry.last_progress_ms
		if entry.phase == .Dispatched {
			o.dispatched[i] = entry.key.attempt
			o.drev[i] = entry.dispatch_revision
		}
		if entry.lost {o.lost[i] = 1}
	}
	uncertain := 0
	for key, i in s.keys {
		r, present := rs.receipt(w, key.ticket)
		if !present {continue}
		o.attempt[i], o.closed[i] = r.attempt, r.revision
		switch r.disposition {
		case .Success:
			o.phase[i] = 3
			ctx: sha2.Context_256
			sha2.init_256(&ctx)
			sha2.update(&ctx, transmute([]u8)texts[i])
			hash: [32]u8
			sha2.final(&ctx, hash[:])
			if hash == r.output.hash && int(r.output.size) == len(texts[i]) {o.result[i] = u64(i+1)}
		case .Failure: o.phase[i] = 4
		case .Unlaunched: o.phase[i] = 5
		case .Uncertain:
			o.phase[i] = 6
			if uncertain >= 2 || w.terminal.uncertain[uncertain] != key {return false}
			uncertain += 1
		case .Absent: return false
		}
	}
	if uncertain != int(w.terminal.uncertain_count) {return false}
	if w.terminal.cause == .Succeeded {
		_, text, ok := rs.terminal_result(w)
		if !ok {return false}
		if text != texts[3] {o.result[3] = 0}
	}
	if w.terminal.decisive.ticket.serial != 0 {
		slot := w.terminal.decisive.ticket.serial-1
		if slot > 3 || w.terminal.decisive.attempt != o.attempt[slot] {fail_with(s, "Bad_Claim")}
	}
	list_pending(s, &o)
	s.cur = o
	return true
}

// A committed record names its closed receipts in ticket order and each one
// is the receipt now visible in the head. A Dispatch commit is the one right.
check_record :: proc(s: ^State, r: rs.Record) {
	last := u32(0)
	for i in 0..<r.closed_count {
		c := r.closed[i]
		if c.ticket.serial <= last {fail_with(s, "Bad_Receipt_Order"); return}
		last = c.ticket.serial
		got, ok := rs.receipt(s.current, c.ticket)
		if !ok || got != c {fail_with(s, "Bad_Receipt_Order"); return}
	}
	if r.event.op == .Dispatch {
		serial := r.event.key.ticket.serial
		if serial == 0 || serial > 4 {fail_with(s, "Bad_Claim"); return}
		s.grants[serial-1] += 1
	}
}

verdict_name :: proc(v: rs.Verdict) -> string {
	switch v {
	case .Accepted: return "Accepted"
	case .Not_Paused_Contract: return "Not_Paused_Contract"
	case .Not_Dispatched: return "Not_Dispatched"
	case .Wrong_Id: return "Wrong_Id"
	case .Wrong_Dispatch_Revision: return "Wrong_Dispatch_Revision"
	case .Multiple_Pending: return "Multiple_Pending"
	case .Frozen: return "Frozen"
	case .Bad_Digest: return "Bad_Digest"
	}
	return "Unknown_Verdict"
}

evidence :: proc(s: ^State, a: Action, key: rs.Key) -> (ev: rs.Evidence) {
	ev.key = key
	ev.key.identity = identity(a.id)
	ev.header_digest = s.digest
	if a.evdig == 1 {ev.header_digest = {}}
	ev.dispatch_revision = a.evrev
	ev.id = rs.operation_id(s.digest, ev.key)
	switch a.evid {
	case 1: ev.id[0] ~= 0xff
	case 2: ev.id = rs.operation_id(s.digest, s.keys[(a.slot+1)%4])
	}
	return
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if s.current == nil || a.budget != s.cur.budget {return false}
	s.prev = s.cur
	s.fault = ""
	key := s.keys[a.slot]
	key.attempt = a.attempt
	sample := rs.Sample{now_ms = a.now, cancel = a.cancel}
	c: rs.Command
	d: rs.Decision
	if a.op == "reconcile" {
		verdict: rs.Verdict
		d, verdict = rs.reconcile_failure(s.current, s.plan, identity(a.id), a.rev, sample, evidence(s, a, key), s.scratch)
		if verdict != .Accepted {
			s.status = verdict_name(verdict)
			steps += 1
			return finish(s)
		}
	} else if a.op == "loss" {
		d = rs.record_loss(s.current, s.plan, identity(a.id), a.rev, sample, key, s.scratch)
	} else {
		switch a.op {
		case "reserve": c.op = .Reserve
		case "dispatch": c.op, c.key = .Dispatch, key
		case "progress": c.op, c.key = .Progress, key
		case "success", "fail":
			c.op, c.key, c.outcome = .Complete, key, .Success
			if a.op == "fail" {c.outcome = .Failed}
			else if a.slot == 1 || a.slot == 2 {c.payload = transmute([]u8)texts[a.slot]}
		case "cancel": c.op, c.reason = .Stop, .Cancel
		case "recover": c.op = .Recover
		case "poll": c.op = .Poll
		case: return false
		}
		d = rs.prepare(s.current, s.plan, identity(a.id), a.rev, sample, c, s.scratch)
	}
	switch d.status {
	case .Invalid: s.status = "Invalid"
	case .Prepared:
		s.current, s.scratch = s.scratch, s.current
		s.status = "Prepared"
		check_record(s, d.record)
	case .Rejected_Identity: s.status = "Rejected_Identity"
	case .Rejected_Revision: s.status = "Rejected_Revision"
	case .Frozen: s.status = "Frozen"
	case .Stale: s.status = "Stale"
	case .Idle: s.status = "Idle"
	}
	steps += 1
	return finish(s)
}

// Observe once and let a read back fault replace the status, so a broken
// production invariant is reported as a semantic mismatch.
finish :: proc(s: ^State) -> bool {
	if !observe(s) {return false}
	if s.fault != "" {s.status = s.fault}
	return true
}

compare_snapshot :: proc(diffs: ^[dynamic]q.Field_Diff, label: string, w, g: Snapshot) -> (ok: bool) {
	ok = true
	ok = q.check_field(diffs, fmt.tprintf("%s.id", label), w.id, g.id) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.budget", label), w.budget, g.budget) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.rev", label), w.rev, g.rev) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.clock", label), w.clock, g.clock) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.high", label), w.high, g.high) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.used", label), w.used, g.used) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.terminal", label), w.terminal, g.terminal) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.decisive", label), w.decisive, g.decisive) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.joins", label), w.joins, g.joins) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.phase", label), w.phase, g.phase) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.attempt", label), w.attempt, g.attempt) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.dispatched", label), w.dispatched, g.dispatched) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.drev", label), w.drev, g.drev) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.progress", label), w.progress, g.progress) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.closed", label), w.closed, g.closed) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.result", label), w.result, g.result) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.lost", label), w.lost, g.lost) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.grants", label), w.grants, g.grants) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.pending", label), w.pending, g.pending) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.proj", label), w.proj, g.proj) && ok
	return
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = compare_snapshot(diffs, "cur", e.cur, s.cur) && ok
	ok = compare_snapshot(diffs, "prev", e.prev, s.prev) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^State) {
	if s.plan != nil {fc.plan_release(&s.plan)}
	if s.current != nil {free(s.current)}
	if s.scratch != nil {free(s.scratch)}
}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name = "runstate-reconcile", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if count == 0 || steps == 0 {os.exit(1)}
}
