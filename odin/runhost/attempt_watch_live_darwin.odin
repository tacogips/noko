package runhost

import ad "../adapter"
import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import sv "../sessionview"
import "base:intrinsics"
import "core:sync"

@(private)
Watch_Mailbox :: struct {
	mutex: sync.Mutex,
	binding: ad.Codex_Steer_Binding,
	command: ad.Codex_Steer_Command,
	result: ad.Codex_Steer_Result,
	result_after: u64,
	opened, ended: bool,
	open_after, end_after: u64,
	taken, revoked: bool,
}

@(private)
Watch_Live :: struct {
	ring: Evidence_Ring,
	ingress: rp.Watch_Ingress_Stamp,
	observed: sv.Event_Time,
	session: rc.Session_State,
	mail: Watch_Mailbox,
	token, producer_seq, pending_progress, next_tick, due_ms, expiry: u64,
	nudge: u32,
	started, fenced, stop_requested, delivery_unknown: bool,
}

@(private)
watch_output :: proc(ctx: rawptr, token: u64, class: fr.Event_Class, count: u64) {
	if class != .Output || count == 0 || token == 0 {return}
	live := (^Watch_Live)(ctx)
	r := &live.ring
	sync.mutex_lock(&live.mail.mutex)
	defer sync.mutex_unlock(&live.mail.mutex)
	if r.seq == max(u64) {
		intrinsics.atomic_store_explicit(&r.lost, 1, .Release)
		return
	}
	stamp := live.ingress
	stamp.job_token = token
	sequence := r.seq + 1
	entry := Ring_Entry{
		kind = .Output, generation = r.generation, key = r.key, seq = sequence,
		text_len = count, watch_stamp = stamp, at = utc_event_time(),
	}
	if ring_push(r, entry) {r.seq = sequence}
}

@(private)
watch_observe :: proc(ctx: rawptr, binding: ad.Codex_Steer_Binding) {
	live := (^Watch_Live)(ctx)
	m := &live.mail
	sync.mutex_lock(&m.mutex)
	defer sync.mutex_unlock(&m.mutex)
	if binding == 0 && m.command.ordinal != 0 && !m.taken && m.result == .None {
		m.result, m.result_after = .Failed, live.ring.seq
	}
	if binding != 0 && !m.opened {
		m.opened, m.open_after = true, live.ring.seq
	} else if binding == 0 && m.opened && !m.ended {
		m.ended, m.end_after = true, live.ring.seq
	}
	m.binding = binding
}

@(private)
watch_command :: proc(ctx: rawptr, binding: ad.Codex_Steer_Binding) -> (ad.Codex_Steer_Command, bool) {
	m := &((^Watch_Live)(ctx)).mail
	sync.mutex_lock(&m.mutex)
	defer sync.mutex_unlock(&m.mutex)
	if m.revoked || m.taken || m.result != .None || m.command.ordinal == 0 ||
	   binding == 0 || m.binding != binding || m.command.binding != binding {return {}, false}
	m.taken = true
	return m.command, true
}

@(private)
watch_delivery :: proc(ctx: rawptr, binding: ad.Codex_Steer_Binding, ordinal: u32, result: ad.Codex_Steer_Result) {
	live := (^Watch_Live)(ctx)
	m := &live.mail
	sync.mutex_lock(&m.mutex)
	defer sync.mutex_unlock(&m.mutex)
	if m.taken && m.command.binding == binding && m.command.ordinal == ordinal && m.result == .None {
		m.result, m.result_after = result, live.ring.seq
	}
}

@(private)
watch_binding_live :: proc(live: ^Watch_Live) -> (ad.Codex_Steer_Binding, rc.Session_State, u64) {
	m := &live.mail
	sync.mutex_lock(&m.mutex)
	defer sync.mutex_unlock(&m.mutex)
	binding := m.binding if !m.revoked else ad.Codex_Steer_Binding(0)
	if live.session == .Absent && m.opened {return binding, .Live_Conversational, m.open_after}
	if live.session == .Live_Conversational && m.ended {return binding, .Ended, m.end_after}
	return binding, live.session, max(u64)
}

@(private)
watch_send :: proc(m: ^Watch_Mailbox, command: ad.Codex_Steer_Command, sequence: u64) -> bool {
	sync.mutex_lock(&m.mutex)
	defer sync.mutex_unlock(&m.mutex)
	if m.command.ordinal != 0 || m.revoked {return false}
	m.command = command
	if m.binding != command.binding {m.result, m.result_after = .Failed, sequence}
	return true
}

@(private)
watch_result :: proc(live: ^Watch_Live, ordinal: u32, timed_out: bool) -> (rc.Nudge_Result, u64) {
	m := &live.mail
	sync.mutex_lock(&m.mutex)
	defer sync.mutex_unlock(&m.mutex)
	if ordinal == 0 || m.command.ordinal != ordinal {return .Unknown, live.ring.seq}
	switch m.result {
	case .Delivered: return .Delivered, m.result_after
	case .Failed: return .Failed, m.result_after
	case .Unknown: return .Unknown, m.result_after
	case .None:
		if timed_out {
			m.revoked = true
			if m.taken {return .Unknown, live.ring.seq}
			return .Failed, live.ring.seq
		}
		return .None, live.ring.seq
	}
	return .Unknown, live.ring.seq
}

@(private)
watch_delivery_clear :: proc(m: ^Watch_Mailbox) {
	sync.mutex_lock(&m.mutex)
	defer sync.mutex_unlock(&m.mutex)
	m.command, m.result, m.taken, m.result_after = {}, .None, false, 0
}

@(private)
watch_fence_slot :: proc(s: ^Session, i: int) {
	live := &s.watch.live[i]
	live.fenced = true
	sync.mutex_lock(&live.mail.mutex)
	live.mail.revoked = true
	sync.mutex_unlock(&live.mail.mutex)
	live.stop_requested = fr.effect_pool_stop_job(s.pool, s.slots[i].job, live.token,
	                                             min(s.watch.input.policy.check_ms, PROGRESS_DRAIN_CAP_MS)) == .Applied
}

@(private)
watch_slot_matches :: proc(s: ^Session, i: int) -> bool {
	slot := &s.slots[i]
	live := &s.watch.live[i]
	if !slot.in_use || slot.job == nil || live.token == 0 ||
	   fr.job_token(slot.job) != live.token || slot.env.owner_token != s.token ||
	   slot.env.slot_generation != slot.env.dispatch_revision || slot.right.slot_generation != slot.env.slot_generation ||
	   slot.right.owner_token != slot.env.owner_token {return false}
	view := Slot{
		generation = slot.env.slot_generation, owner_token = s.token,
		right = slot.right, reply_outstanding = true, in_use = true,
	}
	return matches_reply(view, rs.active_view(s.head), slot.env)
}

@(private)
watch_start_sink :: proc(ctx: rawptr, token: u64) {
	r := (^Evidence_Ring)(ctx)
	intrinsics.atomic_store_explicit(&r.started, token, .Release)
}

@(private)
watch_collect_output :: proc(s: ^Session, i: int, line: ^Watch_Lineage, until: u64) -> bool {
	live := &s.watch.live[i]
	if ring_lost(&live.ring) {return false}
	env := s.slots[i].env
	stamp := rp.Watch_Ingress_Stamp{s.token, live.token, env.dispatch_revision}
	for _ in 0 ..< PROGRESS_BATCH {
		ring := &live.ring
		head := intrinsics.atomic_load_explicit(&ring.head, .Relaxed)
		tail := intrinsics.atomic_load_explicit(&ring.tail, .Acquire)
		if head == tail {break}
		event := ring.entries[head % PROGRESS_RING]
		if event.seq > until {break}
		intrinsics.atomic_store_explicit(&ring.head, head + 1, .Release)
		stored := rp.Watch_Bound{
			bound = {live = true, dispatched = true, started = live.started, generation = env.slot_generation,
			         key = env.key, last_seq = live.producer_seq},
			stamp = stamp, fenced = live.fenced, spent_start = s.slots[i].right.spent,
		}
		packet := rp.Watch_Ingress{
			stamp = event.watch_stamp,
			evidence = {event.kind, event.generation, event.key, event.seq, event.text_len},
		}
		_, admitted := rp.watch_admit(stored, packet, line.engine.revision + 1, 1)
		if admitted == .Bad_Sequence && event.seq > live.producer_seq {return false}
		if admitted == .Progress {
			live.producer_seq, live.pending_progress = event.seq, event.seq
			live.observed = sv.fold_event_time(live.observed, event.at)
		}
	}
	return true
}

@(private)
watch_output_pending :: proc(live: ^Watch_Live) -> bool {
	head := intrinsics.atomic_load_explicit(&live.ring.head, .Acquire)
	tail := intrinsics.atomic_load_explicit(&live.ring.tail, .Acquire)
	return live.pending_progress != 0 || head != tail
}
