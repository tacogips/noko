package sessionview

// Pure decisions of the session activity reports (see
// docs/migration/noko-session-activity.md). No IO, no allocation and no import.
// The producer, the shared read, the hosts and the replay call the same
// procedures.

// Largest event or clock millisecond. The pinned JSON integer is signed 64-bit.
TIME_MS_MAX :: u64(max(i64))

// Inclusive limits of the two named activity ranges.
ACTIVE_MAX_MS :: u64(30000)
QUIET_MAX_MS :: u64(180000)

// An optional Unix millisecond. Presence is separate so that zero is a time.
Event_Time :: struct {
	present: bool,
	ms:      u64,
}

// A millisecond above the bound is absent, never wrapped.
event_time_of :: proc "contextless" (ms: u64) -> Event_Time {
	if ms > TIME_MS_MAX { return {} }
	return {present = true, ms = ms}
}

// Checked conversion of a UTC instant. A negative instant is absent.
event_time_from_unix_nanos :: proc "contextless" (nanos: i64) -> Event_Time {
	if nanos < 0 { return {} }
	return event_time_of(u64(nanos / 1_000_000))
}

// The maximum of the present times. Arrival order does not matter.
fold_event_time :: proc "contextless" (a, b: Event_Time) -> Event_Time {
	if !a.present { return b }
	if !b.present { return a }
	return b if b.ms > a.ms else a
}

Activity :: enum u8 {
	Unknown,
	Active,
	Quiet,
	Stalled_Suspect,
}

activity_name :: proc "contextless" (a: Activity) -> string {
	switch a {
	case .Unknown: return "unknown"
	case .Active: return "active"
	case .Quiet: return "quiet"
	case .Stalled_Suspect: return "stalled-suspect"
	}
	return "unknown"
}

// Age of the latest event at `now`. A missing event or clock is unknown. An
// event in the future has age zero.
event_age :: proc "contextless" (last, now: Event_Time) -> (age_ms: u64, known: bool) {
	if !last.present || !now.present || last.ms > TIME_MS_MAX || now.ms > TIME_MS_MAX { return 0, false }
	if last.ms >= now.ms { return 0, true }
	return now.ms - last.ms, true
}

activity_of :: proc "contextless" (age_ms: u64, known: bool) -> Activity {
	if !known { return .Unknown }
	if age_ms <= ACTIVE_MAX_MS { return .Active }
	if age_ms <= QUIET_MAX_MS { return .Quiet }
	return .Stalled_Suspect
}

// The one operator grant of an activity launch.
Activity_Grant :: enum u8 {
	None,
	Health,
	Progress,
}

activity_grant_of :: proc "contextless" (name: string) -> Activity_Grant {
	switch name {
	case "health": return .Health
	case "progress": return .Progress
	}
	return .None
}

activity_field :: proc "contextless" (g: Activity_Grant) -> string {
	switch g {
	case .Health: return "sessionHealth"
	case .Progress: return "sessionProgress"
	case .None:
	}
	return ""
}

Activity_Ctx :: struct {
	principal_ok: bool,
	tuple_ok:     bool,
	is_query:     bool,
	// Health: exactly one sessionId equal to the canonical launch id.
	// Progress: no argument.
	args_ok:      bool,
	field:        string,
}

activity_admit :: proc "contextless" (g: Activity_Grant, q: Activity_Ctx) -> bool {
	if g == .None || !q.principal_ok || !q.tuple_ok || !q.is_query || !q.args_ok { return false }
	return q.field == activity_field(g)
}

// The publication decision after the one read. Health has no refusal envelope,
// so only a confirmed view is published. Progress publishes its typed refusal.
activity_publication :: proc "contextless" (g: Activity_Grant, granted: bool, code: Code, projected: bool, reads: int) -> Publication {
	p := publication(granted, code, projected, reads)
	if g == .None || (g == .Health && p == .Refusal) { return .None }
	return p
}
