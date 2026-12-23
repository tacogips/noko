#+build darwin
package runhost

// The one typed read behind `noko session health`, the two GraphQL helpers and
// the activity loopback mode (docs/migration/noko-session-activity.md). It
// reuses the confirmed monitored progress read and samples UTC once per
// report. It never opens an owner, repairs, writes or launches.

import sv "../sessionview"

// The report clock. Tests inject their own.
Activity_Clock :: #type proc(ctx: rawptr) -> sv.Event_Time

// Allowlisted scalars only. The view and the age are meaningful only for Ok.
Activity_Report :: struct {
	view:      Session_View,
	code:      sv.Code,
	absent:    bool, // a valid store has no directory for the run
	age_known: bool,
	age_ms:    u64,
	activity:  sv.Activity,
}

session_activity_clock :: proc(ctx: rawptr) -> sv.Event_Time {
	return utc_event_time()
}

session_activity_read :: proc(root: string, id: u64, clock: Activity_Clock = session_activity_clock, clock_ctx: rawptr = nil) -> (report: Activity_Report) {
	report.view, report.code = progress_view_read(root, id, &report.absent)
	if report.code != .Ok {
		report.view = {}
		return
	}
	last: sv.Event_Time
	if report.view.observed {
		last = sv.event_time_of(report.view.observed_ms)
	}
	now: sv.Event_Time
	if clock != nil {
		now = clock(clock_ctx)
	}
	report.age_ms, report.age_known = sv.event_age(last, now)
	report.activity = sv.activity_of(report.age_ms, report.age_known)
	return
}
