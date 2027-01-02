package quotaquery

import "core:sync"
import q "../agentquota"

GRANT_MS :: 30_000
BUDGET_MS :: 10_000
MAX_AGE_MS :: 300_000
MAX_EPOCH_MS :: 253_402_300_799_999
MAX_MEASURE :: 1_000_000_000_000_000
PERCENT_FULL :: 100_000_000

Selector :: struct {
	profile: [32]u8,
	profile_len: u8,
	route: q.Route,
	source: q.Source,
}

// Trusted local authority. Path strings are borrowed through select_poll.
// Their contents are copied before starting acquisition.
Binding :: struct {
	selector: Selector,
	account, catalog_revision, member_generation, epoch, expiry_ms: u64,
	executable, cwd, home: string,
}

Poll :: struct {
	owner_epoch: u64,
	selector: Selector,
	binding_epoch: u64,
	ticket: q.Ticket,
	deadline_ms: u64,
}

// The trusted host supplies copied facts at its locked catalog observation.
// deadline_ms is an absolute monotonic deadline on the owner's clock.
Fence :: struct {
	authority_epoch: u64,
	catalog_match, live_attempt: bool,
	deadline_ms: u64,
	stopped: bool,
}

Headroom :: struct {
	present: bool,
	remaining_numerator, remaining_denominator: u64,
	rate_limited: bool,
	reset_ms: q.Optional_U64,
}

Result :: struct {
	code: q.Code,
	cleanup: q.Cleanup,
	snapshot: q.Snapshot,
	headroom: Headroom,
}

View :: struct {
	vendor, status: string,
	snapshot: q.Snapshot,
	headroom: Headroom,
}

// Host callback on the supervising thread only, before launch, during the
// wait and after join. Return Ok to continue or a closed failure code to stop.
Observe :: struct {
	ctx: rawptr,
	check: proc(ctx: rawptr, poll: Poll) -> q.Code,
}

@(private)
Phase :: enum { Idle, Pending, Acquiring, Ready, Stopped, Consumed }

@(private)
Selected_Binding :: struct {
	selector: Selector,
	account, catalog_revision, member_generation, epoch, expiry_ms: u64,
	paths: [3]q.Path,
}

// Stable, noncopyable storage. The host keeps it and its clock context alive
// through all entered calls. Stop admission and drain before releasing either.
Owner :: struct {
	mutex: sync.Mutex,
	drained: sync.Cond,
	reader: q.Reader,
	clock_mutex: sync.Mutex,
	clock: q.Clock,
	last_ms: u64,
	has_time: bool,
	epoch, generation, grant_id: u64,
	binding: Selected_Binding,
	poll: Poll,
	expiry_ms: u64,
	phase: Phase,
	cause: q.Code,
	acquired: q.Outcome,
	active: int,
	closing: bool,
}
