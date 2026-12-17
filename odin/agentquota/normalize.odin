package agentquota

// Provider decimals are unsigned, bounded, and represented in millionths.
// Parsing rejects exponent notation, signs, and precision loss.
@(private)
decimal_micros :: proc(s: string) -> (u64, bool) {
	if len(s) == 0 { return 0, false }
	whole: u64
	fraction: u64
	digits, places: int
	dot := false
	for c in s {
		if c == '.' && !dot && digits > 0 {
			dot = true
			continue
		}
		if c < '0' || c > '9' { return 0, false }
		if dot {
			places += 1
			if places > 6 { return 0, false }
			fraction = fraction * 10 + u64(c - '0')
		} else {
			digits += 1
			d := u64(c - '0')
			if whole > (1_000_000_000 - d) / 10 { return 0, false }
			whole = whole * 10 + d
		}
	}
	if digits == 0 || (dot && places == 0) { return 0, false }
	for places < 6 { fraction *= 10; places += 1 }
	if whole == 1_000_000_000 && fraction != 0 { return 0, false }
	return whole * 1_000_000 + fraction, true
}

@(private)
percent_window :: proc(name: Window_Name, used: u64) -> Window {
	full: u64 = 100_000_000
	remaining: u64
	if used < full { remaining = full - used }
	return Window{name = name, used_percent = {present = true, value = used}, remaining_percent = {present = true, value = remaining}, hit = used >= full}
}

@(private)
seconds_to_ms :: proc(seconds: u64) -> (u64, bool) {
	if seconds > 253402300799999 / 1000 { return 0, false }
	return seconds * 1000, true
}

@(private)
relative_reset :: proc(observed, seconds: u64) -> (u64, bool) {
	delta, ok := seconds_to_ms(seconds)
	if !ok || observed > 253402300799999 || delta > 253402300799999 - observed { return 0, false }
	return observed + delta, true
}

// Receipt is the only freshness reference; an unknown reset stays absent.
@(private)
finish_snapshot :: proc(snapshot: ^Snapshot, max_age_ms: u64) -> bool {
	if snapshot == nil || snapshot.window_count > 2 || snapshot.observed_ms > snapshot.received_ms { return false }
	if snapshot.window_count == 0 && !snapshot.credits.present { return false }
	snapshot.any_limit_hit = false
	snapshot.earliest_reset_ms = {}
	for i in 0..<int(snapshot.window_count) {
		w := snapshot.windows[i]
		if w.name == .Invalid || (i > 0 && w.name == snapshot.windows[0].name) { return false }
		if w.hit { snapshot.any_limit_hit = true }
		if w.reset_ms.present && (!snapshot.earliest_reset_ms.present || w.reset_ms.value < snapshot.earliest_reset_ms.value) {
			snapshot.earliest_reset_ms = w.reset_ms
		}
	}
	if snapshot.credits.present && snapshot.credits.reset_ms.present && (!snapshot.earliest_reset_ms.present || snapshot.credits.reset_ms.value < snapshot.earliest_reset_ms.value) {
		snapshot.earliest_reset_ms = snapshot.credits.reset_ms
	}
	snapshot.freshness = .Fresh
	if snapshot.key.source == .Session || snapshot.received_ms - snapshot.observed_ms > max_age_ms || (snapshot.earliest_reset_ms.present && snapshot.earliest_reset_ms.value <= snapshot.received_ms) {
		snapshot.freshness = .Stale
	}
	return true
}

// Convert an exact non-negative ratio to millionths of a percent. Keep the
// exhaustion decision separate: rounding a near-limit value must not hit it.
@(private)
ratio_percent :: proc(used, limit: u64) -> (u64, bool) {
	if limit == 0 { return 0, false }
	numerator := u128(used) * 100_000_000
	result := (numerator + u128(limit) / 2) / u128(limit)
	if result > u128(1_000_000_000_000_000) { return 0, false }
	return u64(result), true
}

// Receipt is sampled separately from monotonic admission time. Provider and
// host observations, when both are present, must describe the same instant.
@(private)
observation :: proc(received: u64, supplied, provider: Optional_U64, require_original: bool) -> (u64, bool) {
	if received > 253402300799999 { return 0, false }
	if supplied.present && provider.present && supplied.value != provider.value { return 0, false }
	if require_original && !supplied.present && !provider.present { return 0, false }
	value := received
	if supplied.present { value = supplied.value }
	if provider.present { value = provider.value }
	if value > received { return 0, false }
	return value, true
}

// Normalize Kiro's billing ratio without deriving exhaustion from a rounded
// percentage. An explicit percentage is a reported credit value, while a zero
// capacity is always an exhausted billing window.
@(private)
credit_window :: proc(used, limit: u64, reported: Optional_U64) -> (Window, Credits, bool) {
	credits := Credits{present = true, unit = .Provider_Credits, used = {true, used}, limit = {true, limit}, balance = {present = true}}
	if used < limit { credits.balance.value = limit - used }
	pct := reported
	if !pct.present && limit != 0 {
		v, ok := ratio_percent(used, limit)
		if !ok { return {}, {}, false }
		pct = {true, v}
	}
	credits.used_percent = pct
	if limit == 0 {
		return percent_window(.Billing_Cycle, 100_000_000), credits, true
	}
	w := percent_window(.Billing_Cycle, pct.value)
	w.hit = used >= limit
	return w, credits, true
}
