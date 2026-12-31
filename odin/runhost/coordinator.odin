package runhost

// Serialized proposal and publication: every ordinary transition is
// rs.prepare on the live head followed by st.append with cancel=nil
// (races linearize at the boundary sample; a signal arriving during
// publication is considered at the next boundary). Head and scratch swap
// only on a definite committed successor. advance() is the only path that
// exposes a one-use launch decision, minted from the acknowledged Dispatch.

import fpl "../flowplan"
import fr "../flowrun"
import ms "../modelswitch"
import rs "../runstate"
import st "../runstore"
import "core:mem"

@(private)
Adv :: enum u8 {
	Committed,
	Idle,
	Frozen,
	Stale,
	Error,
	Unknown,
}

@(private)
Slot_State :: struct {
	in_use: bool,
	job:    ^fr.Job,
	env:    Envelope,
	right:  Right,
}

@(private)
Clock_Ctx :: struct {
	platform: Platform,
}

@(private)
hit_barrier :: proc(s: ^Session, point: Barrier_Point) {
	if s.platform.barrier != nil {
		s.platform.barrier(s.platform.ctx, point)
	}
}

@(private)
pin_clock_sample :: proc(sample: rs.Sample, last_ms: u64) -> rs.Sample {
	pinned := sample
	pinned.now_ms = last_ms
	return pinned
}

@(private)
session_clock_now :: proc(ctx: rawptr) -> u64 {
	c := cast(^Clock_Ctx)ctx
	if c == nil {
		return fr.native_now_ms()
	}
	ms, ok := now_of(c.platform)
	if !ok {
		// Clock loss: never invent continuity. Zero fails every
		// remaining-time check against a real (positive) start.
		return 0
	}
	return ms
}

// session_clock_now for step workers, which must tell a lost clock from zero.
@(private)
session_clock_sample :: proc(ctx: rawptr) -> (u64, bool) {
	c := cast(^Clock_Ctx)ctx
	if c == nil {return 0, false}
	return now_of(c.platform)
}

@(private)
current_sample :: proc(s: ^Session) -> (sample: rs.Sample, clock_lost: bool) {
	now, ok_now := now_of(s.platform)
	boot, ok_boot := boot_of(s.platform)
	clock_lost = !ok_now || !ok_boot || boot != s.boot
	cancel := s.force_cancel
	if s.platform.signalled != nil && s.platform.signalled(s.platform.ctx) {
		cancel = true
	}
	if s.host_fd >= 0 && marker_present(s.host_fd, s.device) {
		cancel = true
	}
	return {now_ms = now, cancel = cancel}, clock_lost
}

@(private)
stop_wins :: proc(s: ^Session, sample: rs.Sample, clock_lost: bool) -> bool {
	g := rs.decide_priority(s.head.header, s.head.last_ms, rs.active_view(s.head), sample, clock_lost, false)
	return g.priority != .Proceed
}

@(private)
set_store_error :: proc(out: ^Report, reason: st.Reason, phase: st.Phase) {
	reason_s := store_reason_name(reason)
	phase_s := store_phase_name(phase)
	buf: [80]u8
	b := Builder{buf = buf[:], ok = true}
	bput(&b, reason_s)
	if phase_s != "" && phase_s != "none" {
		bput(&b, "_")
		bput(&b, phase_s)
	}
	report_error(out, string(buf[:b.n]))
}

@(private)
store_reason_name :: proc "contextless" (r: st.Reason) -> string {
	switch r {
	case .None: return "none"
	case .Invalid: return "invalid"
	case .Busy: return "busy"
	case .Ownership_Lost: return "ownership_lost"
	case .Policy: return "policy"
	case .Unsupported: return "unsupported"
	case .Missing: return "missing"
	case .Incomplete: return "incomplete"
	case .Identity_Mismatch: return "identity_mismatch"
	case .Stale: return "stale"
	case .Frozen: return "frozen"
	case .Limit: return "limit"
	case .Corrupt: return "corrupt"
	case .Missing_Result: return "missing_result"
	case .Bad_Result: return "bad_result"
	case .IO: return "io"
	case .Cancelled: return "cancelled"
	case .Unknown_Commit: return "unknown_commit"
	}
	return "internal"
}

@(private)
store_phase_name :: proc "contextless" (p: st.Phase) -> string {
	switch p {
	case .None: return "none"
	case .Acquire: return "acquire"
	case .Reserve: return "reserve"
	case .Read: return "read"
	case .Validate: return "validate"
	case .Stage: return "stage"
	case .Sync: return "sync"
	case .Select: return "select"
	case .Acknowledge: return "acknowledge"
	}
	return ""
}

@(private)
fail_store :: proc(s: ^Session, reason: st.Reason, phase: st.Phase) -> Adv {
	set_store_error(s.out, reason, phase)
	return .Error
}

// Append one prepared record. Swap head/scratch and install the successor
// only on definite success; branch on the committed event, never the
// requested operation (callers re-read the head after Committed).
@(private)
do_append :: proc(
	s: ^Session, sample: rs.Sample, command: rs.Command, record: rs.Record,
) -> (Adv, st.Commit_Result) {
	// Keep the last acknowledged cursor when an instance store moves.
	// If the move races an append already in flight, receipt publication
	// still acknowledges that append under the original owner.
	if s.instance_parent != {} && !instance_root_current(s) {
		return fail_store(s, .Ownership_Lost, .Validate), {}
	}
	// The prompt repair version pairs every record with its receipt.
	if s.prompt != nil {
		return prompt_do_append(s, sample, command, record)
	}
	prev := s.stamp
	// A monitored run publishes the evidence entry for this record, after its
	// engine image is synced, before the journal append. A failure authorizes
	// nothing and leaves only an unselected entry.
	when RUNHOST_DRIVER {
		cut_record(record)
	}
	if s.progress_on {
		if r := progress_pre_append(s, sample, record); r != .None {
			set_store_error(s.out, r, .Stage)
			return .Error, {}
		}
	}
	// Remember that the exact proposal is the Complete/Success of the pending
	// snapshot, so an uncertain commit can be resolved against it once.
	if s.pend.valid && record.event.op == .Complete && record.event.outcome == .Success && record.event.key == s.pend.env.key {
		s.pend.proposed = true
	}
	// Every journal write of a model-switch run is serialized with external
	// requests by the short lock (never held across child IO). Dispatch
	// already holds it from before its choice.
	own_lock := s.model_on && !s.locked
	if own_lock {
		if r := model_lock(s); r != .None {
			set_store_error(s.out, r, .Acquire)
			return .Error, {}
		}
	}
	when RUNHOST_DRIVER {
		cut_point("cut_before_append", cut.op, cut.attempt, cut.revision)
	}
	result, successor := st.append(
		&s.owner, s.token, s.stamp, s.head, s.binding, sample, command, record,
		result_reader, &s.result_ctx, s.scratch,
	)
	if own_lock {
		model_unlock(s)
	}
	if result.status.reason == .None {
		old_head := s.head
		s.head = s.scratch
		s.scratch = old_head
		s.stamp = successor
		trace_record(s, record)
		when RUNHOST_DRIVER {
			cut_point("cut_after_append", cut.op, cut.attempt, cut.revision)
		}
		if s.progress_on {
			if r := progress_post_append(s); r != .None {
				set_store_error(s.out, r, .Acknowledge)
				return .Error, result
			}
		}
		when RUNHOST_DRIVER {
			cut_point("cut_before_receipt", cut.op, cut.attempt, cut.revision)
		}
		if reason := publish_receipt(s); reason != .None {
			set_store_error(s.out, reason, .Acknowledge)
			return .Error, result
		}
		when RUNHOST_DRIVER {
			driver_mixed_delivery(s,record)
			if s.effective_values != nil && record.event.op == .Complete &&
			   fr.plan_node_kind(s.plan, record.event.key.ticket.step) == .Agent {
				st.probe_cut("effective_agent_receipt")
			}
			cut_point("cut_after_receipt", cut.op, cut.attempt, cut.revision)
		}
		note_terminal_commit(s, old_head.terminal.cause, record.event.op)
		switch record.event.op {
		case .Reserve: hit_barrier(s, .After_Reserve)
		case .Dispatch: hit_barrier(s, .After_Dispatch)
		case .Complete: hit_barrier(s, .After_Receipt_Commit)
		case .Park: hit_barrier(s, .After_Park)
		case .Answer_True, .Answer_False: hit_barrier(s, .After_Answer)
		case .Poll, .Progress, .Stop, .Recover, .Replace_Reserve, .Reconcile, .Loss, .Prompt_Reject, .Prompt_Retry, .Watch_Meta:
		}
		return .Committed, result
	}
	if result.status.reason == .Unknown_Commit {
		handle_unknown(s, prev, result)
		return .Unknown, result
	}
	set_store_error(s.out, result.status.reason, result.status.phase)
	return .Error, result
}

// Propose a transition from the live head and publish it. Clock loss is
// folded into the explicit recovery-fence Stop(Clock_Lost) command here so
// every proposal the store validates is exactly the recorded one.
@(private)
advance :: proc(s: ^Session, sample: rs.Sample, command_in: rs.Command, clock_lost: bool) -> Adv {
	if s.head == nil {
		report_error(s.out, "internal")
		return .Error
	}
	command := command_in
	sample_use := sample
	if clock_lost {
		// Pin the sample to the last committed time (design.md
		// coordinator step 2): a bogus observation time must never
		// reach the record, even when cancellation also applies and
		// the Cancelled guard outranks Timeout.
		sample_use = pin_clock_sample(sample_use, s.head.last_ms)
		if command.event.op != .Stop {
			command = {event = {op = .Stop, reason = .Clock_Lost}}
		}
	}
	decision := rs.prepare(s.head, s.plan, s.identity, s.head.revision, sample_use, command, s.scratch)
	restate_refusal(s, sample_use, &command, &decision)
	switch decision.status {
	case .Idle:
		return .Idle
	case .Frozen:
		return .Frozen
	case .Stale:
		return .Stale
	case .Rejected_Identity:
		report_error(s.out, "identity_mismatch_validate")
		return .Error
	case .Rejected_Revision:
		report_error(s.out, "stale_validate")
		return .Error
	case .Invalid:
		return .Stale
	case .Prepared:
	}
	record := decision.record
	command_use := command
	// Stage winning agent bytes before append; on a post-staging stop,
	// re-propose Poll/Stop with empty payload and leave the blob inert.
	// Gate on the canonical record event, never the requested
	// operation: when cancellation, expiry or clock loss wins inside
	// rs.prepare the record is Stop/Poll with zeroed outputs, and
	// staging must not run at all.
	// An agent success, a command success and the report of a failed command
	// all name result bytes, by the one rule replay uses too.
	ref, needed, shaped := rs.record_payload(s.plan, s.head.header, record)
	if !shaped {
		report_error(s.out, "internal_validate")
		return .Error
	}
	if needed {
		if ref.size == 0 || ref.hash == ([32]u8{}) {
			report_error(s.out, "internal_validate")
			return .Error
		}
		when RUNHOST_DRIVER {
			ticket := record.event.key.ticket
			if s.plan.steps[ticket.step].dependencies || ticket.wave != 0 && s.head.scheduler.wave.dependencies {
				cut_point("cut_before_result_sync", cut_op_name(record.event.op), record.event.key.attempt, record.revision)
			}
		}
		if r := stage_result(&s.result_ctx, record.event.key, ref, command.payload); r != .None {
			set_store_error(s.out, r, .Stage)
			return .Error
		}
		hit_barrier(s, .After_Result_Sync)
		sample2, lost2 := current_sample(s)
		if lost2 {
			// Pin before any proposal: with cancellation also sampled,
			// rs.prepare's Cancelled guard would otherwise record the
			// untrusted now_ms instead of the last committed time.
			sample2 = pin_clock_sample(sample2, s.head.last_ms)
		}
		if s.is_native && !stop_wins(s, sample2, lost2) &&
		   !native_dispatch_allowed(s, record.event.key.ticket.step) {
			command_use = {event = {op = .Complete, key = record.event.key, outcome = .Lost}}
			revoked := rs.prepare(s.head, s.plan, s.identity, s.head.revision, sample2, command_use, s.scratch)
			if revoked.status != .Prepared {report_error(s.out, "internal_validate"); return .Error}
			adv, _ := do_append(s, sample2, command_use, revoked.record)
			return adv
		}
		if stop_wins(s, sample2, lost2) {
			cmd2: rs.Command
			if lost2 {
				cmd2 = {event = {op = .Stop, reason = .Clock_Lost}}
			} else {
				cmd2 = {event = {op = .Poll}}
			}
			dec2 := rs.prepare(s.head, s.plan, s.identity, s.head.revision, sample2, cmd2, s.scratch)
			if dec2.status == .Prepared {
				adv, _ := do_append(s, sample2, cmd2, dec2.record)
				return adv
			}
			if dec2.status == .Idle {
				return .Idle
			}
			report_error(s.out, "internal_validate")
			return .Error
		}
	}
	adv, _ := do_append(s, sample_use, command_use, record)
	return adv
}

// Settlement path for native workers (and package tests). A reply that does
// not match the spent right, slot generation, key and dispatch revision of
// a still-Dispatched entry is stale and changes nothing.
@(private)
deliver :: proc(s: ^Session, env: Envelope, outcome: rs.Outcome, data: []u8) -> Adv {
	when RUNHOST_DRIVER {
		driver_inject_replies(s, env, outcome, data)
	}
	for slot in &s.slots {
		if !slot.in_use || slot.env.slot_generation != env.slot_generation {
			continue
		}
		view := Slot {
			generation = slot.env.slot_generation,
			owner_token = slot.env.owner_token,
			right = slot.right,
			reply_outstanding = true,
			in_use = true,
		}
		if !matches_reply(view, rs.active_view(s.head), env) {
			return .Stale
		}
		outcome, data := outcome, data
		t := env.key.ticket
		if outcome == .Success && t.wave != 0 && s.head.mixed.source.ticket.serial != 0 {
			d := s.head.mixed.dispatch[t.item]
			job := slot.job
			if job == nil || d.key != env.key || d.input != ref_of(transmute([]u8)job.eff.input) {
				outcome, data = .Lost, nil
			} else if !rs.mixed_output_valid(s.head,s.plan,env.key,data) {
				outcome, data = .Failed, nil
			} else if t.item == 1 && !mixed_child_result(s,d,transmute([]u8)job.eff.input,data,true) {
				outcome, data = .Lost, nil
			}
		}
		sample, lost := current_sample(s)
		cmd := rs.Command{event = {op = .Complete, key = env.key, outcome = outcome}}
		// A failed command also hands over its report.
		if outcome == .Success || outcome == .Failed && fr.kind_traits(fr.plan_node_kind(s.plan, env.key.ticket.step)).evidence {
			cmd.payload = data
		}
		return advance(s, sample, cmd, lost)
	}
	return .Stale
}

@(private)
fill_view :: proc(s: ^Session, out: ^Report) {
	v: View
	v.identity = s.head.header.identity
	v.revision = s.head.revision
	v.digest = s.stamp.digest
	v.used = s.head.scheduler.used
	v.highest_attempt = s.head.highest_attempt
	// Only a committed pin on a new-version binding reports plan fields; a
	// legacy store keeps its pre-change status bytes.
	if s.admitted.has && s.has_pin {
		v.has_plan = true
		v.plan_revision = s.admitted.revision
		v.plan_instance = s.admitted.instance
		if s.is_catalog {
			v.has_snapshot = true
			v.snapshot = s.cat_snap
			v.snapshot_n = s.cat_snap_n
		}
	}
	act := rs.active_view(s.head)
	v.active_count = min(len(act), len(v.active))
	for i in 0 ..< v.active_count {
		v.active[i] = act[i]
	}
	for i in 0 ..< int(s.head.scheduler.used) {
		if i >= len(s.head.receipts) {
			break
		}
		r := s.head.receipts[i]
		if r.disposition == .Absent || r.ticket.serial != u32(i + 1) {
			continue
		}
		if v.receipt_count < len(v.receipts) {
			v.receipts[v.receipt_count] = r
			v.receipt_count += 1
		}
	}
	if reason := fill_command_failures(s, &v); reason != .None {
		set_store_error(out, reason, .Validate)
		return
	}
	term, has := rs.terminal_view(s.head)
	v.terminal = term
	v.has_terminal = has
	if q, pending := rs.pending_question(s.head, s.plan); pending {
		v.has_pending = true
		v.pending_key = q.key
		v.pending_revision = q.revision
		v.pending_prompt_len = min(len(q.prompt), len(v.pending_prompt))
		copy(v.pending_prompt[:v.pending_prompt_len], q.prompt)
	}
	if s.contract == .V2 && !fill_pending(s, &v, out) {
		return
	}
	// Review runs have no level: the controller protocol carries none.
	plan := s.plan if s.plan != nil else s.window_plan
	if s.review == nil && plan != nil {
		kind, _ := binding_class(s.binding_bytes[:])
		http := s.typed != nil || kind == .Http || catalog_binding_kind(s.binding_bytes[:]) == .Http
		v.agent_access_n = render_agent_access(v.agent_access[:], plan, http)
	}
	if !fill_calls(s, &v, out) {return}
	out.view = v
	out.kind = .View_Report
}

@(private)
Pending_Observer :: struct {
	want:   [MAX_PENDING]u64,
	digest: [MAX_PENDING]st.Digest,
	found:  [MAX_PENDING]bool,
	count:  int,
}

@(private)
observe_pending :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
	o := cast(^Pending_Observer)ctx
	for i in 0 ..< o.count {
		if o.want[i] == revision && record != nil && record.event.op == .Dispatch {
			o.digest[i] = digest
			o.found[i] = true
		}
	}
}

// Version two view data. The pending list comes from the journal alone, and
// each Dispatch chain digest comes from rereading the selected image. A run
// whose dispatch frame cannot be proved is reported as corrupt, never as
// partial pending evidence. Nothing is written.
@(private)
fill_pending :: proc(s: ^Session, v: ^View, out: ^Report) -> bool {
	v.v2 = true
	v.paused = rs.project(s.head) == .Paused_Uncertain && s.head.terminal.cause == .None
	header_digest, hok := st.head_header_digest(s.head)
	if !hok {
		set_store_error(out, .Unsupported, .Validate)
		return false
	}
	list: [MAX_PENDING]rs.Pending
	total := rs.pending(s.head, header_digest, list[:])
	if total > MAX_PENDING {
		set_store_error(out, .Limit, .Validate)
		return false
	}
	if total == 0 {
		return true
	}
	obs := Pending_Observer{count = total}
	for i in 0 ..< total {
		obs.want[i] = list[i].dispatch_revision
	}
	_, summary, status := st.committed(s.root_fd, s.identity.run_id, nil, nil, observe_pending, &obs)
	if status.reason != .None {
		set_store_error(out, status.reason, status.phase)
		return false
	}
	if summary.identity != s.identity || summary.revision != s.head.revision || summary.digest != s.stamp.digest {
		set_store_error(out, .Stale, .Validate)
		return false
	}
	for i in 0 ..< total {
		if !obs.found[i] {
			set_store_error(out, .Corrupt, .Validate)
			return false
		}
		v.pending[i] = {item = list[i], digest = obs.digest[i]}
	}
	v.pending_count = total
	return true
}

// A dispatched entry that no live slot of this coordinator holds has no
// launch right here. After takeover or a lost effect it stays uncertain.
@(private)
has_orphan_dispatch :: proc(s: ^Session) -> bool {
	for entry in rs.active_view(s.head) {
		if entry.phase != .Dispatched {
			continue
		}
		held := false
		for slot in s.slots {
			if slot.in_use && slot.env.key == entry.key && slot.env.dispatch_revision == entry.dispatch_revision {
				held = true
			}
		}
		if !held {
			return true
		}
	}
	return false
}

// Stop every child, discard unsettled slots and report the paused view. No
// Complete, Poll or Reserve is committed, so the journal still holds the
// open Dispatch frames and the next owner projects the same pause.
@(private)
pause_and_report :: proc(s: ^Session, out: ^Report) {
	drain_slots(s)
	fill_view(s, out)
}

// Commit the explicit live Loss event for one dispatched key. A winning stop
// still freezes its own cause inside the transition, so no precedence is lost.
@(private)
lose :: proc(s: ^Session, key: rs.Key) -> Adv {
	sample, clock_lost := current_sample(s)
	return advance(s, sample, {event = {op = .Loss, key = key, outcome = .Lost}}, clock_lost)
}

// The result of one version two effect is lost and its issuance cannot be
// excluded. Record the loss, then stop and join every other child in ticket
// serial order before anything is released. A sibling with verified evidence
// settles normally and every other sibling gets its own Loss event, so no
// result is invented and none is retried. Definite failures and a proven
// nonlaunch never come through here. They keep their Complete outcomes.
@(private)
lose_and_pause :: proc(s: ^Session, first: rs.Key, out: ^Report) {
	if s.pool != nil {
		fr.effect_pool_request_stop(s.pool)
	}
	adv := lose(s, first)
	if adv == .Error || adv == .Unknown {
		drain_slots(s)
		return
	}
	for {
		idx := -1
		for i in 0 ..< len(s.slots) {
			if !s.slots[i].in_use {
				continue
			}
			if idx < 0 || s.slots[i].env.key.ticket.serial < s.slots[idx].env.key.ticket.serial {
				idx = i
			}
		}
		if idx < 0 {
			break
		}
		env := s.slots[idx].env
		job := s.slots[idx].job
		fr.effect_pool_join(s.pool, job)
		data: []u8
		verified := false
		if job != nil && job.n >= 0 && job.n <= fr.result_limit(job.eff.kind, job.eff.ticket.wave) {
			data = job.out[:job.n]
			verified = fr.job_verified(job) && fr.result_valid(job.eff.kind, job.eff.ticket.wave, data)
		}
		sibling := Adv.Stale
		if !is_terminal(s) {
			if verified {
				sibling = deliver(s, env, .Success, data)
			}
			if sibling == .Stale && !is_terminal(s) {
				sibling = lose(s, env.key)
			}
		}
		s.slots[idx].in_use = false
		s.slots[idx].job = nil
		if sibling == .Error || sibling == .Unknown {
			drain_slots(s)
			return
		}
	}
	pause_and_report(s, out)
}

@(private)
drain_slots :: proc(s: ^Session) {
	if s.pool != nil {
		fr.effect_pool_request_stop(s.pool)
		fr.effect_pool_drain(s.pool)
	}
	for &slot in &s.slots {
		slot.in_use = false
		slot.job = nil
	}
}

@(private)
handle_unknown :: proc(s: ^Session, prev: st.Stamp, result: st.Commit_Result) {
	out := s.out
	out.has_unknown = true
	out.unknown_id = s.identity.run_id
	out.unknown_has_prev = prev.revision != 0
	out.unknown_prev_rev = prev.revision
	out.unknown_prev_digest = prev.digest
	out.unknown_prop_rev = result.revision
	out.unknown_prop_digest = result.digest
	out.has_resolution = false
	report_error(out, "unknown_commit")
	defer {
		// An unresolved or non-matching commit never leaves a pending snapshot.
		if out.has_resolution == false {
			http_resolved(s, false)
		}
	}
	if s.pool != nil {
		fr.effect_pool_request_stop(s.pool)
		fr.effect_pool_drain(s.pool)
		for &slot in &s.slots {
			slot.in_use = false
			slot.job = nil
		}
	}
	if s.owner_live {
		_ = session_close_owner(s)
		s.owner = {}
		s.token = 0
	}
	// Reacquire exactly once and resolve from metadata; never launch.
	s.owner = {}
	tok, ist := st.acquire(&s.owner, s.root_fd, s.device, s.inode)
	if ist.reason != .None {
		return
	}
	s.token = tok
	s.owner_live = true
	session_arm_owner(s)
	if prev.revision == 0 {
		resolution, _ := st.resolve_initial(&s.owner, tok, s.identity, result.digest)
		out.unknown_resolution = resolution
		out.has_resolution = true
	} else {
		resolution, _ := st.resolve(
			&s.owner, tok, s.identity,
			prev.revision, prev.digest, result.revision, result.digest,
		)
		out.unknown_resolution = resolution
		out.has_resolution = true
		http_resolved(s, resolution == .Selected)
	}
}

@(private)
recheck_binding :: proc(s: ^Session) -> bool {
	if s.host_fd < 0 || s.root_fd < 0 {
		return false
	}
	// The pinned h-IDHEX descriptor itself must still be the exact
	// private directory named under the root (mode/UID/device/ACL/name).
	idname := id_hex(s.identity.run_id)
	hname_arr: [18]u8
	copy(hname_arr[:2], "h-")
	copy(hname_arr[2:], idname[:])
	if !host_dir_ok(s.root_fd, s.host_fd, string(hname_arr[:]), s.device) {
		return false
	}
	buf: [BINDING_BYTES]u8
	n, reason := read_private_file(s.host_fd, "binding", buf[:], BINDING_BYTES, s.device)
	if reason != .None || n != BINDING_BYTES {
		return false
	}
	for b, i in buf {
		if b != s.binding_bytes[i] {
			return false
		}
	}
	// The frozen source and instance pin must still match the admitted pair.
	return recheck_plan_material(s)
}

@(private)
next_generation :: proc(s: ^Session) -> (u64, bool) {
	if s.next_gen == max(u64) {
		return 0, false
	}
	s.next_gen += 1
	return s.next_gen, true
}

@(private)
is_terminal :: proc(s: ^Session) -> bool {
	return s.head != nil && s.head.terminal.cause != .None
}

// The coordinator loop. Serves recovered Reserved entries first, reserves
// while capacity permits, commits Dispatch before any start, and settles
// workers through deliver() with their captured envelopes.
@(private)
drive :: proc(s: ^Session, out: ^Report) {
	for {
		if out.kind == .Error {
			return
		}
		if is_terminal(s) {
			fill_view(s, out)
			return
		}
		// A parked question holds the only reservation: report it and stop.
		// No worker is live and no launch right exists in this state.
		if rs.wait_is_pending(s.head) {
			fill_view(s, out)
			return
		}
		// A parked rejection ends the turn. Only an explicit repair continues.
		if s.prompt != nil && prompt_parked(s) {
			fill_view(s, out)
			return
		}
		// Settle a ready worker before filling further slots.
		if job := fr.effect_pool_take_ready(s.pool); job != nil {
			slot_idx := -1
			for i in 0 ..< len(s.slots) {
				if s.slots[i].in_use && s.slots[i].job == job {
					slot_idx = i
					break
				}
			}
			if slot_idx < 0 {
				// An envelope we never captured is rejected wholesale.
				fr.effect_pool_join(s.pool, job)
				continue
			}
			if s.progress_on && s.mon.live.active && s.mon.live.job == job {
				// The monitored worker is joined, confirmed and settled by the
				// progress bridge. It never takes the legacy path.
				if !mon_settle(s, slot_idx) {
					return
				}
				continue
			}
			if s.prompt != nil && s.mon.live.active && s.mon.live.job == job {
				if !prompt_settle(s, slot_idx) {
					return
				}
				continue
			}
			env := s.slots[slot_idx].env
			fr.effect_pool_join(s.pool, job)
			when RUNHOST_DRIVER {
				if frame := s.calls.frame; frame != nil && frame.mixed.generation != 0 && job.eff.kind == .Plugin {
					call_cut("mixed_child_joined")
				}
			}
			data: []u8
			verified := false
			if job.n >= 0 && job.n <= fr.result_limit(job.eff.kind, job.eff.ticket.wave) {
				data = job.out[:job.n]
				verified = fr.job_verified(job) && fr.result_valid(job.eff.kind, job.eff.ticket.wave, data)
			}
			if s.is_native && job.eff.kind == .Plugin &&
			   (!native_dispatch_allowed(s, env.key.ticket.step) || fr.effect_pool_stopped(s.pool)) {
				verified, data = false, nil
			}
			// Service failures carry only a host-owned classification. If
			// authority has since changed, preserve the proven failure while
			// dropping its payload at the publication check above.
			service_failure := s.native_grant.service != nil && job.eff.kind == .Plugin && job.command_failed
			if !verified && s.contract == .V2 && !job.nonlaunch && !service_failure {
				// Version two never freezes a lost effect as Ambiguous. An
				// explicit Loss event is committed, children drain and the
				// run reports as paused for operator reconciliation.
				s.slots[slot_idx].in_use = false
				s.slots[slot_idx].job = nil
				lose_and_pause(s, env.key, out)
				return
			}
			outcome := rs.Outcome.Lost
			if job.nonlaunch {
				outcome = .Internal // proven nonlaunch stays a definite Complete
			}
			if timeout := effective_timeout_outcome(s, job); timeout != .None {outcome = timeout}
			payload: []u8
			if verified {
				outcome = .Success
				payload = data
			}
			if fr.kind_traits(job.eff.kind).recorded && job.eff.kind != .Agent {
				switch {
				case job.status == .Cancelled:
					outcome = .Cancelled // the coordinator's cancel sample decides
				case service_failure || job.command_failed && fr.text_valid(data):
					outcome = .Failed
					payload = data
				}
			}
			// A typed HTTP success keeps a private checked usage copy, taken after
			// the join and before the slot or the job can be reused. It reaches the
			// collector only after the exact committed success is proven below.
			if s.http_on && verified {
				if snap, snap_ok := fr.job_usage_copy(job, env.key.ticket); snap_ok {
					s.pend = {valid = true, env = env, snap = snap, ref = ref_of(data)}
				}
			}
			adv := deliver(s, env, outcome, payload)
			if s.pend.valid && adv == .Committed {
				http_collect(s)
			}
			s.pend = {}
			s.slots[slot_idx].in_use = false
			s.slots[slot_idx].job = nil
			if adv == .Error || adv == .Unknown {
				return
			}
			continue
		}
		// Paused scheduling gate. No reserve, dispatch, poll or substitution
		// runs while an open dispatch has no live right in this coordinator.
		if s.contract == .V2 && has_orphan_dispatch(s) {
			pause_and_report(s, out)
			return
		}
		act := rs.active_view(s.head)
		reserved_key: rs.Key
		has_reserved := false
		has_dispatched := false
		for entry in act {
			if entry.phase == .Reserved && !has_reserved {
				reserved_key = entry.key
				has_reserved = true
			}
			if entry.phase == .Dispatched {
				has_dispatched = true
			}
		}
		if has_reserved {
			if rs.park_due(s.head, s.plan, reserved_key) {
				if !park_one(s, reserved_key, out) {
					return
				}
				continue
			}
			if !dispatch_one(s, reserved_key, out) {
				return
			}
			continue
		}
		if has_dispatched {
			// A monitored worker is sampled before anything else is reserved.
			if s.progress_on {
				if !mon_poll(s) {
					return
				}
				if is_terminal(s) {
					continue
				}
			}
			if s.prompt != nil {
				if !prompt_poll(s) {
					return
				}
				if is_terminal(s) || prompt_parked(s) {
					continue
				}
			}
			// Reserve while capacity permits (a fanout batch may still
			// open its next item beside a live sibling) before polling.
			rsample, rlost := current_sample(s)
			radv := advance(s, rsample, {event = {op = .Reserve}}, rlost)
			if radv == .Committed {
				continue
			}
			if radv == .Error || radv == .Unknown {
				return
			}
			sample, lost := current_sample(s)
			cmd := rs.Command{event = {op = .Poll}}
			adv := advance(s, sample, cmd, lost)
			if adv == .Error || adv == .Unknown || adv == .Stale {
				if out.kind != .Error {
					report_error(out, "internal")
				}
				return
			}
			if adv == .Committed && is_terminal(s) {
				continue
			}
			when RUNHOST_DRIVER {
				if s.effective_values != nil && !s.effective_wait_probed {
					s.effective_wait_probed = true
					st.probe_cut("effective_wait")
				}
				if s.progress_on && s.mon.live.active {
					cut_point("cut_live_wait", "-", s.mon.live.env.key.attempt, s.head.revision)
				}
			}
			if s.platform.wait_ms != nil {
				s.platform.wait_ms(s.platform.ctx, 20)
			}
			continue
		}
		// No active work and not terminal: reserve the next ticket. An Idle
		// reserve on a live head is a defect, stopped as Internal.
		sample, lost := current_sample(s)
		adv := advance(s, sample, {event = {op = .Reserve}}, lost)
		if adv == .Committed {
			continue
		}
		if adv == .Idle {
			sample2, lost2 := current_sample(s)
			stop_adv := advance(s, sample2, {event = {op = .Stop, reason = .Internal}}, lost2)
			if stop_adv == .Error || stop_adv == .Unknown {return}
			if is_terminal(s) {
				fill_view(s, out)
				return
			}
			if out.kind != .Error {
				report_error(out, "internal")
			}
			return
		}
		if adv == .Frozen && is_terminal(s) {
			fill_view(s, out)
			return
		}
		if out.kind != .Error {
			report_error(out, "internal")
		}
		return
	}
	_ = mem.zero_explicit
}

// Commit Dispatch for one Reserved key and, only by consuming the minted
// Right, carry out that one effect. Returns false when execution must stop.
@(private)
dispatch_one :: proc(s: ^Session, key: rs.Key, out: ^Report) -> bool {
	kind, input, ok := rs.reservation_input(s.head, s.plan, key)
	if !ok {
		report_error(out, "internal")
		return false
	}
	// Agents receive the flowplan projection of the exact ticket step and the
	// reconstructed incoming bytes. Nonagents keep the raw input. A projection
	// failure aborts before Dispatch is proposed, so nothing launches.
	input_n := 0
	// A prompt repair reopen holds no projection: the repair replaces the input.
	// Commands and data steps take the same projection as their input.
	if s.is_native && kind == .Plugin {
		// Native's recorded-slot encoding has Plugin's input bit. Its actual
		// operands are the immutable typed record at the ticket's step.
		if _, _, native := native_view_at(s, key.ticket.step); !native {
			report_error(out, "internal")
			return false
		}
	} else if fr.kind_traits(kind).input && s.qplan == nil && (s.prompt == nil || s.admitted.has) {
		pn, pok := project_into(&s.admitted.handle, fpl.Step_Index(key.ticket.step), input, s.input_copy[:])
		if !pok {
			report_error(out, "internal")
			return false
		}
		input_n = pn
	} else {
		if len(input) > len(s.input_copy) {
			report_error(out, "internal")
			return false
		}
		input_n = copy(s.input_copy[:], input)
	}
	input_copy := string(s.input_copy[:input_n])
	prompted := s.prompt != nil && kind == .Agent
	if prompted {
		frozen, frozen_ok := prompt_freeze(s, key, input_copy)
		if !frozen_ok {
			report_error(out, "invalid_input")
			return false
		}
		input_copy = frozen
	}
	// A typed HTTP attempt is refused before Dispatch is proposed unless the
	// actual prompt, ids, slot and checked successors are all admissible.
	http_agent := kind == .Agent && s.typed != nil
	if http_agent && !http_preflight(s, key, input_copy) {
		report_error(out, "denied")
		return false
	}
	// Model choice is decided under the short lock before the Dispatch is
	// sampled and proposed, and frozen for this key through join. A request
	// anchored at or after the Dispatch revision can never alter it.
	switched := s.model_on && kind == .Agent && s.has_grant
	chosen := ms.Target.Base
	dispatch_rev := s.head.revision + 1
	model_locked := false
	defer if model_locked {
		model_unlock(s)
	}
	if switched {
		if r := model_lock(s); r != .None {
			set_store_error(out, r, .Acquire)
			return false
		}
		model_locked = true
		if r := model_load(s); r != .None {
			set_store_error(out, r, .Validate)
			return false
		}
		chosen = ms.choose(s.hist, key.ticket.step, dispatch_rev)
	}
	when RUNHOST_DRIVER {
		if s.progress_on && kind == .Agent {
			cut_point("cut_pre_claim", "-", key.attempt, s.head.revision)
		}
	}
	sample, lost := current_sample(s)
	// A monitored agent turn claims in the engine and dispatches in one record.
	// Without a grant (safety-only resume) the legacy dispatch withholds the start.
	monitored := s.progress_on && kind == .Agent && s.has_grant
	claim := Claim_Kind.Launch
	adv: Adv
	if monitored {
		adv, claim = mon_dispatch(s, key, input_copy, sample, lost)
	} else if prompted {
		adv, claim = prompt_dispatch(s, key, sample, lost)
	} else {
		adv = advance(s, sample, {event = {op = .Dispatch, key = key}}, lost)
	}
	if adv == .Error || adv == .Unknown {
		return false
	}
	if is_terminal(s) {
		return true // the wait loop reports the terminal view
	}
	if claim == .Denied {
		// A denied claim commits nothing and mints no right. The run stops.
		sample_d, lost_d := current_sample(s)
		stop_adv := advance(s, sample_d, {event = {op = .Stop, reason = .Internal}}, lost_d)
		if stop_adv == .Error || stop_adv == .Unknown {
			return false
		}
		if !is_terminal(s) {
			report_error(out, "internal")
			return false
		}
		return true
	}
	if adv != .Committed || claim == .Failed {
		report_error(out, "internal")
		return false
	}
	if claim == .No_Launch && prompted {
		// Local overflow: park the ticket before any terminal delivery.
		return prompt_park_overflow(s, key)
	}
	if claim == .No_Launch {
		// Local overflow: the claim is recorded and nothing is ever launched.
		sample_f, lost_f := current_sample(s)
		fadv := advance(s, sample_f, {event = {op = .Complete, key = key, outcome = .Failed}}, lost_f)
		return fadv != .Error && fadv != .Unknown
	}
	// Locate the live Dispatched entry at this dispatch revision.
	entry: rs.Active
	found := false
	for e in rs.active_view(s.head) {
		if e.key == key && e.phase == .Dispatched {
			entry = e
			found = true
			break
		}
	}
	if !found {
		report_error(out, "internal")
		return false
	}
	// The committed revision must be exactly the proposed successor.
	if http_agent && entry.dispatch_revision != dispatch_rev {
		report_error(out, "internal")
		return false
	}
	slot_idx := -1
	for i in 0 ..< len(s.slots) {
		if !s.slots[i].in_use {
			slot_idx = i
			break
		}
	}
	if slot_idx < 0 {
		report_error(out, "internal")
		return false
	}
	gen, gen_ok := next_generation(s)
	if !gen_ok {
		report_error(out, "limit")
		return false
	}
	right := Right {
		key = key,
		owner_token = s.token,
		slot_generation = gen,
		dispatch_revision = entry.dispatch_revision,
		present = true,
	}
	// Slot capture: the chosen grant must still match its sealed fingerprint
	// before the right can be consumed. The lock is released before any
	// start; it is never held across child IO.
	grant_ok := true
	chosen_grant: ^fr.Grant
	if switched {
		if entry.dispatch_revision != dispatch_rev {
			report_error(out, "internal")
			return false
		}
		if s.profile_on {
			// Frozen under the lock for this key: the catalog slot's grant,
			// rechecked (path, private root, executable content, fingerprint)
			// against the sealed manifest. A slot outside the catalog fails.
			slot := int(chosen)
			grant_ok = slot < int(s.pmanifest.catalog.count) && profile_slot_ok(&s.pmanifest, &s.pgrants, slot)
			if grant_ok {
				chosen_grant = &s.pfr[slot]
			} else {
				chosen_grant = &s.grant
			}
		} else {
			chosen_grant = &s.grant
			if chosen == .Alternate {
				chosen_grant = &s.alt_grant
			}
			grant_ok = grant_fingerprint(true, chosen_grant^) == manifest_fp(&s.manifest, chosen)
		}
	}
	if model_locked {
		model_unlock(s)
		model_locked = false
	}
	// Pre-start ownership: inspect against the stamp and compare heads,
	// recheck the root binding, then resample immediately before consuming.
	owner_ok, binding_ok: bool
	if s.prompt != nil {
		owner_ok, binding_ok = prompt_owner_ok(s)
	} else {
		summary, ist := st.inspect(&s.owner, s.token, s.identity, s.stamp.revision, s.stamp.digest)
		owner_ok = ist.reason == .None && st.compare_head(s.stamp, summary) == .None &&
			summary.revision == s.head.revision
		binding_ok = recheck_binding(s)
	}
	when RUNHOST_DRIVER {
		if monitored {
			cut_point("cut_before_consume", "-", key.attempt, s.head.revision)
		}
	}
	slot_grant := chosen_grant if chosen_grant != nil else &s.grant
	effective_grant_ok := kind != .Agent || effective_grant_matches(s.effective_values, slot_grant)
	sample2, lost2 := current_sample(s)
	_, rem_ok := fr.remaining_ms(s.head.header.start_ms, sample2.now_ms, s.head.header.deadline_ms)
	rem_ok = rem_ok && sample2.now_ms >= s.head.last_ms
	has_auth := step_authority(s, kind, key.ticket.step, s.has_grant && fr.grant_valid(&s.grant) &&
		grant_ok && effective_grant_ok)
	if http_agent {
		// No legacy grant ever stands in for HTTP authority.
		has_auth = s.http_on && s.http != nil && !s.has_grant && http_prompt_ok(input_copy) &&
			s.typed.ctx.revoke.revoked != nil && !s.typed.ctx.revoke.revoked(s.typed.ctx.revoke.ctx) &&
			!http_clock_revoked(&s.http_clock)
	}
	if key.ticket.wave != 0 && s.head.mixed.source.ticket.serial != 0 {
		d := s.head.mixed.dispatch[key.ticket.item]
		has_auth = has_auth && d.key == key && d.dispatch_revision == entry.dispatch_revision &&
			d.input == ref_of(transmute([]u8)input_copy)
	}
	obs := Start_Observation {
		live_key = key,
		has_live = true,
		dispatch_revision = entry.dispatch_revision,
		owner_ok = owner_ok && binding_ok,
		has_authority = has_auth,
		cancelled = sample2.cancel,
		clock_ok = !lost2,
		remaining_ok = rem_ok,
		terminal = is_terminal(s),
	}
	if !consume_start(&right, obs) {
		if !owner_ok || !binding_ok {
			set_store_error(out, .Ownership_Lost, .Validate)
			return false
		}
		// Withheld (design.md coordinator step 5): commit Poll, or
		// Stop(Clock_Lost) on clock loss, from the exact refusing
		// sample (never a re-sample, which could clear a transient
		// clock loss) before any further Reserve. If that sampled
		// proposal does not freeze a terminal decision, fail closed
		// instead of spinning or reserving ahead of the stop.
		cmd_w: rs.Command
		if lost2 {
			cmd_w = {event = {op = .Stop, reason = .Clock_Lost}}
		} else {
			cmd_w = {event = {op = .Poll}}
		}
		adv_w := advance(s, sample2, cmd_w, lost2)
		if adv_w == .Error || adv_w == .Unknown {
			return false
		}
		if !is_terminal(s) {
			report_error(out, "internal")
			return false
		}
		return true
	}
	if !fr.kind_traits(kind).recorded {
		outcome := rs.Outcome.Success
		if kind == .Fail {
			outcome = .Failed
		}
		sample3, lost3 := current_sample(s)
		adv2 := advance(s, sample3, {event = {op = .Complete, key = key, outcome = outcome}}, lost3)
		if adv2 == .Error || adv2 == .Unknown {
			return false
		}
		return true
	}
	eff := fr.Effect {
		ticket = key.ticket,
		kind = kind,
		step_id = fr.plan_step_id(s.plan, key.ticket.step),
		node_id = fr.plan_node_id(s.plan, key.ticket.step),
		input = input_copy,
		access = effect_access(s.rule, s.plan, key.ticket.step),
	}
	grantp: ^fr.Grant
	if s.has_grant {
		grantp = &s.grant
	}
	if chosen_grant != nil {
		grantp = chosen_grant
	}
	job: ^fr.Job
	started: bool
	if prompted {
		job, started = prompt_begin(s, key, eff, grantp, gen)
	} else if monitored {
		// Fresh token and fresh evidence ring for exactly this attempt. Only the
		// one worker is started, the pool itself is never stopped for it.
		when RUNHOST_DRIVER {
			cut_point("cut_before_start", "-", key.attempt, s.head.revision)
		}
		start_sink, evidence_sink := mon_sinks(s, gen, key)
		job, started = fr.effect_pool_begin_evidence(s.pool, eff, grantp, start_sink, evidence_sink)
	} else if http_agent {
		bind := fr.Turn_Bind {
			slot_generation   = gen,
			attempt_ordinal   = key.attempt,
			dispatch_revision = entry.dispatch_revision,
			clock             = {ctx = &s.http_clock, now_ms = http_clock_now},
			revoke            = {ctx = &s.http_clock, revoked = http_clock_revoked},
		}
		job, started = fr.effect_pool_begin_turn(s.pool, eff, s.http, bind)
	} else if fr.kind_traits(kind).recorded && kind != .Agent {
		// The slot keeps the request stable until the job is joined.
		if w, ready := step_worker(s, slot_idx, kind, key); ready {
			when RUNHOST_DRIVER {
				if kind == .Plugin && s.is_native && s.native_grant.service != nil {
					cut_point("cut_native_prepared", "dispatch", key.attempt, entry.dispatch_revision)
				}
			}
			job, started = fr.effect_pool_begin_command(s.pool, eff, w)
		}
	} else {
		job, started = fr.effect_pool_begin(s.pool, eff, grantp)
	}
	when RUNHOST_DRIVER {
		if started && kind == .Data && key.ticket.wave == 0 {
			driver_mixed_data_start(s,key)
		}
	}
	if !started {
		// A definite no-start consumes the ticket as Internal, never retried.
		sample3, lost3 := current_sample(s)
		adv2 := advance(s, sample3, {event = {op = .Complete, key = key, outcome = .Internal}}, lost3)
		if adv2 == .Error || adv2 == .Unknown {
			return false
		}
		return true
	}
	s.slots[slot_idx] = Slot_State {
		in_use = true,
		job = job,
		env = {
			slot_generation = gen,
			owner_token = s.token,
			key = key,
			dispatch_revision = entry.dispatch_revision,
		},
		right = right,
	}
	when RUNHOST_DRIVER {driver_mixed_stale(s,s.slots[slot_idx].env)}
	if monitored || prompted {
		mon_bind(s, slot_idx, job, s.slots[slot_idx].env)
	}
	return true
}
