#+build darwin
package runhost

// The live prompt repair turn. The session borrows the plan, head, stamp and
// descriptors of one Prompt_Host and keeps the ordinary scheduler, projection,
// job slots, evidence ring and worker pool. Every record goes through the
// paired host step. There is no stall replacement, retry or nudge.

import "../adapter"
import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import st "../runstore"
import "core:mem"

// Heap owned by the session until after the pool has joined every worker.
@(private)
Prompt_Live :: struct {
	host: ^Prompt_Host,
	facts: st.Prompt_Observed, // consumed by the next append
	// The one assembled input, frozen with its measurement before Dispatch.
	input: [fr.MAX_TEXT_BYTES]u8,
	input_n: int,
	input_key: rs.Key,
	measured: st.Prompt_Observed,
	output_ms: u64, // last observed output, never journaled
	issue: Prompt_Issue,
	// Test seam between the last journal walk and the issue sample. Nil in
	// production. lifetime: the test frame that owns after_walk_ctx.
	after_walk: proc(ctx: rawptr),
	after_walk_ctx: rawptr,
}

@(private)
prompt_new :: proc(s: ^Session) -> bool {
	p, err := new(Prompt_Live, s.a)
	if err != nil || p == nil {
		return false
	}
	s.prompt = p
	return progress_alloc(s)
}

@(private)
prompt_sync :: proc(s: ^Session) {
	h := s.prompt.host
	s.head, s.scratch, s.stamp = h.head, h.scratch, h.stamp
}

// The session takes the host. prompt_release closes it exactly once.
@(private)
prompt_attach :: proc(s: ^Session, h: ^Prompt_Host) {
	s.prompt.host = h
	s.plan = h.plan
	s.rule = h.policy.rule
	s.identity = h.policy.header.identity
	s.header = h.policy.header
	s.boot = h.policy.boot
	s.host_fd, s.root_fd, s.device = h.host_fd, h.root_fd, h.device
	s.token = h.token
	s.result_ctx = {host_fd = h.host_fd, device = h.device, identity = s.identity}
	s.mon.policy = h.policy.recovery
	prompt_host_seam(h, s.platform)
	prompt_sync(s)
}

// Runs after the pool has joined. The borrowed views are cleared before the
// host that owns them is released.
@(private)
prompt_release :: proc(s: ^Session) {
	p := s.prompt
	if p == nil {
		return
	}
	if p.host != nil {
		s.host_fd, s.root_fd = -1, -1
		s.plan, s.head, s.scratch = nil, nil, nil
		if !prompt_host_close_checked(p.host) {s.cleanup_failed = true}
	}
	mem.zero_explicit(p, size_of(Prompt_Live))
	free(p, s.a)
	s.prompt = nil
}

@(private)
prompt_parked :: proc(s: ^Session) -> bool {
	view, ok := rs.prompt_view(s.head)
	return ok && view.phase == .Parked
}

@(private)
prompt_repair_code :: proc(deny: rp.Repair_Deny) -> string {
	switch deny {
	case .None: return "denied"
	case .Bad_Limit: return "repair_bad_limit"
	case .Not_Rejected: return "repair_not_rejected"
	case .Bad_Parent: return "repair_bad_parent"
	case .Unsafe_Effects: return "repair_unsafe_effects"
	case .Consumed: return "repair_consumed"
	case .Empty: return "repair_empty"
	case .Same_Body: return "repair_same_body"
	case .Same_Assembly: return "repair_same_assembly"
	case .Same_Revision: return "repair_same_revision"
	case .Not_Smaller: return "repair_not_smaller"
	case .Too_Large: return "repair_too_large"
	case .No_Consent: return "repair_no_consent"
	case .Grant: return "repair_grant"
	case .Owner: return "repair_owner"
	case .Revoked: return "repair_revoked"
	case .Cancelled: return "repair_cancelled"
	case .Expired: return "repair_expired"
	case .Scheduler_Stopped: return "repair_scheduler_stopped"
	case .Allowance: return "repair_allowance"
	case .Attempts: return "repair_attempts"
	case .Revisions: return "repair_revisions"
	case .Bad_Ceiling: return "repair_bad_ceiling"
	case .Step_Limit: return "repair_step_limit"
	case .Bad_Renewal: return "repair_bad_renewal"
	case .Unused_Renewal: return "repair_unused_renewal"
	}
	return "denied"
}

// One paired transition of the live session. An uncertain append is reported
// and nothing more happens in this process.
@(private)
prompt_do_append :: proc(s: ^Session, sample: rs.Sample, command: rs.Command, record: rs.Record) -> (Adv, st.Commit_Result) {
	p := s.prompt
	facts := p.facts
	p.facts = {}
	before := s.head.terminal.cause
	out := prompt_host_step(p.host, command, sample.now_ms, sample.cancel, facts)
	prompt_sync(s)
	if out.reason != .None {
		set_store_error(s.out, out.reason, out.reason == .Unknown_Commit ? .Acknowledge : .Validate)
		return out.reason == .Unknown_Commit ? .Unknown : .Error, {}
	}
	if out.status != .Prepared {
		return .Stale, {}
	}
	if out.deny != .None {
		report_error(s.out, "denied")
		return .Error, {}
	}
	note_terminal_commit(s, before, out.record.event.op)
	trace_record(s, out.record)
	#partial switch out.record.event.op {
	case .Reserve: hit_barrier(s, .After_Reserve)
	case .Dispatch: hit_barrier(s, .After_Dispatch)
	case .Complete: hit_barrier(s, .After_Receipt_Commit)
	}
	return .Committed, {}
}

// Freeze the bytes of one agent attempt. The repaired successor keeps the
// assembly of its reservation, the first attempt takes the projected input.
@(private)
prompt_freeze :: proc(s: ^Session, key: rs.Key, projected: string) -> (string, bool) {
	p := s.prompt
	if view, ok := rs.prompt_view(s.head); ok && view.phase == .Retried && view.successor == key {
		if p.input_key != key || p.input_n == 0 {
			return "", false
		}
		return string(p.input[:p.input_n]), true
	}
	facts, assembled, measured := prompt_measure(.None, projected, nil)
	if !measured {
		return "", false
	}
	p.input_n = copy(p.input[:], assembled)
	p.input_key = key
	p.measured = facts
	return string(p.input[:p.input_n]), true
}

// The frozen bytes still have the measured commitments and frame size.
@(private)
prompt_frozen_matches :: proc(f: st.Prompt_Observed, input: string) -> bool {
	size, ok := adapter.claude_frame_bytes(input)
	return ok && size == f.frame_bytes &&
	       prompt_commit(PROMPT_ASSEMBLY_DOMAIN, input) == f.assembly &&
	       prompt_commit(PROMPT_FRAME_DOMAIN, input) == f.frame
}

// Claim and Dispatch in one paired record. Above the sealed limit the record
// holds a local overflow and nothing may be launched.
@(private)
prompt_dispatch :: proc(s: ^Session, key: rs.Key, sample: rs.Sample, lost: bool) -> (Adv, Claim_Kind) {
	p := s.prompt
	command := rs.Command{event = {op = .Dispatch, key = key}}
	if lost || stop_wins(s, sample, lost) {
		return advance(s, sample, command, lost), .Failed
	}
	if p.input_key != key || !prompt_frozen_matches(p.measured, string(p.input[:p.input_n])) {
		return .Idle, .Denied
	}
	p.facts = p.measured
	adv := advance(s, sample, command, lost)
	p.facts = {}
	if adv != .Committed {
		return adv, .Failed
	}
	if p.measured.frame_bytes > p.host.policy.recovery.final_limit {
		return adv, .No_Launch
	}
	return adv, .Launch
}

@(private)
prompt_park_overflow :: proc(s: ^Session, key: rs.Key) -> bool {
	sample, lost := current_sample(s)
	adv := advance(s, sample, {event = {op = .Prompt_Reject, key = key}}, lost)
	return mon_adv_ok(s, adv)
}

// The pre-start ownership check of a version 5 run.
@(private)
prompt_owner_ok :: proc(s: ^Session) -> (owner_ok, binding_ok: bool) {
	h := s.prompt.host
	owner_ok = st.check_prompt_owner(&h.owner, h.token, h.stamp, h.head, h.policy.anchor) == .None

	nbuf: [18]u8
	name := prompt_dir_name(&nbuf, h.policy.header.identity.run_id)
	if !host_dir_ok(h.root_fd, h.host_fd, name, h.device) {
		return
	}
	want, built := build_binding_v5(h.policy)
	binding: [BINDING_BYTES]u8
	n, reason := read_private_file(h.host_fd, "binding", binding[:], BINDING_BYTES, h.device)
	if !built || reason != .None || n != BINDING_BYTES || binding != want {
		return
	}
	manifest_want, encoded := prompt_manifest_encode(h.policy)
	manifest: [PROMPT_MANIFEST_BYTES]u8
	mn, mr := read_private_file(h.host_fd, PROMPT_MANIFEST_NAME, manifest[:], PROMPT_MANIFEST_BYTES, h.device)
	if !encoded || mr != .None || mn != PROMPT_MANIFEST_BYTES || manifest != manifest_want {
		return
	}
	source, err := make([]u8, fr.MAX_INPUT_BYTES, s.a)
	if err != nil {
		return
	}
	defer {
		mem.zero_explicit(raw_data(source), len(source))
		delete(source, s.a)
	}
	sn, sr := read_private_file(h.host_fd, "source", source, 0, h.device)
	if sr != .None || sha256(source[:sn]) != h.policy.header.identity.definition {
		return
	}
	commitment, granted := admission_grant_commitment(s.grant)
	binding_ok = granted && commitment == h.policy.grant
	return
}

// The final issue of the consumed right. The journal is walked and the frozen
// bytes are checked first. One sample taken after both then gives stop priority
// and the turn bound, and agentpolicy resolves, issues and dispatches before the
// existing worker starts. False launches nothing.
@(private)
prompt_begin :: proc(s: ^Session, key: rs.Key, eff: fr.Effect, grant: ^fr.Grant, generation: u64) -> (^fr.Job, bool) {
	p := s.prompt
	h := p.host
	// The committed history must name these very bytes for this attempt.
	view, parked := rs.prompt_view(s.head)
	sealed := parked && view.successor == key ? h.chain.retry_assembly : h.chain.assembly
	owner_ok := st.check_prompt_owner(&h.owner, h.token, h.stamp, h.head, h.policy.anchor) == .None
	input_ok := p.input_key == key && prompt_frozen_matches(p.measured, eff.input) &&
	            p.measured.frame_bytes <= h.policy.recovery.final_limit
	if p.after_walk != nil {
		p.after_walk(p.after_walk_ctx)
	}
	// Both walks above take time. Only a sample taken after them may issue.
	sample, lost := current_sample(s)
	turn_ms, allowed := prompt_gate({
		acknowledged = sealed == p.measured.assembly,
		owner_ok = owner_ok,
		granted = grant != nil && s.has_grant,
		clock_ok = !lost,
		input_ok = input_ok,
		cancelled = sample.cancel,
		stopped = stop_wins(s, sample, lost),
		start_ms = s.header.start_ms,
		now_ms = sample.now_ms,
		deadline_ms = s.header.deadline_ms,
	})
	if !allowed {
		return nil, false
	}
	route, resolved := prompt_route(
		grant^, prompt_attempt_of(key, generation, s.token), eff.input, s.stamp.revision, turn_ms, s.has_grant,
		fr.miko_access(eff.access),
	)
	if !resolved || !prompt_issue_begin(&p.issue, route, key.attempt) {
		return nil, false
	}
	start_sink, evidence_sink := mon_sinks(s, generation, key)
	p.output_ms = 0
	job, started := fr.effect_pool_begin_evidence(s.pool, eff, grant, start_sink, evidence_sink, turn_ms)
	if !started {
		prompt_issue_finish(&p.issue, {})
	}
	return job, started
}

// Make the observed Start durable.
@(private)
prompt_start :: proc(s: ^Session) -> bool {
	live := &s.mon.live
	key := live.env.key
	sample, lost := mon_fresh_sample(s, key)
	if lost || stop_wins(s, sample, lost) {
		return true
	}
	adv := advance(s, sample, {event = {op = .Progress, key = key}}, lost)
	if !mon_adv_ok(s, adv) {
		return false
	}
	if adv == .Committed && !is_terminal(s) {
		live.start_committed = true
		live.bound.started = true
		live.next_tick_ms = mon_next_tick(s, sample.now_ms, 0)
	}
	return true
}

// Optional progress never spends the room kept for settlement.
@(private)
prompt_progress :: proc(s: ^Session, sample: rs.Sample) -> bool {
	p := s.prompt
	h := p.host
	live := &s.mon.live
	if s.stamp.revision + 1 + rc.SETTLE_RESERVE > st.PROMPT_MAX_REVISION ||
	   h.engines.cur.receipt_n + rc.SETTLE_RESERVE + 1 > rc.MAX_REQUESTS {
		live.closed = true
		live.pending_output = false
		return true
	}
	out := prompt_host_step(h, {event = {op = .Progress, key = live.env.key}}, sample.now_ms, sample.cancel, {})
	prompt_sync(s)
	if out.reason != .None {
		set_store_error(s.out, out.reason, .Validate)
		return false
	}
	if out.deny != .None {
		live.closed = true
		live.pending_output = false
		return true
	}
	if out.status == .Prepared {
		live.pending_output = false
		live.next_tick_ms = mon_next_tick(s, sample.now_ms, 0)
	}
	return true
}

// One coordinator pass over the live worker. Cancel, time loss and the deadline
// win. A stall stops and drains this attempt only.
@(private)
prompt_poll :: proc(s: ^Session) -> bool {
	p := s.prompt
	live := &s.mon.live
	if !live.active {
		return true
	}
	sample, lost := current_sample(s)
	if lost || stop_wins(s, sample, lost) {
		return mon_adv_ok(s, advance(s, sample, {event = {op = .Poll}}, lost))
	}
	if live.stopping {
		mon_drain(s, sample.now_ms)
		return true
	}
	if !live.start_committed && ring_started(&s.mon.ring, live.token) {
		return prompt_start(s)
	}
	if live.start_committed {
		mon_drain(s, sample.now_ms)
		if live.pending_output {
			p.output_ms = sample.now_ms
			if !live.closed && sample.now_ms >= live.next_tick_ms {
				return prompt_progress(s, sample)
			}
		}
	}
	for entry in rs.active_view(s.head) {
		if entry.key != live.env.key {
			continue
		}
		base := max(entry.last_progress_ms, p.output_ms)
		if sample.now_ms > base && sample.now_ms - base >= s.header.stall_ms {
			live.stopping = true
			drain := min(s.mon.policy.check_ms, PROGRESS_DRAIN_CAP_MS)
			_ = fr.effect_pool_stop_job(s.pool, live.job, live.token, drain)
		}
	}
	return true
}

// Settle the joined worker. A first clean refusal parks the ticket before any
// terminal delivery. Every other result settles it once.
@(private)
prompt_settle :: proc(s: ^Session, slot_idx: int) -> bool {
	p := s.prompt
	live := &s.mon.live
	job := s.slots[slot_idx].job
	env := s.slots[slot_idx].env
	stopped := live.stopping
	fr.effect_pool_join(s.pool, job)
	defer {
		s.slots[slot_idx].in_use = false
		s.slots[slot_idx].job = nil
	}
	scalars := job.scalars
	mapped := rp.map_job(scalars)
	verified := job.n >= 0 && job.n <= fr.MAX_TEXT_BYTES && fr.job_verified(job) && fr.text_valid(job.out[:job.n])
	prompt_issue_finish(&p.issue, scalars)
	if !live.start_committed && ring_started(&s.mon.ring, live.token) {
		if !prompt_start(s) {
			return false
		}
	}
	live.active = false
	if is_terminal(s) {
		return true
	}
	sample, lost := current_sample(s)
	refused := !stopped && live.start_committed && scalars.valid && scalars.refused
	outcome: rs.Outcome
	switch {
	case stopped:
		outcome = mapped.effects == .Unknown ? .Lost : .Timeout
	case refused:
		outcome = .Failed
	case:
		outcome = mon_outcome(mapped, verified)
		// A success without a committed Start cannot be paired.
		if outcome == .Success && !live.start_committed {
			outcome = .Internal
		}
	}
	if refused && p.host.chain.first == env.key {
		p.facts = {
			stop_refused = true, terminal_evidence = true, exited = true, joined = true, retired = true,
			cleanup_done = true, effects = st.PROMPT_EFFECTS_NONE,
		}
		adv := advance(s, sample, {event = {op = .Prompt_Reject, key = env.key}}, lost)
		p.facts = {}
		return mon_adv_ok(s, adv)
	}
	p.facts.stop_refused = refused
	payload: []u8
	if outcome == .Success {
		payload = job.out[:job.n]
	}
	adv := deliver(s, env, outcome, payload)
	p.facts = {}
	return mon_adv_ok(s, adv)
}

// Create the opted-in run and drive its one turn.
@(private)
prompt_run :: proc(s: ^Session, out: ^Report) {
	req := s.req
	if s.guard != nil {
		report_error(out, "denied")
		return
	}
	if s.qplan != nil || plan_has_question(s.plan) || !progress_plan_ok(s.plan) {
		report_error(out, "unsupported")
		return
	}
	grant := prompt_resolved_grant(req.grant)
	if !fr.grant_valid(&grant) {
		report_error(out, "denied")
		return
	}
	s.has_grant, s.grant = true, grant
	if !prompt_new(s) {
		report_error(out, "out_of_memory")
		return
	}
	if s.platform.arm != nil {
		if !s.platform.arm(s.platform.ctx) {
			report_error(out, "io")
			return
		}
		s.armed = true
	}
	now, clock := now_of(s.platform)
	boot, booted := boot_of(s.platform)
	if !clock || !booted {
		report_error(out, "clock")
		return
	}
	cfg := Prompt_Config{
		stall_s = req.progress.stall_s, max_replacements = u32(min(req.progress.replacements, u64(rc.MAX_CAP))),
		max_steps = req.max_steps, step_ceiling = req.prompt.ceiling,
		deadline_ms = req.deadline_ms, prompt_limit = req.prompt.limit,
	}
	h, reason := prompt_host_create(req.root, s.source, req.run_id, boot, now, grant, cfg, s.a)
	if reason != .None {
		set_store_error(out, reason, .Reserve)
		return
	}
	prompt_attach(s, h)
	if !make_pool(s, now, req.deadline_ms) {
		report_error(out, "out_of_memory")
		return
	}
	drive(s, out)
}

// The one explicit repair. A repeat returns history. Only the acknowledged
// reservation of this process is driven, with the assembled replacement.
@(private)
prompt_resume :: proc(s: ^Session, out: ^Report) {
	req := s.req
	if s.guard != nil || req.profile_mode || len(req.allow_model) != 0 {
		report_error(out, "unsupported")
		return
	}
	grant := prompt_resolved_grant(req.grant)
	s.has_grant, s.grant = true, grant
	if !prompt_new(s) {
		report_error(out, "out_of_memory")
		return
	}
	h, reason := prompt_host_open(req.root, req.run_id, s.a, &grant)
	if reason != .None {
		set_store_error(out, reason, .Validate)
		return
	}
	prompt_attach(s, h)

	if s.platform.snapshot == nil {
		report_error(out, "internal")
		return
	}
	snap := s.platform.snapshot(s.platform.ctx, req.prompt.retry_path, s.a)
	switch snap.status {
	case .Ok:
	case .Io:
		report_error(out, "io")
		return
	case .Limit:
		report_error(out, "limit")
		return
	case .Out_Of_Memory:
		report_error(out, "out_of_memory")
		return
	}
	defer {
		mem.zero_explicit(raw_data(snap.backing), len(snap.backing))
		delete(snap.backing, s.a)
	}
	now, clock := now_of(s.platform)
	boot, booted := boot_of(s.platform)
	if !clock || !booted || boot != h.policy.boot {
		report_error(out, "clock")
		return
	}
	sample, _ := current_sample(s)
	request := Prompt_Repair{
		id = req.prompt.retry_id, head = req.prompt.retry_head, renewal = req.prompt.renewal,
		text = string(snap.bytes), consent = req.has_grant, cancelled = sample.cancel,
		boot = boot, now_ms = now, grant = grant,
	}
	class, result, assembled := prompt_repair_into(h, request, s.prompt.input[:])
	prompt_sync(s)
	switch class {
	case .Duplicate:
		fill_view(s, out)
		return
	case .Conflict:
		report_error(out, "retry_conflict")
		return
	case .Consumed:
		report_error(out, "retry_consumed")
		return
	case .Invalid, .Fresh:
	}
	if result.reason != .None {
		set_store_error(out, result.reason, .Validate)
		return
	}
	if result.deny != .None {
		report_error(out, result.deny == .Repair ? prompt_repair_code(result.repair) : result.deny == .Facts ? "invalid_input" : "denied")
		return
	}
	if class != .Fresh || result.status != .Prepared {
		report_error(out, "stale_validate")
		return
	}
	if result.record.event.op != .Prompt_Retry {
		// Cancel or the deadline won: the safety record closed the run.
		fill_view(s, out)
		return
	}
	scratch: [fr.MAX_TEXT_BYTES]u8
	defer mem.zero_explicit(raw_data(scratch[:]), len(scratch))
	rejection := rp.Rejection.Local_Overflow
	if h.chain.rejection == .Provider_Refusal {
		rejection = .Provider_Refusal
	}
	measured, _, ok := prompt_measure(rejection, request.text, scratch[:])
	if !ok {
		report_error(out, "internal")
		return
	}
	s.prompt.measured = measured
	s.prompt.input_n = len(assembled)
	s.prompt.input_key = result.record.issued[0]
	if !make_pool(s, s.header.start_ms, s.header.deadline_ms) {
		report_error(out, "out_of_memory")
		return
	}
	drive(s, out)
}
