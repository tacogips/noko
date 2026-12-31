package flowcore

// Linear waves use the next index and the count of settled tickets.
// proofs/DynamicWave.lean covers the dynamic wave (design section 7).

// The dynamic form of settling a Fanout route. Zero items make the join ready at
// once.
sched_open_dynamic :: proc "contextless" (s: ^Sched, t: Ticket, r: Route) -> bool {
	if s.phase != .Running || s.has_wave || !sched_is_live(s, t) || r.kind != .Fanout {return false}
	if r.n > MAX_DYNAMIC_ITEMS || r.c < 1 || r.c > MAX_CONCURRENCY {return false}
	sched_clear_live(s)
	s.has_ready = false
	if r.n == 0 {
		s.has_ready, s.ready = true, r.join
		s.joins += 1
		return true
	}
	s.has_wave = true
	s.wave = Wave{id = t.serial, worker = r.worker, join = r.join, n = r.n, c = r.c, dynamic_items = true}
	return true
}

@(private)
dynamic_issue :: proc "contextless" (s: ^Sched) -> (t: Ticket, ok: bool) {
	w := &s.wave
	if w.next >= w.n || s.live_n >= w.c {return {}, false}
	// Room for every item and the join before the first worker. It holds from then
	// on.
	room := s.limit - s.used if s.used <= s.limit else 0
	if room < w.n - w.next + 1 {
		finish(s, .Step_Limit)
		return {}, false
	}
	return linear_wave_issue(s)
}

// Static watch keeps the legacy funding rule for each contiguous group.
// When the next group is affordable a free slot can start it while an earlier
// index is live. Otherwise let earlier work settle before latching Step_Limit.
@(private)
static_refill_issue :: proc "contextless" (s: ^Sched) -> (t: Ticket, ok: bool) {
	w := &s.wave
	if w.next >= w.n || s.live_n >= w.c {return {}, false}
	if w.next % w.c == 0 {
		room := s.limit - s.used if s.used <= s.limit else 0
		if room < min(w.c, w.n - w.next) {
			if s.live_n == 0 {finish(s, .Step_Limit)}
			return {}, false
		}
	}
	return linear_wave_issue(s)
}

@(private)
linear_wave_issue :: proc "contextless" (s: ^Sched) -> (t: Ticket, ok: bool) {
	w := &s.wave
	s.used += 1
	t = Ticket{run_id = s.run_id, serial = s.used, step = w.worker, wave = w.id, item = w.next}
	w.next += 1
	sched_add_live(s, t)
	return t, true
}

@(private)
dynamic_settled :: proc "contextless" (s: ^Sched, t: Ticket) {
	w := &s.wave
	sched_remove_live(s, t)
	w.done += 1
	if w.done == w.n {
		s.has_ready, s.ready = true, w.join
		s.has_wave = false
		s.joins += 1
	}
}
