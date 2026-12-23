// Pure decisions of `noko session reconcile` and `noko session prune`. The
// Darwin host and the ITF replay share these procedures. Nothing here reads a
// store, a clock or a file, and nothing allocates.
// See docs/migration/noko-session-maintenance.md.
package sessionmaintenance

MS_PER_HOUR :: 3_600_000
DEFAULT_HOURS :: 24
DEFAULT_MAX_FAMILIES :: 100

// One monotonic observation against the last committed tick of a run.
Clock :: struct {
	same_boot:       bool,
	now_ms, tick_ms: u64,
}

// The ownership and revision fence of one selected identity.
Fence :: struct {
	owner_held:                  bool,
	expected_revision, revision: u64,
}

// False when the hours cannot be expressed in milliseconds.
hours_ms :: proc "contextless" (hours: u64) -> (ms: u64, ok: bool) {
	if hours > max(u64) / MS_PER_HOUR {
		return 0, false
	}
	return hours * MS_PER_HOUR, true
}

// Inclusive age. A lost or regressed clock proves nothing.
old_enough :: proc "contextless" (c: Clock, hours: u64) -> bool {
	need, ok := hours_ms(hours)
	return ok && c.same_boot && c.now_ms >= c.tick_ms && c.now_ms - c.tick_ms >= need
}

Reconcile_Facts :: struct {
	fence:        Fence,
	clock:        Clock,
	hours:        u64,
	terminal:     bool,
	supported:    bool, // ordinary local literal run
	idle:         bool, // no active entry and no pending question
	task_free:    bool,
	timeout_next: bool, // recovery would commit exactly the terminal Timeout
	apply:        bool,
}

Reconcile_Reason :: enum u8 {
	Protected,
	Candidate,
	Changed,
	Locked,
}

Reconcile_Decision :: struct {
	reason: Reconcile_Reason,
	commit: bool,
}

reconcile_decide :: proc "contextless" (f: Reconcile_Facts) -> Reconcile_Decision {
	if !f.fence.owner_held {
		return {reason = .Locked}
	}
	if f.fence.revision != f.fence.expected_revision {
		return {reason = .Changed}
	}
	// Age alone never authorizes a stop. The deadline must have expired too.
	if f.terminal || !f.supported || !f.idle || !f.task_free || !f.timeout_next ||
	   !old_enough(f.clock, f.hours) {
		return {reason = .Protected}
	}
	return {reason = .Candidate, commit = f.apply}
}

// One row of the configured database. Zero values deny the write.
Sqlite_Reconcile_Facts :: struct {
	local_owner, locked, retired:                 bool,
	expected_running, observed_running:           bool,
	// False when either the stored status or updatedAt differs from the selection.
	status_unchanged, updated_at_unchanged:       bool,
	old_enough_utc, apply:                        bool,
}

Sqlite_Reconcile_Reason :: enum u8 {
	Protected,
	Candidate,
	Changed,
	Locked_Or_Retired,
}

Sqlite_Reconcile_Decision :: struct {
	reason: Sqlite_Reconcile_Reason,
	commit: bool,
}

sqlite_reconcile_decide :: proc "contextless" (f: Sqlite_Reconcile_Facts) -> Sqlite_Reconcile_Decision {
	if !f.local_owner {return {reason = .Protected}}
	if f.locked || f.retired {return {reason = .Locked_Or_Retired}}
	if !f.status_unchanged || !f.updated_at_unchanged {return {reason = .Changed}}
	if !f.expected_running || !f.observed_running || !f.old_enough_utc {return {reason = .Protected}}
	return {reason = .Candidate, commit = f.apply}
}

// What the ownership marker inside an artifact directory proves.
Marker :: enum u8 {
	Absent,
	Match,
	Foreign,
	Unreadable,
}

Keep :: enum u8 {
	None,
	Not_Bound,
	Foreign,
	Unreadable,
}

// The historical skippedArtifacts reason strings.
keep_text :: proc "contextless" (k: Keep) -> string {
	switch k {
	case .None:
		return ""
	case .Not_Bound:
		return "artifactRootNotBoundToStore"
	case .Foreign:
		return "artifactOwnedByAnotherStore"
	case .Unreadable:
		return "artifactOwnerUnreadable"
	}
	return ""
}

// The marker decides before the layout does.
ownership :: proc "contextless" (marker: Marker, exclusive_layout: bool) -> Keep {
	switch marker {
	case .Match:
		return .None
	case .Foreign:
		return .Foreign
	case .Unreadable:
		return .Unreadable
	case .Absent:
		return .None if exclusive_layout else .Not_Bound
	}
	return .Unreadable
}

Prune_Facts :: struct {
	fence:            Fence,
	clock:            Clock,
	hours:            u64,
	terminal:         bool, // confirmed terminal head that stays retained
	supported:        bool,
	independent:      bool, // no dependant or linked run in the whole store
	task_free:        bool,
	selected:         bool, // passes the workflow selectors
	present:          bool, // the artifact directory exists
	marker:           Marker,
	exclusive_layout: bool,
	remaining:        u64, // family limit still available
	apply:            bool,
}

Prune_Reason :: enum u8 {
	Protected,
	Changed,
	Locked,
	Absent,
	Kept,
	Over_Limit,
	Eligible,
}

Prune_Decision :: struct {
	reason:    Prune_Reason,
	keep:      Keep, // only with Kept
	remove:    bool,
	remaining: u64, // kept and absent entries never spend the limit
}

prune_decide :: proc "contextless" (f: Prune_Facts) -> Prune_Decision {
	d := Prune_Decision{remaining = f.remaining}
	switch {
	case !f.fence.owner_held:
		d.reason = .Locked
	case f.fence.revision != f.fence.expected_revision:
		d.reason = .Changed
	case !f.terminal || !f.supported || !f.independent || !f.task_free || !f.selected ||
	     !old_enough(f.clock, f.hours):
		d.reason = .Protected
	case !f.present:
		d.reason = .Absent
	case ownership(f.marker, f.exclusive_layout) != .None:
		d.reason, d.keep = .Kept, ownership(f.marker, f.exclusive_layout)
	case f.remaining == 0:
		d.reason = .Over_Limit
	case:
		d.reason, d.remove, d.remaining = .Eligible, f.apply, f.remaining - 1
	}
	return d
}

// Oldest eligible terminal tick first, then numeric run id.
candidate_before :: proc "contextless" (a_tick, a_id, b_tick, b_id: u64) -> bool {
	return a_tick < b_tick || (a_tick == b_tick && a_id < b_id)
}
