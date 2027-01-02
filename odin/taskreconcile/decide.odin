// Pure decisions of `noko task reconcile` (docs/migration/noko-task-reconcile.md).
// No clock, filesystem, database, environment or host import lives here.
package taskreconcile

// The largest counter that fits the signed database columns.
MAX_COUNTER :: max(i64)

Refusal :: enum u8 {
	None,
	Not_Found,
	Bad_Expiry,
	Not_Expired,
	Inconsistent,
	Bad_Counter,
	Fence_Overflow,
	Version_Overflow,
	Missing_Launch,
	Session_Unreadable,
	Session_Unfenceable,
	Claim_Conflict,
	Cancellation_Pending,
}

refusal_message :: proc(r: Refusal) -> string {
	switch r {
	case .None:                 return ""
	case .Not_Found:            return "live leased attempt not found"
	case .Bad_Expiry:           return "invalid lease expiry"
	case .Not_Expired:          return "lease has not expired"
	case .Inconsistent:         return "inconsistent task or attempt record"
	case .Bad_Counter:          return "fence or version out of range"
	case .Fence_Overflow:       return "fence overflow"
	case .Version_Overflow:     return "version overflow"
	case .Missing_Launch:       return "missing launch metadata"
	case .Session_Unreadable:   return "session missing or failed verification"
	case .Session_Unfenceable:  return "session cannot be fenced"
	case .Claim_Conflict:       return "invocation conflict"
	case .Cancellation_Pending: return "session cancellation is pending"
	}
	return "reconcile refused"
}

// The observations of one leased attempt. Session facts describe the stored
// snapshot after its integrity was verified.
Facts :: struct {
	found:            bool,
	expiry_valid:     bool,
	expires, now:     Instant,
	consistent:       bool,
	task_fence:       i64,
	lease_fence:      i64,
	version:          i64,
	has_launch:       bool,
	session_readable: bool,
	session_terminal: bool,
	session_future:   bool,
	linked_child:     bool,
	pending_cancel:   bool,
	pending_handover: bool,
}

// fence and version are meaningful only when refusal is None.
Decision :: struct {
	refusal: Refusal,
	fence:   i64,
	version: i64,
}

decide :: proc(f: Facts) -> Decision {
	r := Refusal.None
	switch {
	case !f.found: r = .Not_Found
	case !f.expiry_valid: r = .Bad_Expiry
	case !before(f.expires, f.now): r = .Not_Expired
	case !f.consistent: r = .Inconsistent
	case f.task_fence < 0 || f.lease_fence < 0 || f.version < 0: r = .Bad_Counter
	case max(f.task_fence, f.lease_fence) == MAX_COUNTER: r = .Fence_Overflow
	case f.version == MAX_COUNTER: r = .Version_Overflow
	case !f.has_launch: r = .Missing_Launch
	case !f.session_readable: r = .Session_Unreadable
	case f.session_terminal || f.session_future: r = .Session_Unfenceable
	case f.linked_child: r = .Claim_Conflict
	case f.pending_cancel || f.pending_handover: r = .Cancellation_Pending
	}
	if r != .None {return {refusal = r}}
	return {fence = max(f.task_fence, f.lease_fence) + 1, version = f.version + 1}
}
