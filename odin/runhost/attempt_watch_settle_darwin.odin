package runhost

import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"

@(private)
watch_joined_cost :: proc(s: ^Session, job: ^fr.Job, key: rs.Key, mapped: rp.Mapped, verified: bool) -> (rc.Cost, Monitor_Verdict) {
	snap: fr.Usage_Snapshot
	copied := false
	if verified {
		snap, copied = fr.job_usage_copy(job, key.ticket)
	} else if mapped.effects == .None_Outstanding {
		snap, copied = fr.watch_job_usage_copy(job, key.ticket)
	}
	if copied && snap.route != s.grant.route {return {}, .Bad_Cost}
	return monitor_usage_decide({
		snapshot = copied, required = verified && !fr.job_stop_requested(job),
		definite = mapped.effects == .None_Outstanding, usage = snap.usage,
	})
}

@(private)
watch_pair_usage :: proc(p: ^Watch_Proposal, result: rc.Result, cost: rc.Cost, verdict: Monitor_Verdict) {
	if verdict == .Settle {
		p.usage = p.input
		p.usage.request = {id = result.revision + 1, op = .Usage, key = p.input.request.key, cost = cost}
	}
}

@(private)
watch_settle :: proc(s: ^Session, job: ^fr.Job) -> bool {
	i := -1
	for slot, idx in s.slots {
		if slot.in_use && slot.job == job {i = idx; break}
	}
	if i < 0 || !watch_slot_matches(s, i) {report_error(s.out, "internal_validate"); return false}
	// The pump has stopped producing. Observe its last binding/delivery
	// before retirement, while the token is still live.
	if !watch_poll_slot(s, i) {return false}
	if is_terminal(s) {return true}
	live := &s.watch.live[i]
	// A ready result can arrive in the same batch as an acknowledgement
	// and output. Commit both first, in producer order, before retiring
	// the token. The next round still services the sibling.
	_, notice, _ := watch_binding_live(live)
	if !live.fenced && (live.nudge != 0 || watch_output_pending(live) || notice != live.session) {return true}
	joined := watch_join_stamp(s, i)
	key := joined.env.key
	fr.effect_pool_join(s.pool, job)
	when RUNHOST_DRIVER {cut_point("watch_after_join", "-", key.attempt, s.head.revision)}
	s.slots[i] = {}
	sample, lost := current_sample(s)
	if stop_wins(s, sample, lost) {
		if !watch_ok(watch_advance(s, sample, {event = {op = .Poll}}, lost)) {return false}
		return watch_frozen_account(s, job, joined, live)
	}
	mapped := rp.map_job(job.scalars)
	w := s.watch
	line := watch_line(w.current, key.ticket)
	if line == nil || line.key != key {report_error(s.out, "internal_validate"); return false}
	if live.fenced {
		if line.pending != 0 {
			// The fold cannot select a stop while a delivery result is owed.
			return watch_ok(watch_advance(s, sample, {event = {op = .Complete, key = key, outcome = .Lost}}, false))
		}
		a := mon_attempt(&line.engine, key)
		if a < 0 || !live.started || ring_lost(&live.ring) || !watch_delivery_resolved(live, line, a) {
			mapped.effects = .Unknown
		} else {
			evidence := rp.job_scalars(job.scalars)
			watch_project_interruption(s, job, joined, live, false, &evidence, &mapped)
		}
	}
	verified := job.n > 0 && job.n <= fr.MAX_TEXT_BYTES && fr.job_verified(job) && fr.text_valid(job.out[:job.n])
	cost, verdict := watch_joined_cost(s, job, key, mapped, verified && !live.fenced)
	if verdict == .Bad_Cost || verdict == .Missing_Report {
		report_error(s.out, "internal_validate")
		return false
	}
	in_ := rc.Watch_Replay_Input{sample = sample, route = w.current.route}
	in_.request = {id = line.engine.revision + 1, key = key}
	if live.fenced {
		in_.teardown = {key = key, exited = true, joined = true, retired = true, effects = mapped.effects}
		in_.request.op = .Stop_Confirmed
		return watch_confirm_stop(s, line, in_, cost, verdict, job, joined, live)
	}
	outcome := mon_outcome(mapped, verified)
	command := rs.Command{event = {op = .Complete, key = key, outcome = outcome}}
	if outcome == .Lost || live.nudge != 0 {
		command.event.outcome = .Lost
		return watch_ok(watch_advance(s, sample, command, false))
	}
	if !live.started {
		// No activation was observed. A locally refused job never earns a
		// replacement or usage receipt. Otherwise retain the uncertainty.
		command.event.outcome = .Internal if job.nonlaunch else .Lost
		return watch_ok(watch_advance(s, sample, command, false))
	}
	a := mon_attempt(&line.engine, key)
	if a < 0 {report_error(s.out, "internal_validate"); return false}
	in_.request.op, in_.request.seq = .Complete, line.engine.attempts[a].last_seq + 1
	in_.request.outcome = mapped.outcome
	if outcome == .Success {command.payload = job.out[:job.n]}
	result := rc.replay_watch_input(&line.engine, &w.current.next, s.head, in_)
	if !result.committed || result.status != .Applied {report_error(s.out, "internal_validate"); return false}
	p := Watch_Proposal{input = in_}
	watch_pair_usage(&p, result, cost, verdict)
	if !watch_ok(watch_advance(s, sample, command, false, p)) {return false}
	if is_terminal(s) {return watch_frozen_account(s, job, joined, live)}
	return true
}

@(private)
watch_confirm_stop :: proc(s: ^Session, line: ^Watch_Lineage, in_: rc.Watch_Replay_Input, cost: rc.Cost,
                           verdict: Monitor_Verdict, job: ^fr.Job, joined: Watch_Joined, live: ^Watch_Live) -> bool {
	f := s.watch.current
	expiry := live.expiry
	sample, key := in_.sample, in_.request.key
	result := rc.replay_watch_input(&line.engine, &f.next, s.head, in_)
	if !result.committed || (result.status != .Applied && result.status != .Denied) {
		return watch_ok(watch_advance(s, sample, {event = {op = .Complete, key = key, outcome = .Lost}}, false))
	}
	debit := rp.Watch_Debit.Handover if f.next.next == .Handover else rp.Watch_Debit.Rerun
	_, budget := rp.watch_debit(f.budget, debit, 1)
	denial := rp.replacement_allowed({
		stop_confirmed = result.status == .Applied,
		effects_safe = in_.teardown.effects == .None_Outstanding || in_.teardown.effects == .Reconciled,
		latched = f.next.cause != .None, next_eligible = f.next.next == .Rerun || f.next.next == .Handover,
		expired = expiry == 0 || sample.now_ms >= expiry,
		old_attempt = f.next.attempt_n, attempt_bound = rc.MAX_ATTEMPTS,
		allowance_used = f.next.allowance_used, max_replacements = f.policy.max_replacements,
		root_used = f.budget.issued + f.budget.nudges + f.budget.replacements, root_limit = f.budget.limit,
	})
	p := Watch_Proposal{input = in_}
	watch_pair_usage(&p, result, cost, verdict)
	cmd := rs.Command{event = {op = .Watch_Meta, key = key}}
	if verdict == .Settle && live.stop_requested && fr.job_stop_source(job) == .Job &&
	   budget == .Applied && denial == .None && watch_grant_matches(s) && watch_owner_ok(s) {
		cmd.event.op = .Replace_Reserve
		p.replacement_expiry = expiry
	}
	definite := result.status == .Applied && result.cause != .Uncertain
	if !watch_ok(watch_advance(s, sample, cmd, false, p)) {return false}
	if is_terminal(s) {
		// The scheduler may select a terminal stop instead of the proposed
		// pair. The joined slot is still ours, even though it is no longer live.
		return watch_frozen_account(s, job, joined, live)
	}
	// A selected replacement has consumed the old key. Expiry during
	// selection can instead commit just the stop and its accounting.
	if _, still_active := watch_active(s.head, key); !still_active {return true}
	next, lost := current_sample(s)
	if definite && expiry != 0 && next.now_ms < expiry && (budget == .Root_Limit || denial == .Root_Limit) {
		return watch_run_stop(s, next, lost, .Watch_Budget)
	}
	outcome := rs.Outcome.Timeout if definite else rs.Outcome.Lost
	return watch_ok(watch_advance(s, next, {event = {op = .Complete, key = key, outcome = outcome}}, lost))
}
