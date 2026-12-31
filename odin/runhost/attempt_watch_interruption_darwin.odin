package runhost

import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import "core:sync"

// Save the spent right and original worker identity before join retires the token.
@(private)
Watch_Joined :: struct {
	env: Envelope,
	right: Right,
	token: u64,
	route: fr.Grant_Route,
}

@(private)
watch_join_stamp :: proc(s: ^Session, i: int) -> Watch_Joined {
	slot := &s.slots[i]
	return {slot.env, slot.right, fr.job_token(slot.job), s.grant.route}
}

@(private)
watch_join_bound :: proc(s: ^Session, joined: Watch_Joined, live: ^Watch_Live) -> bool {
	env, right := joined.env, joined.right
	epoch := env.dispatch_revision
	return env.owner_token != 0 && env.owner_token == s.token && epoch != 0 &&
	       env.key.attempt != 0 && env.slot_generation == epoch && joined.token != 0 && joined.token == live.token &&
	       right.present && right.spent && right.key == env.key && right.owner_token == env.owner_token &&
	       right.slot_generation == epoch && right.dispatch_revision == epoch &&
	       live.ring.key == env.key && live.ring.generation == epoch &&
	       live.ingress == (rp.Watch_Ingress_Stamp{owner = env.owner_token, dispatch_revision = epoch})
}

@(private)
watch_delivery_resolved :: proc(live: ^Watch_Live, line: ^Watch_Lineage, attempt: int) -> bool {
	if live.nudge != 0 || live.delivery_unknown || line.pending != 0 || line.engine.cause == .Uncertain {
		return false
	}
	m := &live.mail
	sync.mutex_lock(&m.mutex)
	empty := m.command.ordinal == 0 && m.result == .None && !m.taken
	sync.mutex_unlock(&m.mutex)
	if !empty {return false}
	// Progress can mark a nudge Answered before delivery was resolved.
	// Only the selected delivery receipts establish a definite result.
	nudges := line.engine.attempts[attempt].nudges
	if nudges > rc.MAX_NUDGES {return false}
	resolved: bit_set[1..=rc.MAX_NUDGES; u64]
	count: u32
	for i in 0 ..< line.engine.receipt_n {
		req := line.engine.receipts[i].intent
		if req.op != .Nudge_Result || req.key != line.key {continue}
		if req.ordinal == 0 || req.ordinal > nudges || int(req.ordinal) in resolved ||
		   (req.nudge != .Delivered && req.nudge != .Failed) {return false}
		resolved += {int(req.ordinal)}
		count += 1
	}
	return count == nudges
}

@(private)
watch_frozen_outstanding :: proc(s: ^Session, key: rs.Key) -> bool {
	if !is_terminal(s) {return false}
	for i in 0 ..< s.head.terminal.uncertain_count {
		if s.head.terminal.uncertain[i] == key {return true}
	}
	return false
}

// The local projection is for stop confirmation and accounting only.
@(private)
watch_project_interruption :: proc(s: ^Session, job: ^fr.Job, joined: Watch_Joined, live: ^Watch_Live,
                                   frozen: bool, evidence: ^rp.Scalars, mapped: ^rp.Mapped) {
	env := joined.env
	if !watch_join_bound(s, joined, live) || joined.route != s.grant.route ||
	   !live.started || !ring_started(&live.ring, joined.token) || ring_lost(&live.ring) ||
	   !fr.joined_watch_interruption(job, joined.token, env.dispatch_revision, env.key.ticket, joined.route) {
		return
	}
	line := watch_line(s.watch.current, env.key.ticket)
	if line == nil || line.key != env.key || line.epoch != env.dispatch_revision {return}
	a := mon_attempt(&line.engine, env.key)
	if a < 0 || line.engine.attempts[a].launches != 1 || !watch_delivery_resolved(live, line, a) {return}
	if frozen {
		if !watch_frozen_outstanding(s, env.key) {return}
	} else {
		entry, active := watch_active(s.head, env.key)
		attempt := line.engine.attempts[a]
		if !active || entry.phase != .Dispatched || entry.dispatch_revision != env.dispatch_revision ||
		   !live.fenced || !live.stop_requested || fr.job_stop_source(job) != .Job ||
		   attempt.phase != .Stopping || attempt.stop != .Stall || line.engine.cause != .None {return}
	}
	if !watch_grant_matches(s) || !watch_owner_ok(s) {return}
	local := evidence^
	local.terminal_receipt = true
	decision := rp.map_outcome(local)
	if decision.outcome == .Cancelled && decision.effects == .None_Outstanding {
		evidence^, mapped^ = local, decision
	}
}
