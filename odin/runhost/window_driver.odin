#+build darwin
package runhost

// Per-attempt driver of the durable window mode
// (docs/migration/noko-window-durable.md, Transition contract). It runs one
// acquisition of a validated Window_Journal to a frozen terminal head, or to a
// stop that the caller must resolve by reopening. The CLI form stays closed.
//
// Integration for the caller
//   Before the call
//     The session owner is live. The journal is ready and the head is the
//     confirmed one, from window_journal_create or window_journal_reopen plus
//     window_journal_repair_receipt. The pin is the verified immutable pin of
//     the same pinned source, from window_admit_run or window_unseal.
//     `grant_fp` is the sealed fingerprint (Window_Seal.grant_fp or
//     Window_Reopened.grant_fp). The caller sets s.has_grant and s.grant from
//     the request and s.platform, s.out, s.boot, s.host_fd and s.result_ctx as
//     for every other session. Nothing else is read from the request.
//   Allocation
//     Only the effect pool, and only for plans with agent nodes and fresh
//     granted authority. The driver owns s.pool for the call. It destroys any
//     pool found on entry and always destroys its own on exit, so every job is
//     signalled and joined exactly once. Per worker input is copied into the
//     pool by effect_pool_begin right after the confirmed Dispatch. The
//     session input_copy is never held across two starts.
//   Clock and cancellation
//     Every boundary samples through current_sample, which reads the platform
//     clock, boot identity, signal, the host cancel marker and force_cancel.
//     The sample is taken again right before every start. The committed event
//     decides, so a stop that wins replaces the requested record.
//   Return
//     Terminal   the head is frozen. Report it from s.head. Nothing is live.
//     Recovered  authority was absent. Recovery ran, nothing was started and
//                the head may still be open. Resume again with the grant.
//     Denied     the supplied grant is wrong. Nothing was written.
//     Stopped    uncertain commit or receipt error. No more writes were made.
//                Reopen and repair the receipt. The report holds the error.
//     Failed     a closed error is in the report. Nothing further was started.
//   Rights
//     A start right exists only inside window_dispatch_one, minted from the
//     Dispatch committed in this call. Replay and recovery mint none.

import fr "../flowrun"
import rs "../runstate"
import "core:mem"

Window_Drive :: enum u8 {
	Terminal,
	Recovered,
	Denied,
	Stopped,
	Failed,
}

// Counters of this acquisition. `starts` counts physical starts, `reaps`
// joined jobs and `peak` the most jobs live at once.
Window_Stats :: struct {
	starts: u32,
	reaps:  u32,
	live:   u32,
	peak:   u32,
}

@(private)
Window_Driver :: struct {
	j:        ^Window_Journal,
	pin:      ^Window_Pin,
	grant_fp: [32]u8,
	stats:    Window_Stats,
}

@(private)
Wd_Next :: enum u8 {
	Go,
	Stopped,
	Failed,
}

@(private)
WD_WAIT_MS :: 20

// Drives the journal. See the header for the contract.
window_drive :: proc(j: ^Window_Journal, pin: ^Window_Pin, grant_fp: [32]u8, stats: ^Window_Stats = nil) -> Window_Drive {
	if j == nil || !j.ready || pin == nil || j.s == nil || j.s.out == nil || j.s.head == nil {
		return .Failed
	}
	d := Window_Driver{j = j, pin = pin, grant_fp = grant_fp}
	result := window_drive_run(&d)
	window_drive_close_pool(j.s)
	if stats != nil {
		stats^ = d.stats
	}
	return result
}

// Fresh authority from the sealed fingerprint and the supplied grant.
@(private)
window_drive_authority :: proc(d: ^Window_Driver) -> Window_Authority {
	s := d.j.s
	return window_resume_authority(d.pin, d.grant_fp, s.has_grant, s.grant)
}

@(private)
window_drive_open_pool :: proc(s: ^Session) -> bool {
	s.clock_ctx = {platform = s.platform}
	if !make_pool(s, s.header.start_ms, s.header.deadline_ms) {
		window_drive_close_pool(s)
		return false
	}
	return true
}

// Revokes, signals and joins every live job once, then frees the pool.
@(private)
window_drive_close_pool :: proc(s: ^Session) {
	if s.pool != nil {
		fr.effect_pool_destroy(s.pool)
		mem.zero_explicit(s.pool, size_of(fr.Effect_Pool))
		free(s.pool, s.a)
		s.pool = nil
	}
	for i in 0 ..< len(s.slots) {
		s.slots[i] = {}
	}
}

@(private)
window_drive_fail :: proc(d: ^Window_Driver, code: string) -> Wd_Next {
	if d.j.s.out.kind != .Error {
		report_error(d.j.s.out, code)
	}
	return .Failed
}

// Maps one committed or refused publication to the loop decision.
@(private)
window_drive_after :: proc(d: ^Window_Driver, adv: Adv) -> Wd_Next {
	switch adv {
	case .Committed, .Idle, .Frozen, .Stale: return .Go
	case .Unknown: return .Stopped
	case .Error:
		if window_journal_stopped(d.j) {
			return .Stopped
		}
		return window_drive_fail(d, "internal")
	}
	return window_drive_fail(d, "internal")
}

@(private)
window_drive_next :: proc(n: Wd_Next) -> Window_Drive {
	if n == .Stopped {
		return .Stopped
	}
	return .Failed
}

@(private)
window_drive_run :: proc(d: ^Window_Driver) -> Window_Drive {
	j := d.j
	s := j.s
	auth := window_drive_authority(d)
	if auth == .Denied {
		report_error(s.out, "denied")
		return .Denied
	}
	if window_journal_stopped(j) {
		return .Stopped
	}
	if !s.owner_live {
		set_store_error(s.out, .Ownership_Lost, .Validate)
		return .Failed
	}
	// Recovery needs no grant. It only replaces Reserved attempts or freezes.
	if s.owner.recovery_required {
		sample, lost := current_sample(s)
		adv := window_journal_recover(j, sample, lost)
		if adv == .Stale {
			window_drive_fail(d, "internal")
			return .Failed
		}
		if n := window_drive_after(d, adv); n != .Go {
			return window_drive_next(n)
		}
	}
	if is_terminal(s) {
		return .Terminal
	}
	if auth == .Absent {
		return .Recovered
	}
	// Any pool left by an earlier call is revoked before this one starts.
	window_drive_close_pool(s)
	if auth == .Granted && !window_drive_open_pool(s) {
		report_error(s.out, "out_of_memory")
		return .Failed
	}
	for {
		if window_journal_stopped(j) {
			return .Stopped
		}
		if s.out.kind == .Error {
			return .Failed
		}
		if is_terminal(s) {
			return .Terminal
		}
		// Lowest index first among ready replies. Settle before refill.
		if job := fr.effect_pool_take_ready(s.pool); job != nil {
			if n := window_drive_settle(d, job); n != .Go {
				return window_drive_next(n)
			}
			continue
		}
		if key, found := window_drive_reserved(s); found {
			if n := window_drive_dispatch_one(d, key); n != .Go {
				return window_drive_next(n)
			}
			continue
		}
		// One Reserve per free slot, so each settled index refills at once.
		rsample, rlost := current_sample(s)
		radv := window_journal_advance(j, rsample, {event = {op = .Reserve}}, rlost)
		if radv == .Committed {
			continue
		}
		if radv != .Idle && radv != .Frozen {
			if n := window_drive_after(d, radv); n != .Go {
				return window_drive_next(n)
			}
			window_drive_fail(d, "internal")
			return .Failed
		}
		if radv == .Frozen {
			continue
		}
		live, orphan := window_drive_dispatched(s)
		if live == 0 || orphan {
			// No work to wait for, or a Dispatch this acquisition cannot own.
			if n := window_drive_stop_internal(d); n != .Go {
				return window_drive_next(n)
			}
			continue
		}
		sample, lost := current_sample(s)
		adv := window_journal_advance(j, sample, {event = {op = .Poll}}, lost)
		if n := window_drive_after(d, adv); n != .Go {
			return window_drive_next(n)
		}
		if adv == .Stale {
			window_drive_fail(d, "internal")
			return .Failed
		}
		if adv == .Committed {
			continue
		}
		if s.platform.wait_ms != nil {
			s.platform.wait_ms(s.platform.ctx, WD_WAIT_MS)
		} else {
			fr.native_wait_ms(WD_WAIT_MS)
		}
	}
}

// The Reserved entry with the lowest serial.
@(private)
window_drive_reserved :: proc(s: ^Session) -> (key: rs.Key, found: bool) {
	for e in rs.active_view(s.head) {
		if e.phase != .Reserved {
			continue
		}
		if !found || e.key.ticket.serial < key.ticket.serial {
			key, found = e.key, true
		}
	}
	return key, found
}

// Count of Dispatched entries and whether one has no live slot in this call.
@(private)
window_drive_dispatched :: proc(s: ^Session) -> (live: int, orphan: bool) {
	for e in rs.active_view(s.head) {
		if e.phase != .Dispatched {
			continue
		}
		live += 1
		bound := false
		for i in 0 ..< len(s.slots) {
			if s.slots[i].in_use && s.slots[i].env.key == e.key {
				bound = true
			}
		}
		if !bound {
			orphan = true
		}
	}
	return live, orphan
}

@(private)
window_drive_stop_internal :: proc(d: ^Window_Driver) -> Wd_Next {
	s := d.j.s
	sample, lost := current_sample(s)
	adv := window_journal_advance(d.j, sample, {event = {op = .Stop, reason = .Internal}}, lost)
	if n := window_drive_after(d, adv); n != .Go {
		return n
	}
	if !is_terminal(s) {
		return window_drive_fail(d, "internal")
	}
	return .Go
}

// Joins one finished job, then settles its captured envelope. The job is
// reaped before any record, so a slot is never reused before its join.
@(private)
window_drive_settle :: proc(d: ^Window_Driver, job: ^fr.Job) -> Wd_Next {
	s := d.j.s
	slot_idx := -1
	for i in 0 ..< len(s.slots) {
		if s.slots[i].in_use && s.slots[i].job == job {
			slot_idx = i
			break
		}
	}
	fr.effect_pool_join(s.pool, job)
	if slot_idx < 0 {
		// An envelope this call never captured is rejected wholesale.
		return .Go
	}
	d.stats.reaps += 1
	if d.stats.live > 0 {
		d.stats.live -= 1
	}
	env := s.slots[slot_idx].env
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
	adv := window_drive_deliver(d, env, outcome, payload)
	s.slots[slot_idx] = {}
	return window_drive_after(d, adv)
}

// Settlement of one reply. Only the spent right of a still Dispatched entry in
// the same acquisition, slot generation and revision is honoured. Anything
// else is Stale and changes nothing, charges nothing and publishes nothing.
@(private)
window_drive_deliver :: proc(d: ^Window_Driver, env: Envelope, outcome: rs.Outcome, data: []u8) -> Adv {
	s := d.j.s
	for i in 0 ..< len(s.slots) {
		slot := &s.slots[i]
		if !slot.in_use || slot.env.slot_generation != env.slot_generation {
			continue
		}
		view := Slot {
			generation        = slot.env.slot_generation,
			owner_token       = slot.env.owner_token,
			right             = slot.right,
			reply_outstanding = true,
			in_use            = true,
		}
		if !matches_reply(view, rs.active_view(s.head), env) {
			return .Stale
		}
		sample, lost := current_sample(s)
		cmd := rs.Command{event = {op = .Complete, key = env.key, outcome = outcome}}
		if outcome == .Success {
			cmd.payload = data
		}
		return window_journal_advance(d.j, sample, cmd, lost)
	}
	return .Stale
}

// Commits Dispatch for one Reserved key and, only by consuming the right
// minted from that fresh commit, carries out the one effect.
@(private)
window_drive_dispatch_one :: proc(d: ^Window_Driver, key: rs.Key) -> Wd_Next {
	j := d.j
	s := j.s
	kind, input, ok := window_journal_input(j, key)
	if !ok {
		return window_drive_fail(d, "internal")
	}
	// Authority is checked before the Dispatch, so a missing or wrong grant
	// leaves a Reserved attempt and never a Dispatch without a start.
	auth := window_drive_authority(d)
	if auth != .Granted && !(auth == .Pure && kind != .Agent) {
		return window_drive_fail(d, "denied")
	}
	sample, lost := current_sample(s)
	adv := window_journal_advance(j, sample, {event = {op = .Dispatch, key = key}}, lost)
	if n := window_drive_after(d, adv); n != .Go {
		return n
	}
	if is_terminal(s) {
		return .Go
	}
	if adv != .Committed {
		return window_drive_fail(d, "internal")
	}
	entry, found := window_journal_entry(j, key)
	if !found {
		return window_drive_fail(d, "internal")
	}
	slot_idx := -1
	if kind == .Agent {
		for i in 0 ..< len(s.slots) {
			if !s.slots[i].in_use {
				slot_idx = i
				break
			}
		}
		if slot_idx < 0 || s.pool == nil {
			return window_drive_fail(d, "internal")
		}
	}
	gen, gen_ok := next_generation(s)
	if !gen_ok {
		return window_drive_fail(d, "limit")
	}
	right := Right {
		key               = key,
		owner_token       = s.token,
		slot_generation   = gen,
		dispatch_revision = entry.dispatch_revision,
		present           = true,
	}
	owner_ok := window_journal_owner_ok(j)
	sample2, lost2 := current_sample(s)
	_, rem_ok := fr.remaining_ms(s.head.header.start_ms, sample2.now_ms, s.head.header.deadline_ms)
	rem_ok = rem_ok && sample2.now_ms >= s.head.last_ms
	has_auth := kind != .Agent || (window_drive_authority(d) == .Granted && fr.grant_valid(&s.grant))
	obs := Start_Observation {
		live_key          = key,
		has_live          = true,
		dispatch_revision = entry.dispatch_revision,
		owner_ok          = owner_ok,
		has_authority     = has_auth,
		cancelled         = sample2.cancel,
		clock_ok          = !lost2,
		remaining_ok      = rem_ok,
		terminal          = is_terminal(s),
	}
	if !consume_start(&right, obs) {
		if !owner_ok {
			set_store_error(s.out, .Ownership_Lost, .Validate)
			return .Failed
		}
		// Withheld. Commit the stop from the refusing sample, then fall back
		// to Internal so no Dispatch stays open without a start.
		cmd := rs.Command{event = {op = .Poll}}
		if lost2 {
			cmd = {event = {op = .Stop, reason = .Clock_Lost}}
		}
		wadv := window_journal_advance(j, sample2, cmd, lost2)
		if n := window_drive_after(d, wadv); n != .Go {
			return n
		}
		if !is_terminal(s) {
			return window_drive_stop_internal(d)
		}
		return .Go
	}
	if kind != .Agent {
		outcome := rs.Outcome.Success
		if kind == .Fail {
			outcome = .Failed
		}
		sample3, lost3 := current_sample(s)
		cadv := window_journal_advance(j, sample3, {event = {op = .Complete, key = key, outcome = outcome}}, lost3)
		return window_drive_after(d, cadv)
	}
	eff := fr.Effect {
		ticket  = key.ticket,
		kind    = kind,
		step_id = fr.plan_step_id(j.env.plan, key.ticket.step),
		node_id = fr.plan_node_id(j.env.plan, key.ticket.step),
		input   = input,
		access  = effect_access(s.rule, j.env.plan, key.ticket.step),
	}
	job, started := fr.effect_pool_begin(s.pool, eff, &s.grant)
	if !started {
		// A definite no start consumes the ticket as Internal. Never retried.
		sample3, lost3 := current_sample(s)
		cadv := window_journal_advance(j, sample3, {event = {op = .Complete, key = key, outcome = .Internal}}, lost3)
		return window_drive_after(d, cadv)
	}
	s.slots[slot_idx] = Slot_State {
		in_use = true,
		job = job,
		env = {slot_generation = gen, owner_token = s.token, key = key, dispatch_revision = entry.dispatch_revision},
		right = right,
	}
	d.stats.starts += 1
	d.stats.live += 1
	d.stats.peak = max(d.stats.peak, d.stats.live)
	return .Go
}
