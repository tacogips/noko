package quotaquery

import "core:sync"
import q "../agentquota"

init :: proc(o: ^Owner, epoch: u64, clock: q.Clock) -> q.Code {
	if o == nil || epoch == 0 { return .Invalid }
	if clock.sample == nil { return .Clock_Error }
	o^ = {}
	if !q.init(&o.reader, epoch) { return .Invalid }
	o.epoch = epoch
	o.clock = clock
	return .Ok
}

// Reader and host share the monotonic watermark. The clock mutex is
// innermost; the callback must never enter any quota or catalog operation.
@(private)
sample_clock :: proc(ctx: rawptr) -> (u64, u64, bool) {
	o := (^Owner)(ctx)
	sync.mutex_lock(&o.clock_mutex)
	defer sync.mutex_unlock(&o.clock_mutex)
	now, utc, ok := o.clock.sample(o.clock.ctx)
	if !ok || (o.has_time && now < o.last_ms) { return 0, 0, false }
	o.last_ms, o.has_time = now, true
	return now, utc, true
}

@(private)
copy_binding :: proc(b: ^Binding) -> (Selected_Binding, bool) {
	if b == nil || b.account == 0 || b.epoch == 0 { return {}, false }
	dst := Selected_Binding{
		selector = b.selector, account = b.account, catalog_revision = b.catalog_revision,
		member_generation = b.member_generation, epoch = b.epoch, expiry_ms = b.expiry_ms,
	}
	paths := [3]string{b.executable, b.cwd, b.home}
	for path, i in paths {
		if len(path) == 0 || len(path) >= len(dst.paths[i].bytes) { return {}, false }
		copy(dst.paths[i].bytes[:], path)
		dst.paths[i].len = u16(len(path))
	}
	return dst, true
}

select_poll :: proc(o: ^Owner, s: Selector, b: ^Binding, remaining_ms: u64) -> (Poll, q.Code) {
	if o == nil { return {}, .Invalid }
	requested := s
	canonical, code := selector(profile_name(&requested), s.route, s.source)
	if code != .Ok { return {}, code }
	if s != canonical { return {}, .Invalid }
	if b == nil || s != b.selector { return {}, .Denied }

	binding, valid := copy_binding(b)
	if !valid { return {}, .Denied }
	sync.mutex_lock(&o.mutex)
	defer sync.mutex_unlock(&o.mutex)
	if o.epoch == 0 { return {}, .Invalid }
	if o.closing { return {}, .Cancelled }

	now, _, ok := sample_clock(o)
	if !ok { return {}, .Clock_Error }
	if now >= binding.expiry_ms { return {}, .Expired_Grant }
	budget := min(remaining_ms, u64(BUDGET_MS))
	if budget == 0 { return {}, .Timeout }
	if now > max(u64) - GRANT_MS || o.grant_id == max(u64) { return {}, .Exhausted }

	generation := o.generation
	if o.phase == .Idle || o.binding != binding {
		if generation == max(u64) { return {}, .Exhausted }
		generation += 1
	}
	id := o.grant_id + 1
	key := q.Key{route = s.route, source = s.source, account = binding.account,
		generation = generation, transport = .Process}
	expiry := min(binding.expiry_ms, now + GRANT_MS)
	ticket, begin_code := q.begin(
		&o.reader,
		{key = key, grant_id = id, budget_ms = budget, max_age_ms = MAX_AGE_MS},
		{key = key, id = id, expiry_ms = expiry,
			executable = string(binding.paths[0].bytes[:binding.paths[0].len]),
			cwd = string(binding.paths[1].bytes[:binding.paths[1].len]),
			home = string(binding.paths[2].bytes[:binding.paths[2].len])},
		{o, sample_clock},
	)
	if begin_code != .Ok { return {}, begin_code }
	poll := Poll{owner_epoch = o.epoch, selector = s, binding_epoch = binding.epoch,
		ticket = ticket, deadline_ms = now + budget}
	o.generation, o.grant_id = generation, id
	o.binding, o.poll, o.expiry_ms = binding, poll, expiry
	o.phase, o.cause, o.acquired = .Pending, .In_Progress, {}
	return poll, .Ok
}

@(private)
matches_locked :: proc(o: ^Owner, p: Poll) -> bool {
	return o.epoch != 0 && p.owner_epoch == o.epoch && p.ticket.serial != 0 &&
		o.phase != .Idle && p == o.poll
}

@(private)
time_check_locked :: proc(o: ^Owner, deadline: u64) -> (u64, q.Code) {
	now, _, ok := sample_clock(o)
	if !ok { return 0, .Clock_Error }
	if now >= o.expiry_ms { return 0, .Expired_Grant }
	if now >= deadline { return 0, .Timeout }
	return min(o.expiry_ms, deadline) - now, .Ok
}

@(private)
stop_poll_locked :: proc(o: ^Owner, cause: q.Code) -> bool {
	if o.phase == .Idle || o.phase == .Stopped || o.phase == .Consumed { return false }
	if o.phase == .Ready || cause == .Superseded {
		q.revoke(&o.reader)
	} else {
		q.cancel(&o.reader, o.poll.ticket)
	}
	if cause == .Superseded { o.binding = {} }
	o.phase, o.cause, o.acquired = .Stopped, cause, {}
	return true
}

cancel :: proc(o: ^Owner, p: Poll) -> bool {
	if o == nil { return false }
	sync.mutex_lock(&o.mutex)
	defer sync.mutex_unlock(&o.mutex)
	return matches_locked(o, p) && stop_poll_locked(o, .Cancelled)
}

@(private)
revoke_locked :: proc(o: ^Owner) -> bool {
	if o.phase == .Idle { return false }
	q.revoke(&o.reader)
	o.binding, o.poll, o.expiry_ms, o.acquired = {}, {}, 0, {}
	o.phase, o.cause = .Idle, .Superseded
	return true
}

revoke :: proc(o: ^Owner) -> bool {
	if o == nil { return false }
	sync.mutex_lock(&o.mutex)
	defer sync.mutex_unlock(&o.mutex)
	return revoke_locked(o)
}

// Stop does not wait. A stopping host can signal it before joining callers.
stop :: proc(o: ^Owner) {
	if o == nil { return }
	sync.mutex_lock(&o.mutex)
	defer sync.mutex_unlock(&o.mutex)
	o.closing = true
	revoke_locked(o)
}

// Drain may wait past the transport policy while the worker owns a child.
// Call after stop, outside an observer or catalog operation.
drain :: proc(o: ^Owner) {
	if o == nil { return }
	sync.mutex_lock(&o.mutex)
	defer sync.mutex_unlock(&o.mutex)
	for o.active != 0 {
		sync.cond_wait(&o.drained, &o.mutex)
	}
}
