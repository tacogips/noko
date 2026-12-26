package runstate

// Bounded local family: one parent with exactly one explicit child call.
// This file owns the pure checked transitions. It reuses rs.propose for each
// member so the production scheduler, tickets, routes and result references
// stay the only source of ordinary semantics. No storage, clock or process
// effect lives here. The caller serializes use and keeps plans immutable.
//
// Order is the invariant. A Start_Child record needs an earlier committed
// Reserve_Call for the same parent key. A call is published at most once.
// A committed stop freezes both members and no later record is legal.

import fc "../flowcore"

Link_Phase :: enum u8 {None, Reserved, Started, Settled, Consumed}

// Evidence of the single call. Revisions are family revisions.
Link :: struct {
	phase: Link_Phase,
	key: Key,
	child: Identity,
	ordinal: u32,
	reserved, started, settled: u64,
	sink: Ref,
	cause: Cause,
}

Family_Op :: enum u8 {Parent, Reserve_Call, Start_Child, Child, Publish_Call, Stop}

Family_Header :: struct {
	root: Header,
	child_definition, child_policy: [32]u8,
	input: Ref,
	call_step: u32,
}

Family_Command :: struct {
	op: Family_Op,
	event: Event,
	key: Key,
}

Family_Record :: struct {
	identity: Identity,
	expected, revision, now_ms: u64,
	op: Family_Op,
	has_parent, has_child: bool,
	parent, child: Record,
	link: Link,
	charged: u32,
}

Family_Decision :: struct {
	status: Status,
	record: Family_Record,
}

// Opaque caller-owned cache. Never serialize. tmp is scratch for call
// settlement and carries no state between operations.
Family_Workspace :: struct {
	header: Family_Header,
	revision, last_ms: u64,
	charged: u32,
	link: Link,
	parent, child, tmp: Workspace,
}

Family_View :: struct {
	revision: u64,
	charged: u32,
	link: Link,
	parent, child: Terminal,
	has_parent_end, has_child_end, child_started: bool,
}

// The only accepted shapes. Parent is literal, pass, pass. Child is a pass
// followed by a literal, pass or fail. Edges are unconditional and local.
family_shape :: proc(parent, child: ^fc.Plan) -> (call_step: u32, ok: bool) {
	if parent == nil || child == nil || !parent.admitted || !child.admitted ||
	   parent.n_steps != 3 || child.n_steps != 2 || parent.agents != 0 || child.agents != 0 {return 0, false}
	s0 := parent.entry
	r0 := fc.plan_route(parent, s0, nil)
	if r0.kind != .Local || parent.steps[s0].succ != .Local {return 0, false}
	s1 := r0.next
	r1 := fc.plan_route(parent, s1, nil)
	if r1.kind != .Local || parent.steps[s1].succ != .Local {return 0, false}
	s2 := r1.next
	if fc.plan_route(parent, s2, nil).kind != .Sink || parent.steps[s2].succ != .Finish {return 0, false}
	if s0 == s1 || s1 == s2 || s0 == s2 {return 0, false}
	if fc.plan_node_kind(parent, s0) != .Literal || fc.plan_node_kind(parent, s1) != .Pass ||
	   fc.plan_node_kind(parent, s2) != .Pass {return 0, false}
	c0 := child.entry
	rc := fc.plan_route(child, c0, nil)
	if rc.kind != .Local || child.steps[c0].succ != .Local || fc.plan_node_kind(child, c0) != .Pass {return 0, false}
	c1 := rc.next
	if c1 == c0 || fc.plan_route(child, c1, nil).kind != .Sink || child.steps[c1].succ != .Finish {return 0, false}
	if fc.plan_node_kind(child, c1) == .Agent {return 0, false}
	return s1, true
}

family_header_valid :: proc(h: Family_Header) -> bool {
	return header_valid(h.root) && h.root.stall_ms == 0 &&
	       h.child_definition != ([32]u8{}) && h.child_policy != ([32]u8{}) &&
	       h.child_definition != h.root.identity.definition &&
	       h.child_policy != h.root.identity.policy &&
	       h.input.size > 0 && h.input.size <= fc.MAX_TEXT_BYTES && h.input.hash != ([32]u8{})
}

family_child_header :: proc(h: Family_Header) -> Header {
	return {
		identity = {run_id = h.root.identity.run_id, definition = h.child_definition, policy = h.child_policy},
		limit = h.root.limit, start_ms = h.root.start_ms, deadline_ms = h.root.deadline_ms,
	}
}

family_create :: proc(out: ^Family_Workspace, parent, child: ^fc.Plan, header: Family_Header) -> bool {
	if out == nil || !family_header_valid(header) {return false}
	call, ok := family_shape(parent, child)
	if !ok || call != header.call_step {return false}
	literal := transmute([]u8)fc.plan_literal(parent, parent.entry)
	if len(literal) == 0 || result_ref(literal) != header.input {return false}
	if !create(&out.parent, parent, header.root) {return false}
	// A reused workspace must not carry link, charge or child state from an
	// earlier head into a rebuilt one.
	out.child, out.tmp, out.link, out.charged = {}, {}, {}, 0
	out.header = header
	out.revision, out.last_ms = 1, header.root.start_ms
	return true
}

family_view :: proc(w: ^Family_Workspace) -> (v: Family_View, ok: bool) {
	if w == nil || w.revision == 0 {return {}, false}
	v = {revision = w.revision, charged = w.charged, link = w.link, child_started = w.link.phase >= .Started}
	v.parent, v.has_parent_end = terminal_view(&w.parent)
	if v.child_started {v.child, v.has_child_end = terminal_view(&w.child)}
	return v, true
}

family_prepare :: proc(
	current: ^Family_Workspace, parent, child: ^fc.Plan, expected: Identity, revision: u64,
	sample: Sample, command: Family_Command, scratch: ^Family_Workspace,
) -> Family_Decision {
	return family_propose(current, parent, child, expected, revision, sample, command, scratch, false)
}

// Reconstruct without launch authority. A rejected record leaves the
// candidate unusable even on a matching prefix.
family_apply :: proc(
	current: ^Family_Workspace, parent, child: ^fc.Plan, record: Family_Record, scratch: ^Family_Workspace,
) -> bool {
	c := Family_Command{op = record.op, key = record.link.key}
	switch record.op {
	case .Parent: c.event, c.key = record.parent.event, {}
	case .Child: c.event, c.key = record.child.event, {}
	case .Stop: c.event, c.key = record.parent.event, {}
	case .Reserve_Call, .Start_Child, .Publish_Call:
	}
	d := family_propose(current, parent, child, record.identity, record.expected, {now_ms = record.now_ms}, c, scratch, true)
	if d.status == .Prepared && d.record == record {return true}
	if scratch != nil && scratch != current {scratch.revision = 0}
	return false
}

@(private)
copy_state :: proc(dst, src: ^Family_Workspace) {
	dst.header, dst.revision, dst.last_ms, dst.charged, dst.link = src.header, src.revision, src.last_ms, src.charged, src.link
	dst.parent = src.parent
	dst.child = src.child
}

@(private)
member_event_ok :: proc(e: Event) -> bool {
	if e.op != .Reserve && e.op != .Dispatch && e.op != .Progress && e.op != .Complete {return false}
	if e.reason != .None || (e.op == .Complete) != (e.outcome != .None) {return false}
	return e.op != .Reserve || e.key == (Key{})
}

// Freeze both members in one family record. Used for the shared root
// budget and the revision bound, which no member can see alone.
@(private)
freeze_members :: proc(cur, scratch: ^Family_Workspace, rec: ^Family_Record, now: u64, cause: Cause, ev: Event) {
	freeze_one :: proc(from, into: ^Workspace, out: ^Record, at: u64, why: Cause, event: Event) {
		out^ = {identity = from.header.identity, expected = from.revision, revision = from.revision+1, now_ms = at, event = event}
		freeze(into, out, why)
		into.revision = out.revision
		into.last_ms = max(from.last_ms, at)
	}
	freeze_one(&cur.parent, &scratch.parent, &rec.parent, now, cause, ev)
	rec.has_parent = true
	if cur.link.phase == .Started && cur.child.terminal.cause == .None {
		freeze_one(&cur.child, &scratch.child, &rec.child, now, cause, ev)
		rec.has_child = true
	}
}

@(private)
family_propose :: proc(
	cur: ^Family_Workspace, pp, cp: ^fc.Plan, expected: Identity, revision: u64,
	sample: Sample, cmd: Family_Command, scratch: ^Family_Workspace, replay: bool,
) -> Family_Decision {
	if cur == nil || scratch == nil || scratch == cur || pp == nil || cp == nil || !pp.admitted || !cp.admitted ||
	   cur.revision == 0 || cur.revision > MAX_REVISION {return {}}
	root := cur.header.root
	if root.identity != expected {return {status = .Rejected_Identity}}
	if revision != cur.revision {return {status = .Rejected_Revision}}
	if cur.parent.terminal.cause != .None {return {status = .Frozen}}
	if revision >= MAX_REVISION {return {}}
	ev := cmd.event
	if u8(cmd.op) > u8(Family_Op.Stop) || u8(ev.op) > u8(Operation.Recover) || u8(ev.outcome) > u8(Outcome.Lost) ||
	   u8(ev.reason) > u8(Stop_Reason.Exhausted) || ev.op == .Recover ||
	   (ev.reason == .Exhausted && (!replay || revision != MAX_REVISION-1)) {return {status = .Invalid}}
	switch cmd.op {
	case .Parent, .Child:
		if !member_event_ok(ev) || cmd.key != (Key{}) {return {status = .Invalid}}
	case .Reserve_Call, .Start_Child, .Publish_Call:
		if ev != (Event{}) || cmd.key == (Key{}) {return {status = .Invalid}}
	case .Stop:
		if (ev.op == .Stop) != (ev.reason != .None) || (ev.op != .Stop && ev.op != .Poll) ||
		   ev.outcome != .None || ev.key != (Key{}) || cmd.key != (Key{}) {return {status = .Invalid}}
	}

	tick := sample
	tick.cancel = tick.cancel || ev.reason == .Cancel
	lost := ev.reason == .Clock_Lost
	guard := decide_priority(root, cur.last_ms, active_view(&cur.parent), tick, lost, false)
	copy_state(scratch, cur)
	rec := Family_Record{identity = expected, expected = revision, revision = revision+1, now_ms = tick.now_ms, op = cmd.op}
	pid := root.identity
	cid := family_child_header(cur.header).identity

	stop: bool
	stop_ev := ev
	if guard.priority != .Proceed {
		// One root clock and one cancellation decide for both members.
		stop = true
		if guard.priority == .Cancelled {stop_ev = {op = .Stop, reason = .Cancel}}
		else if lost || tick.now_ms < cur.last_ms {stop_ev = {op = .Stop, reason = .Clock_Lost}; rec.now_ms = cur.last_ms}
		else {stop_ev = {op = .Poll}}
	} else if cmd.op == .Stop {
		if ev.op == .Poll {return {status = .Idle}}
		stop = true
	}
	if stop {
		rec.op = .Stop
		if stop_ev.reason == .Exhausted {
			freeze_members(cur, scratch, &rec, rec.now_ms, .Exhausted, stop_ev)
		} else {
			d := propose(&cur.parent, pp, pid, cur.parent.revision, tick, Command{event = stop_ev}, &scratch.parent, false)
			if d.status != .Prepared {return {}}
			rec.parent, rec.has_parent = d.record, true
			if cur.link.phase == .Started && cur.child.terminal.cause == .None {
				cd := propose(&cur.child, cp, cid, cur.child.revision, tick, Command{event = stop_ev}, &scratch.child, false)
				if cd.status != .Prepared {return {}}
				rec.child, rec.has_child = cd.record, true
			}
		}
		return family_finish(cur, scratch, rec)
	}

	// Root budget guard shared by every job attempt and the child start.
	debit := (cmd.op == .Parent || cmd.op == .Child) && ev.op == .Reserve || cmd.op == .Start_Child
	if debit && cur.charged >= root.limit {
		if cmd.op == .Child && cur.link.phase != .Started {return {status = .Stale}}
		if cmd.op == .Parent && cur.link.phase != .None && cur.link.phase != .Consumed {return {status = .Stale}}
		if cmd.op == .Start_Child && (cur.link.phase != .Reserved || cmd.key != cur.link.key) {return {status = .Stale}}
		freeze_members(cur, scratch, &rec, tick.now_ms, .Step_Limit, ev)
		return family_finish(cur, scratch, rec)
	}

	switch cmd.op {
	case .Parent:
		open := cur.link.phase == .None && cur.parent.active_n == 1 && cur.parent.active[0].key.ticket.step == cur.header.call_step
		if (cur.link.phase != .None && cur.link.phase != .Consumed) || open {return {status = .Stale}}
		d := propose(&cur.parent, pp, pid, cur.parent.revision, tick, Command{event = ev}, &scratch.parent, false)
		if d.status != .Prepared {return {status = d.status}}
		rec.parent, rec.has_parent = d.record, true
		scratch.charged += d.record.issued_count
	case .Reserve_Call:
		p := &cur.parent
		if cur.link.phase != .None || p.active_n != 1 || p.active[0].phase != .Reserved ||
		   p.active[0].key != cmd.key || cmd.key.ticket.step != cur.header.call_step {return {status = .Stale}}
		if p.input != cur.header.input {return {status = .Invalid}}
		d := propose(p, pp, pid, p.revision, tick, Command{event = {op = .Dispatch, key = cmd.key}}, &scratch.parent, false)
		if d.status != .Prepared {return {status = d.status}}
		rec.parent, rec.has_parent = d.record, true
		scratch.link = {phase = .Reserved, key = cmd.key, child = cid, ordinal = 1, reserved = rec.revision}
	case .Start_Child:
		p := &cur.parent
		if cur.link.phase != .Reserved || cmd.key != cur.link.key || p.active_n != 1 ||
		   p.active[0].key != cmd.key || p.active[0].phase != .Dispatched {return {status = .Stale}}
		ch := family_child_header(cur.header)
		ch.start_ms = root.start_ms
		if !create(&scratch.child, cp, ch) {return {}}
		if p.input != cur.header.input || p.input.size > len(scratch.child.text) {return {}}
		copy(scratch.child.text[:], p.text[:p.input.size])
		scratch.child.input = p.input
		scratch.child.last_ms = max(cur.last_ms, root.start_ms)
		scratch.charged += 1
		scratch.link.phase, scratch.link.started = .Started, rec.revision
	case .Child:
		if cur.link.phase != .Started {return {status = .Stale}}
		d := propose(&cur.child, cp, cid, cur.child.revision, tick, Command{event = ev}, &scratch.child, false)
		if d.status != .Prepared {return {status = d.status}}
		rec.child, rec.has_child = d.record, true
		scratch.charged += d.record.issued_count
		if t, done := terminal_view(&scratch.child); done {
			scratch.link.phase, scratch.link.settled = .Settled, rec.revision
			scratch.link.sink, scratch.link.cause = t.sink, t.cause
		}
	case .Publish_Call:
		p := &cur.parent
		if cur.link.phase != .Settled || cmd.key != cur.link.key || p.active_n != 1 ||
		   p.active[0].key != cmd.key || p.active[0].phase != .Dispatched {return {status = .Stale}}
		out := Event{op = .Complete, key = cmd.key, outcome = .Failed}
		cs := &cur.child
		seeded := &scratch.tmp
		seeded^ = cur.parent
		if cur.link.cause == .Succeeded {
			out.outcome = .Success
			if cs.input != cur.link.sink || cs.input.size == 0 || int(cs.input.size) > len(seeded.text) {return {}}
			copy(seeded.text[:], cs.text[:cs.input.size])
			seeded.input = cs.input
		}
		d := propose(seeded, pp, pid, seeded.revision, tick, Command{event = out}, &scratch.parent, false)
		scratch.tmp = {}
		if d.status != .Prepared {return {status = d.status}}
		rec.parent, rec.has_parent = d.record, true
		scratch.link.phase = .Consumed
	case .Stop:
		return {}
	}
	return family_finish(cur, scratch, rec)
}

@(private)
family_finish :: proc(cur, scratch: ^Family_Workspace, rec: Family_Record) -> Family_Decision {
	r := rec
	// Reserve the final revision for the bounded stop even when a member
	// operation would land exactly on it.
	if r.revision == MAX_REVISION && scratch.parent.terminal.cause == .None {
		copy_state(scratch, cur)
		r = {identity = rec.identity, expected = rec.expected, revision = MAX_REVISION, now_ms = rec.now_ms, op = .Stop}
		freeze_members(cur, scratch, &r, rec.now_ms, .Exhausted, {op = .Stop, reason = .Exhausted})
	}
	scratch.revision = r.revision
	scratch.last_ms = max(cur.last_ms, r.now_ms)
	r.link, r.charged = scratch.link, scratch.charged
	return {status = .Prepared, record = r}
}
