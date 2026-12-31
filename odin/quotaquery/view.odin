package quotaquery

import q "../agentquota"

@(private)
bounded :: proc(v: q.Optional_U64, ceiling: u64) -> bool {
	return !v.present || v.value <= ceiling
}

@(private)
earlier :: proc(a, b: q.Optional_U64) -> q.Optional_U64 {
	if b.present && (!a.present || b.value < a.value) { return b }
	return a
}

@(private)
has_cleanup_failure :: proc(c: q.Cleanup) -> bool {
	return c.lost || c.overrun || c.reap_failed
}

// Check the measurement and all emitted integer domains before providing a
// result to an encoder. The reset minimum includes credit and window resets.
@(private)
checked_headroom :: proc(s: q.Snapshot) -> (Headroom, bool) {
	if s.key.transport != .Process || s.key.account == 0 || s.key.generation == 0 || !q.supported(s.key) ||
		s.received_ms > MAX_EPOCH_MS || s.observed_ms > s.received_ms ||
		s.window_count > len(s.windows) || (s.window_count == 0 && !s.credits.present) {
		return {}, false
	}
	largest: u64
	hit: bool
	reset: q.Optional_U64
	for i in 0..<int(s.window_count) {
		w := s.windows[i]
		if w.name <= .Invalid || w.name > .Billing_Cycle || (i > 0 && w.name == s.windows[0].name) ||
			!bounded(w.duration_seconds, u64(max(u32))) || (w.duration_seconds.present && w.duration_seconds.value == 0) ||
			!w.used_percent.present || !bounded(w.used_percent, MAX_MEASURE) ||
			!w.remaining_percent.present || !bounded(w.remaining_percent, PERCENT_FULL) ||
			!bounded(w.reset_ms, MAX_EPOCH_MS) {
			return {}, false
		}
		largest = max(largest, w.used_percent.value)
		if w.remaining_percent.value != PERCENT_FULL - min(u64(PERCENT_FULL), w.used_percent.value) {
			return {}, false
		}
		hit = hit || w.hit
		reset = earlier(reset, w.reset_ms)
	}
	c := s.credits
	if c.present {
		if (c.unit != .USD && c.unit != .Provider_Credits) ||
			!bounded(c.used, MAX_MEASURE) || !bounded(c.limit, MAX_MEASURE) || !bounded(c.balance, MAX_MEASURE) ||
			!bounded(c.used_percent, MAX_MEASURE) || !bounded(c.reset_ms, MAX_EPOCH_MS) {
			return {}, false
		}
		reset = earlier(reset, c.reset_ms)
	}
	if s.any_limit_hit != hit || s.earliest_reset_ms != reset { return {}, false }
	expected := q.Freshness.Fresh
	if s.key.source == .Session || s.received_ms - s.observed_ms > MAX_AGE_MS ||
		(reset.present && reset.value <= s.received_ms) {
		expected = .Stale
	}
	if s.freshness != expected { return {}, false }
	if s.window_count == 0 { return {}, true }
	return Headroom{
		present = true, remaining_numerator = PERCENT_FULL - min(u64(PERCENT_FULL), largest),
		remaining_denominator = PERCENT_FULL, rate_limited = hit, reset_ms = reset,
	}, true
}

view :: proc(result: Result) -> (View, bool) {
	if result.code != .Ok || has_cleanup_failure(result.cleanup) { return {}, false }
	headroom, ok := checked_headroom(result.snapshot)
	if !ok || headroom != result.headroom { return {}, false }
	status := "available"
	if result.snapshot.freshness == .Stale {
		status = "stale"
	} else if result.snapshot.any_limit_hit {
		status = "limit_hit"
	}
	return {
		vendor = vendor_name(result.snapshot.key.route), status = status,
		snapshot = result.snapshot, headroom = headroom,
	}, true
}

Mesh_Headroom :: struct {
	route: q.Route,
	remaining: f64,
	rate_limited: bool,
	reset_ms: q.Optional_U64,
}

// Takes an already published result. Only a fresh window measurement has a
// ratio for mesh. The wire view always retains the exact integer ratio.
mesh_headroom :: proc(result: Result) -> (Mesh_Headroom, bool) {
	v, ok := view(result)
	if !ok || v.snapshot.freshness != .Fresh || !v.headroom.present { return {}, false }
	h := v.headroom
	return {v.snapshot.key.route, f64(h.remaining_numerator) / f64(h.remaining_denominator),
		h.rate_limited, h.reset_ms}, true
}
