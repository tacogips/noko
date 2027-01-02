package runstate

// The command step rules of a run (docs/migration/noko-command-steps.md
// section 6.4): which recovery repeats a command, and which record carries a
// result blob. The transition, the grant gate and every store reader call these.

import fc "../flowcore"

// True when a Recover that no stop wins would start a dispatched command again:
// every dispatched entry is a repeatable command and the attempt cap holds.
can_repeat :: proc(s: ^Workspace, plan: ^fc.Plan) -> bool {
	if s == nil || !s.header.commands || plan == nil {return false}
	dispatched := 0
	for e in s.active[:s.active_n] {
		if e.phase != .Dispatched {continue}
		if e.key.ticket.wave != 0 && s.scheduler.wave.dependencies {return false}
		if !fc.plan_repeatable(plan, e.key.ticket.step) {return false}
		dispatched += 1
	}
	return dispatched > 0 && s.highest_attempt + u64(s.active_n) <= u64(s.header.limit) + MAX_REPLACEMENTS
}

// Whether replay must read a result blob for this record, and which reference.
// ok is false when a success lacks its single closure with a reference.
record_payload :: proc(plan: ^fc.Plan, h: Header, r: Record) -> (ref: Ref, needed, ok: bool) {
	e := r.event
	if plan == nil || e.op != .Complete {return {}, false, true}
	kind := fc.plan_node_kind(plan, e.key.ticket.step)
	traits := fc.kind_traits(kind)
	// An agent result exists in every journal. Another recorded kind has one only
	// under header.commands, which command version 4 and dynamic version 5 set.
	recorded := traits.recorded && (kind == .Agent || h.commands)
	evidence := keeps_evidence(plan, h, e.key.ticket.step)
	single := r.closed_count == 1 && r.closed[0].ticket == e.key.ticket && r.closed[0].attempt == e.key.attempt
	if e.outcome == .Success && recorded {
		if !single || r.closed[0].disposition != .Success {return {}, false, false}
		ref = r.closed[0].output
		if ref.size == 0 || ref.hash == ([32]u8{}) {return {}, false, false}
		return ref, true, true
	}
	if e.outcome == .Failed && evidence {
		found := 0
		for i in 0 ..< int(min(r.closed_count, len(r.closed))) {
			c := r.closed[i]
			if c.ticket != e.key.ticket || c.attempt != e.key.attempt || c.disposition != .Failure {continue}
			found += 1
			ref = c.output
		}
		if found == 1 && ref.size != 0 && ref.hash != ([32]u8{}) {return ref, true, true}
	}
	return {}, false, true
}
