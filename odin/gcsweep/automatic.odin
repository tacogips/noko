package gcsweep

// Scheduling defaults apply only after standing consent has matched.
Automatic :: struct {
	enabled: bool,
	minutes: i64,
}

automatic_settings :: proc(config: Config) -> Automatic {
	return {enabled = config.automatic.? or_else true, minutes = config.min_interval.? or_else 60}
}

automatic_due :: proc(settings: Automatic, previous: Maybe(i64), now: i64) -> bool {
	if !settings.enabled || settings.minutes < MIN_INTERVAL_MINUTES ||
	   settings.minutes > MAX_INTERVAL_MINUTES || now < 0 {return false}
	last, present := previous.?
	return !present || (last >= 0 && now >= last && now - last >= settings.minutes * 60)
}

// Environment policy may further protect data. It cannot enable a category,
// unlink messages from result lifetimes, or lower a destructive limit.
automatic_narrow :: proc(base, effective: Policy, kind: Kind) -> bool {
	if kind == .User && base.independent != effective.independent {
		// A separate keep-forever policy can protect messages that used to
		// follow results. A separate active policy would widen the population.
		if base.independent || !effective.limits[.Messages].keep_forever {return false}
	}
	for category in Category {
		if kind == .Project && category != .Logs {continue}
		a, b := base.limits[category], effective.limits[category]
		if state_of(b) != .Active {continue}
		if state_of(a) != .Active {return false}
		if b.has_age && (!a.has_age || b.age_days < a.age_days) {return false}
		if b.has_bytes && (!a.has_bytes || b.bytes < a.bytes) {return false}
	}
	return true
}
