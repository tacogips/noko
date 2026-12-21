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
	if c == nil || c.platform.now_ms == nil {
		return fr.native_now_ms()
	}
	ms, ok := c.platform.now_ms(c.platform.ctx)
	if !ok {
		// Clock loss: never invent continuity. Zero fails every
		// remaining-time check against a real (positive) start.
		return 0
	}
	return ms
}

@(private)
current_sample :: proc(s: ^Session) -> (sample: rs.Sample, clock_lost: bool) {
	now: u64
	ok_now := true
	if s.platform.now_ms != nil {
		now, ok_now = s.platform.now_ms(s.platform.ctx)
	} else {
		now = fr.native_now_ms()
	}
	boot: [16]u8
	ok_boot := true
	if s.platform.boot_uuid != nil {
		boot, ok_boot = s.platform.boot_uuid(s.platform.ctx)
	} else {
		boot, ok_boot = fr.native_boot_uuid()
	}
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
	prev := s.stamp
	// A monitored run publishes the evidence entry for this record, after its
	// engine image is synced, before the journal append. A failure authorizes
	// nothing and leaves only an unselected entry.
	if s.progress_on {
		if r := progress_pre_append(s, sample, record); r != .None {
			set_store_error(s.out, r, .Stage)
			return .Error, {}
		}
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
		if s.progress_on {
			if r := progress_post_append(s); r != .None {
				set_store_error(s.out, r, .Acknowledge)
				return .Error, result
			}
		}
		if reason := publish_receipt(s); reason != .None {
			set_store_error(s.out, reason, .Acknowledge)
			return .Error, result
		}
		switch record.event.op {
		case .Reserve: hit_barrier(s, .After_Reserve)
		case .Dispatch: hit_barrier(s, .After_Dispatch)
		case .Complete: hit_barrier(s, .After_Receipt_Commit)
		case .Park: hit_barrier(s, .After_Park)
		case .Answer_True, .Answer_False: hit_barrier(s, .After_Answer)
		case .Poll, .Progress, .Stop, .Recover, .Replace_Reserve:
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
	if record.event.op == .Complete && record.event.outcome == .Success &&
	   fr.plan_node_kind(s.plan, record.event.key.ticket.step) == .Agent {
		if record.closed_count != 1 {
			report_error(s.out, "internal_validate")
			return .Error
		}
		ref := record.closed[0].output
		if ref.size == 0 || ref.hash == ([32]u8{}) {
			report_error(s.out, "internal_validate")
			return .Error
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
		sample, lost := current_sample(s)
		cmd := rs.Command{event = {op = .Complete, key = env.key, outcome = outcome}}
		if outcome == .Success {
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
	out.view = v
	out.kind = .View_Report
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
	if s.pool != nil {
		fr.effect_pool_request_stop(s.pool)
		fr.effect_pool_drain(s.pool)
		for &slot in &s.slots {
			slot.in_use = false
			slot.job = nil
		}
	}
	if s.owner_live {
		_ = st.close(&s.owner, s.token)
		s.owner = {}
		s.owner_live = false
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
			env := s.slots[slot_idx].env
			fr.effect_pool_join(s.pool, job)
			data: []u8
			verified := false
			if job.n >= 0 && job.n <= fr.MAX_TEXT_BYTES {
				data = job.out[:job.n]
				verified = fr.job_verified(job) && fr.text_valid(data)
			}
			outcome := rs.Outcome.Lost
			payload: []u8
			if verified {
				outcome = .Success
				payload = data
			}
			adv := deliver(s, env, outcome, payload)
			s.slots[slot_idx].in_use = false
			s.slots[slot_idx].job = nil
			if adv == .Error || adv == .Unknown {
				return
			}
			continue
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
	if kind == .Agent && s.qplan == nil {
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
	sample, lost := current_sample(s)
	// A monitored agent turn claims in the engine and dispatches in one record.
	// Without a grant (safety-only resume) the legacy dispatch withholds the start.
	monitored := s.progress_on && kind == .Agent && s.has_grant
	claim := Claim_Kind.Launch
	adv: Adv
	if monitored {
		adv, claim = mon_dispatch(s, key, input_copy, sample, lost)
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
	summary, ist := st.inspect(&s.owner, s.token, s.identity, s.stamp.revision, s.stamp.digest)
	owner_ok := ist.reason == .None && st.compare_head(s.stamp, summary) == .None &&
		summary.revision == s.head.revision
	binding_ok := recheck_binding(s)
	sample2, lost2 := current_sample(s)
	_, rem_ok := fr.remaining_ms(s.head.header.start_ms, sample2.now_ms, s.head.header.deadline_ms)
	rem_ok = rem_ok && sample2.now_ms >= s.head.last_ms
	has_auth := kind != .Agent || (s.has_grant && fr.grant_valid(&s.grant) && grant_ok)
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
	if kind != .Agent {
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
	if monitored {
		// Fresh token and fresh evidence ring for exactly this attempt. Only the
		// one worker is started, the pool itself is never stopped for it.
		start_sink, evidence_sink := mon_sinks(s, gen, key)
		job, started = fr.effect_pool_begin_evidence(s.pool, eff, grantp, start_sink, evidence_sink)
	} else {
		job, started = fr.effect_pool_begin(s.pool, eff, grantp)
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
	if monitored {
		mon_bind(s, slot_idx, job, s.slots[slot_idx].env)
	}
	return true
}
