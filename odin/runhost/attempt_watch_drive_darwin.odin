package runhost

import ad "../adapter"
import fp "../flowplan"
import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import st "../runstore"
import sr "../sessionreport"

@(private)
watch_ok :: proc(a: Adv) -> bool {return a == .Committed || a == .Idle || a == .Frozen}

@(private)
watch_auth :: proc(route: u32, head: u64, limit: u32, req: rc.Request, key: rs.Key, input: u64) -> rc.Auth {
	return {request = req.id, key = key, input_rev = input, route = route, revision = head, units = 1,
	        grant_ref = auth_ref(1, req.id, key, route, input, head),
	        charge_ref = auth_ref(2, req.id, key, route, input, head), limit = limit}
}

@(private)
watch_input :: proc(s: ^Session, key: rs.Key) -> (fr.Node_Kind, string, bool) {
	if j := s.watch.window; j != nil {return window_journal_input(j, key)}
	kind, input, ready := rs.reservation_input(s.head, s.plan, key)
	if !ready || kind != .Agent {return kind, input, ready}
	if !s.admitted.has {return kind, input, true}
	n, ok := project_into(&s.admitted.handle, fp.Step_Index(key.ticket.step), input, s.input_copy[:])
	return kind, string(s.input_copy[:n]), ok
}

@(private)
watch_handover :: proc(s: ^Session, old: rc.Attempt, input: string, count: u32) -> (string, bool) {
	b := Builder{buf = s.watch.assembly[:], ok = true}
	bput(&b, input)
	bput(&b, "\n\nNoko handover v1\nStep: ")
	bput(&b, fr.plan_step_id(s.binding.plan, old.key.ticket.step))
	bput(&b, "\nNode: ")
	bput(&b, fr.plan_node_id(s.binding.plan, old.key.ticket.step))
	bput(&b, "\nPrevious attempt: ")
	bput_u64(&b, old.key.attempt)
	bput(&b, "\nPrior follow-ups: ")
	bput_u64(&b, u64(old.nudges))
	bput(&b, "\nRestarts: ")
	bput_u64(&b, u64(count))
	bput(&b, "\nAttempt status: stalled, stopped, joined.")
	if report := report_find(&s.watch.current.collect, old.key); report != nil && report.recent.n != 0 {
		bput(&b, "\nRecent event classes:")
		for i in 0 ..< report.recent.n {
			bput(&b, " ")
			bput(&b, sr.event_class_name(report.recent.items[i]))
		}
	}
	bput(&b, "\nWorkspace summary unavailable.\n")
	return string(s.watch.assembly[:b.n]), b.ok
}

@(private)
watch_dispatch :: proc(s: ^Session, key: rs.Key) -> bool {
	sample, lost := current_sample(s)
	if stop_wins(s, sample, lost) {return watch_ok(watch_advance(s, sample, {event = {op = .Poll}}, lost))}
	kind, input, ready := watch_input(s, key)
	if !ready || !watch_grant_matches(s) {report_error(s.out, "denied"); return false}
	w := s.watch
	proposal: Watch_Proposal
	effect: rc.Effect
	i := -1
	if kind == .Agent {
		for slot, idx in s.slots {
			if !slot.in_use {i = idx; break}
		}
		line := watch_line(w.current, key.ticket)
		if i < 0 || line == nil || line.key != key || s.pool == nil {report_error(s.out, "internal"); return false}
		if line.engine.next == .Handover {
			old := line.engine.attempts[line.engine.attempt_n - 1]
			input, ready = watch_handover(s, old, input, line.engine.allowance_used + 1)
			if !ready {return watch_ok(watch_advance(s, sample, {event = {op = .Stop, reason = .Internal}}, false))}
		}
		if !ad.prompt_valid(input, "") {
			return watch_run_stop(s, sample, false, .Internal)
		}
		rev := input_revision(input)
		req := rc.Request{id = line.engine.revision + 1, op = .Claim, key = key,
		                  input_rev = rev, final_bytes = u64(len(input))}
		req.auth = watch_auth(w.current.route, s.head.revision, s.header.limit, req, key, rev)
		proposal.input = {request = req, sample = sample, route = w.current.route, assembly = ref_of(transmute([]u8)input)}
		if line.engine.next == .Handover {proposal.input.parent_input = line.assembly}
		result := rc.replay_watch_input(&line.engine, &w.current.next, s.head, proposal.input)
		if !result.committed || result.status != .Applied {report_error(s.out, "denied"); return false}
		effect = result.effect
	}
	adv := watch_advance(s, sample, {event = {op = .Dispatch, key = key}}, false, proposal)
	if adv != .Committed {return false}
	if is_terminal(s) {return true}
	entry, dispatched := watch_active(s.head, key)
	if !dispatched || entry.phase != .Dispatched {report_error(s.out, "internal"); return false}
	if kind == .Agent && effect.kind != .Launch {
		// The selected engine recorded local overflow and created no right.
		sample, lost = current_sample(s)
		return watch_ok(watch_advance(s, sample, {event = {op = .Complete, key = key, outcome = .Failed}}, lost))
	}
	// The journal revision is a persisted, run-wide generation high water.
	// No process-local counter can reuse it after a takeover.
	right := Right{
		key = key, owner_token = s.token, slot_generation = entry.dispatch_revision,
		dispatch_revision = entry.dispatch_revision, present = true,
	}
	owner := watch_owner_ok(s)
	authorized := watch_grant_matches(s)
	when RUNHOST_DRIVER {cut_point("cut_before_consume", "-", key.attempt, s.head.revision)}
	sample, lost = current_sample(s)
	remaining, in_time := fr.remaining_ms(s.header.start_ms, sample.now_ms, s.header.deadline_ms)
	obs := Start_Observation{
		live_key = key, has_live = true, dispatch_revision = entry.dispatch_revision,
		owner_ok = owner, has_authority = authorized, cancelled = sample.cancel,
		clock_ok = !lost, remaining_ok = in_time && sample.now_ms >= s.head.last_ms,
		terminal = is_terminal(s),
	}
	if !consume_start(&right, obs) {
		if !owner {set_store_error(s.out, .Ownership_Lost, .Validate); return false}
		return watch_ok(watch_advance(s, sample, {event = {op = .Stop, reason = .Internal}}, lost))
	}
	if kind != .Agent {
		outcome := rs.Outcome.Failed if kind == .Fail else rs.Outcome.Success
		return watch_ok(watch_advance(s, sample, {event = {op = .Complete, key = key, outcome = outcome}}, lost))
	}
	if effect.input_rev != input_revision(input) || effect.final_bytes != u64(len(input)) || proposal.input.assembly != ref_of(transmute([]u8)input) {
		report_error(s.out, "internal_validate")
		return false
	}
	if step_cap := s.pool.step_timeouts_ms[key.ticket.step]; step_cap != 0 {remaining = min(remaining, step_cap)}
	live := &w.live[i]
	live^ = {}
	ring_reset(&live.ring, right.slot_generation, key)
	live.ingress = {owner = s.token, dispatch_revision = entry.dispatch_revision}
	live.expiry = watch_add_ms(sample.now_ms, remaining)
	sinks := fr.Codex_Steer{}
	if s.grant.route == .Codex {
		sinks = {live, watch_observe, watch_command, watch_delivery}
	}
	eff := fr.Effect{
		ticket = key.ticket, kind = kind, input = input, access = effect_access(s.rule, s.binding.plan, key.ticket.step),
		step_id = fr.plan_step_id(s.binding.plan, key.ticket.step), node_id = fr.plan_node_id(s.binding.plan, key.ticket.step),
	}
	when RUNHOST_DRIVER {cut_point("cut_before_start", "-", key.attempt, s.head.revision)}
	if !watch_owner_ok(s) {set_store_error(s.out, .Ownership_Lost, .Validate); return false}
	if !watch_grant_matches(s) {report_error(s.out, "denied"); return false}
	sample, lost = current_sample(s)
	if stop_wins(s, sample, lost) {return watch_ok(watch_advance(s, sample, {event = {op = .Poll}}, lost))}
	if sample.now_ms >= live.expiry {
		return watch_ok(watch_advance(s, sample, {event = {op = .Complete, key = key, outcome = .Internal}}, false))
	}
	remaining = live.expiry - sample.now_ms
	// lifetime: the session owns the watch runtime and joins before releasing
	// either sink. The effect pool copies input and keeps the grant borrowed.
	job, begun := fr.effect_pool_begin_evidence(s.pool, eff, &s.grant, {&live.ring, watch_start_sink},
	                                           {live, watch_output}, remaining, sinks, entry.dispatch_revision)
	if !begun {
		sample, lost = current_sample(s)
		return watch_ok(watch_advance(s, sample, {event = {op = .Complete, key = key, outcome = .Internal}}, lost))
	}
	live.token = fr.job_token(job)
	s.slots[i] = {in_use = true, job = job, right = right,
	              env = {right.slot_generation, s.token, key, entry.dispatch_revision}}
	return true
}

@(private)
watch_add_ms :: proc "contextless" (now, delay: u64) -> u64 {
	return now + min(delay, max(u64) - now)
}

@(private)
watch_run_stop :: proc(s: ^Session, sample: rs.Sample, lost: bool, reason: rs.Stop_Reason) -> bool {
	return watch_ok(watch_advance(s, sample, {event = {op = .Stop, reason = reason}}, lost))
}

@(private)
watch_poll_slot :: proc(s: ^Session, i: int) -> bool {
	live := &s.watch.live[i]
	if live.fenced {return true}
	if !watch_slot_matches(s, i) {report_error(s.out, "internal_validate"); return false}
	sample, lost := current_sample(s)
	if stop_wins(s, sample, lost) {return watch_ok(watch_advance(s, sample, {event = {op = .Poll}}, lost))}
	key := s.slots[i].env.key
	w := s.watch
	line := watch_line(w.current, key.ticket)
	if line == nil || line.key != key {report_error(s.out, "internal_validate"); return false}
	a := mon_attempt(&line.engine, key)
	if a < 0 {report_error(s.out, "internal_validate"); return false}
	attempt := line.engine.attempts[a]
	event := rs.Event{op = .Watch_Meta, key = key}
	req := rc.Request{id = line.engine.revision + 1, key = key, seq = attempt.last_seq + 1}
	binding, notice, notice_after := watch_binding_live(live)
	in_ := rc.Watch_Replay_Input{sample = sample, route = w.current.route, session = {state = live.session}}
	if live.session == .Live_Conversational {in_.session.bound = s.slots[i].env.dispatch_revision}
	delivery := rc.Nudge_Result.None
	watermark := max(u64)
	if !live.started {
		if !ring_started(&live.ring, live.token) {return true}
		req.op = .Start
	} else if live.nudge != 0 {
		delivery, watermark = watch_result(live, live.nudge,
			sample.now_ms >= live.due_ms || sample.now_ms >= live.expiry)
	}
	if req.op == .None && !watch_collect_output(s, i, line, min(watermark, notice_after)) {
		// Evidence loss leaves an open dispatch. A Lost completion fences
		// the entire run and the pool drains before the caller can return.
		return watch_ok(watch_advance(s, sample, {event = {op = .Complete, key = key, outcome = .Lost}}, false))
	}
	seq: u64
	if req.op == .None && live.pending_progress != 0 && sample.now_ms > attempt.last_progress_ms {
		req.op, req.progress = .Progress, .Output
		seq, event.op = live.pending_progress, .Progress
		in_.observed, in_.observed_ms = live.observed.present, live.observed.ms
		in_.producer_first, in_.producer_count = line.sequence + 1, seq - line.sequence
	}
	if req.op == .None && delivery != .None && watermark <= notice_after &&
	   live.pending_progress == 0 && live.producer_seq >= watermark {
		req = {id = req.id, key = key, op = .Nudge_Result, ordinal = live.nudge, nudge = delivery}
	}
	if req.op == .None && notice != live.session && live.pending_progress == 0 && live.producer_seq >= notice_after {
		req.op = .Heartbeat
		in_.session = {state = notice}
		if notice == .Live_Conversational {in_.session.bound = s.slots[i].env.dispatch_revision}
	}
	if req.op == .None {
		if notice != live.session || sample.now_ms < live.next_tick || live.nudge != 0 || sample.now_ms >= live.expiry ||
		   fr.effect_job_ready(s.slots[i].job) {return true}
		req = {id = req.id, op = .Tick}
		if in_.session.state == .Live_Conversational {
			req.auth = watch_auth(w.current.route, s.head.revision, s.header.limit, req, key, attempt.input_rev)
		}
	}
	in_.request = req
	result := rc.replay_watch_input(&line.engine, &w.current.next, s.head, in_)
	if !result.committed {
		if result.status == .Idle {
			live.next_tick = watch_add_ms(sample.now_ms, w.input.policy.check_ms)
			return true
		}
		return watch_run_stop(s, sample, false, .Internal)
	}
	if result.effect.kind == .Send_Nudge {
		_, debit := rp.watch_debit(w.current.budget, .Nudge, 1)
		if debit != .Applied {
			return watch_run_stop(s, sample, false, .Watch_Budget)
		}
		if !watch_owner_ok(s) || !watch_grant_matches(s) {report_error(s.out, "denied"); return false}
	}
	if !watch_ok(watch_advance(s, sample, {event = event}, false, {input = in_, sequence = seq})) {return false}
	if is_terminal(s) {return true}
	if req.op == .Start {live.started = true}
	if req.op == .Heartbeat {live.session = in_.session.state}
	if req.op == .Progress {live.pending_progress = 0}
	if req.op == .Nudge_Result {
		if req.nudge == .Unknown {live.delivery_unknown = true}
		watch_delivery_clear(&live.mail)
		live.nudge, live.due_ms = 0, 0
	}
	if result.effect.kind == .Stop_Attempt {watch_fence_slot(s, i)}
	if result.effect.kind == .Send_Nudge {
		when RUNHOST_DRIVER {cut_point("watch_before_send", "-", key.attempt, s.head.revision)}
		if !watch_owner_ok(s) || !watch_grant_matches(s) {report_error(s.out, "denied"); return false}
		now, clock_lost := current_sample(s)
		if stop_wins(s, now, clock_lost) {return watch_ok(watch_advance(s, now, {event = {op = .Poll}}, clock_lost))}
		live.nudge = result.effect.ordinal
		live.due_ms = min(watch_add_ms(sample.now_ms, w.input.policy.grace_ms), live.expiry)
		if !watch_send(&live.mail, {
			binding = binding, ordinal = live.nudge,
			deadline_ms = live.due_ms, text = string(w.input.text[:w.input.manifest.prompt.size]),
		}, live.producer_seq) {report_error(s.out, "internal_validate"); return false}
	}
	delay := min(w.input.policy.check_ms, result.delay_ms)
	live.next_tick = watch_add_ms(sample.now_ms, max(u64(1), delay))
	return true
}

@(private)
watch_drive :: proc(s: ^Session) {
	for s.out.kind != .Error && !is_terminal(s) {
		sample, lost := current_sample(s)
		if stop_wins(s, sample, lost) {
			if !watch_ok(watch_advance(s, sample, {event = {op = .Poll}}, lost)) {return}
			continue
		}
		if st.owner_bound(&s.owner, s.token) != .None {set_store_error(s.out, .Ownership_Lost, .Validate); return}
		if s.head.revision >= rs.MAX_REVISION - rc.SETTLE_RESERVE {
			if !watch_run_stop(s, sample, false, .Internal) {return}
			continue
		}
		for slot, i in s.slots {
			if slot.in_use && !watch_poll_slot(s, i) {return}
			if is_terminal(s) {break}
		}
		if is_terminal(s) {break}
		if job := fr.effect_pool_take_ready(s.pool); job != nil {
			if !watch_settle(s, job) {return}
			continue
		}
		if key, ready := window_drive_reserved(s); ready {
			if !watch_dispatch(s, key) {return}
			continue
		}
		sample, lost = current_sample(s)
		adv := watch_advance(s, sample, {event = {op = .Reserve}}, lost)
		if !watch_ok(adv) {return}
		if adv == .Committed {continue}
		if live, orphan := window_drive_dispatched(s); live == 0 || orphan {
			if !watch_run_stop(s, sample, lost, .Internal) {return}
			continue
		}
		delay := u64(WD_WAIT_MS)
		for slot, i in s.slots {
			if !slot.in_use {continue}
			live := &s.watch.live[i]
			if live.next_tick > sample.now_ms {delay = min(delay, live.next_tick - sample.now_ms)}
			if live.due_ms > sample.now_ms {delay = min(delay, live.due_ms - sample.now_ms)}
			if live.expiry > sample.now_ms {delay = min(delay, live.expiry - sample.now_ms)}
		}
		if rem, ok := fr.remaining_ms(s.header.start_ms, sample.now_ms, s.header.deadline_ms); ok {delay = min(delay, rem)}
		mon_wait(s, delay)
	}
	if is_terminal(s) && watch_terminal_drain(s) {watch_report(s)}
}
