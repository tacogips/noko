package eventsserve

// The --limit countdown. Dispatched and suppressed events both count.

Limit_Tracker :: struct {
	enabled:   bool,
	stopped:   bool,
	remaining: int,
	processed: int,
}

// Zero means no limit.
limit_init :: proc(limit: int) -> Limit_Tracker {
	return {enabled = limit > 0, remaining = limit}
}

// Accounts for one admitted event. A stopped tracker refuses it and changes
// nothing.
limit_step :: proc(t: ^Limit_Tracker) -> bool {
	if t.stopped {
		return false
	}
	t.processed += 1
	if t.enabled {
		t.remaining -= 1
		t.stopped = t.remaining == 0
	}
	return true
}

limit_cancel :: proc(t: ^Limit_Tracker) {
	t.stopped = true
}
