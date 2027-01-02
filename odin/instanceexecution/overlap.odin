package instanceexecution

MAX_CONCURRENT :: 3

Overlap_Mode :: enum u8 {None, Concurrent_Run, Future_Reload}

// Count may exceed available slots when reading an older or inconsistent
// projection. Order is the store's admission order.
Cohort :: struct {
	sessions: [MAX_CONCURRENT]u64,
	count: int,
	starting, inconsistent: bool,
}

cohort_add :: proc "contextless" (cohort: ^Cohort, record: Record, retired: bool, row, next: u64) {
	if !active(record.phase) {return}
	if retired || record.session == 0 || (next != 0 && record.session >= next) ||
	   record.revision == 0 || record.revision > row || record.selected.revision == {} || record.selected.instance == {} {
		cohort.inconsistent = true
	}
	if cohort.count < len(cohort.sessions) {
		if cohort.count > 0 && cohort.sessions[cohort.count - 1] >= record.session {cohort.inconsistent = true}
		cohort.sessions[cohort.count] = record.session
	}
	cohort.count += 1
	cohort.starting = cohort.starting || record.phase == .Starting
}

// Only the admitted native modes can bypass default single-flight. The caller
// supplies the full locked cohort after checking the frozen key and selection.
decide_overlap :: proc "contextless" (c: Context, r: Request, mode: Overlap_Mode, cohort: Cohort) -> Decision {
	if !c.authorized {return refuse(.Denied)}
	if !c.live {return refuse(.Not_Found)}
	if r.expected != c.row {return refuse(.Stale)}
	if cohort.inconsistent || cohort.count < 0 || cohort.count > MAX_CONCURRENT {return refuse(.Invalid)}
	if (cohort.count == 0) != (c.held.session == 0) {return refuse(.Invalid)}
	if cohort.count > 0 && cohort.sessions[cohort.count-1] != c.held.session {return refuse(.Invalid)}
	switch mode {
	case .Concurrent_Run:
		if r.op != .Run {return refuse(.Invalid)}
		if cohort.count == MAX_CONCURRENT {return refuse(.Busy)}
	case .Future_Reload:
		if r.op != .Reload {return refuse(.Invalid)}
		if cohort.starting {return refuse(.Busy)}
	case .None:
		return refuse(.Invalid)
	}
	return decide_with_policy(c, r, true)
}
