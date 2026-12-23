// Allocation-free report decisions for `noko session export`, `logs` and
// `monitor` (docs/migration/noko-session-export-logs-monitor.md). This package
// imports nothing. The host supplies plain facts after every scope and
// ownership check.
package sessionreport

Cause :: enum u8 {None, Succeeded, Cancelled, Failed, Step_Limit, Timeout, Stalled, Ambiguous, Exhausted, Internal, Out_Of_Memory}

Outcome :: enum u8 {None, Success, Failed, Internal, Out_Of_Memory, Cancelled, Timeout, Lost}

Session_Status :: enum u8 {Created, Running, Suspended, Completed, Failed, Cancelled}

// The committed evidence of one dispatched attempt.
Disposition :: enum u8 {Completed, Replaced, Open, Closed_Uncertain}

Execution_Status :: enum u8 {Running, Completed, Failed, Cancelled}

// First matching row of the session status table. header_only and parked
// count only for a nonterminal head.
session_status :: proc "contextless" (cause: Cause, header_only, parked: bool) -> Session_Status {
	switch cause {
	case .Succeeded: return .Completed
	case .Cancelled: return .Cancelled
	case .Failed, .Step_Limit, .Timeout, .Stalled, .Ambiguous, .Exhausted, .Internal, .Out_Of_Memory: return .Failed
	case .None:
	}
	if header_only {return .Created}
	if parked {return .Suspended}
	return .Running
}

// One row per dispatched attempt. ok is false for every combination outside
// the table, which the host reports as corrupt. outcome counts only for a
// completed attempt and must be None otherwise.
execution_status :: proc "contextless" (d: Disposition, outcome: Outcome, cause: Cause) -> (status: Execution_Status, ok: bool) {
	if d != .Completed && outcome != .None {return .Running, false}
	switch d {
	case .Completed:
		switch outcome {
		case .Success: return .Completed, true
		case .Failed, .Internal, .Out_Of_Memory, .Timeout: return .Failed, true
		case .Cancelled: return .Cancelled, true
		case .Lost: return .Running, cause != .None
		case .None: return .Running, false
		}
	case .Replaced: return .Failed, true
	case .Open: return .Running, cause == .None
	case .Closed_Uncertain: return .Running, cause != .None
	}
	return .Running, false
}

session_status_name :: proc "contextless" (s: Session_Status) -> string {
	switch s {
	case .Created: return "created"
	case .Running: return "running"
	case .Suspended: return "suspended"
	case .Completed: return "completed"
	case .Failed: return "failed"
	case .Cancelled: return "cancelled"
	}
	return "running"
}

execution_status_name :: proc "contextless" (s: Execution_Status) -> string {
	switch s {
	case .Running: return "running"
	case .Completed: return "completed"
	case .Failed: return "failed"
	case .Cancelled: return "cancelled"
	}
	return "running"
}

// Exact workflow equality. No filter keeps every candidate.
matches :: proc "contextless" (has_filter, equal: bool) -> bool {
	return !has_filter || equal
}

// Insert id into the ascending prefix ids[:n^]. A duplicate or a full buffer
// is refused and leaves the buffer unchanged.
sorted_insert :: proc "contextless" (ids: []u64, n: ^int, id: u64) -> bool {
	if n == nil || n^ < 0 || n^ >= len(ids) {return false}
	at := 0
	for at < n^ && ids[at] < id {at += 1}
	if at < n^ && ids[at] == id {return false}
	for j := n^; j > at; j -= 1 {ids[j] = ids[j - 1]}
	ids[at] = id
	n^ += 1
	return true
}

MAX_LIMIT_MS :: u64(max(i64))

// min(2^63 - 1, 1000 * seconds) without a wrapping multiply.
limit_ms :: proc "contextless" (seconds: u64) -> u64 {
	if seconds > MAX_LIMIT_MS / 1000 {return MAX_LIMIT_MS}
	return seconds * 1000
}

// Equality with the limit is fresh. No bound is always fresh. A bound without
// any event time is stale.
stale :: proc "contextless" (has_bound: bool, bound_seconds: u64, has_age: bool, age_ms: u64) -> bool {
	return has_bound && (!has_age || age_ms > limit_ms(bound_seconds))
}

// Elapsed whole milliseconds. A future event has age zero. The subtraction is
// done before truncation and is exact over the whole i64 domain.
age_from_ns :: proc "contextless" (now_ns, event_ns: i64) -> u64 {
	if event_ns >= now_ns {return 0}
	return (u64(now_ns) - u64(event_ns)) / 1_000_000
}

// Logs keep one value for each present key, including null.
log_included :: proc "contextless" (key_present: bool) -> bool {
	return key_present
}

// Imported executions are not new, even with a null import value.
new_execution :: proc "contextless" (import_key_present: bool) -> bool {
	return !import_key_present
}

// Failed and cancelled attempts are not gate visits.
gate_visit :: proc "contextless" (status: Execution_Status) -> bool {
	return status != .Failed && status != .Cancelled
}

// Backend events kept for one dispatched attempt.
RECENT_EVENT_LIMIT :: 20

// Closed public classes of a stored backend event. None is never stored.
Event_Class :: enum u8 {None, Output, Snapshot, Warning, Usage, Other}

// The public object name of a stored class.
event_class_name :: proc "contextless" (c: Event_Class) -> string {
	switch c {
	case .None: return ""
	case .Output: return "output"
	case .Snapshot: return "snapshot"
	case .Warning: return "warning"
	case .Usage: return "usage"
	case .Other: return "other"
	}
	return ""
}

// The last RECENT_EVENT_LIMIT classes, oldest first. Unused slots are None.
Recent :: struct {
	items: [RECENT_EVENT_LIMIT]Event_Class,
	n:     int,
}

recent_push :: proc "contextless" (r: ^Recent, c: Event_Class) {
	if c == .None {return}
	if r.n == len(r.items) {
		for i in 1 ..< len(r.items) {r.items[i - 1] = r.items[i]}
		r.n -= 1
	}
	r.items[r.n] = c
	r.n += 1
}

// Folding bounded batch suffixes equals trimming the whole sequence once.
recent_fold :: proc "contextless" (r: ^Recent, batch: Recent) {
	items := batch.items
	for c in items[:clamp(batch.n, 0, len(items))] {recent_push(r, c)}
}

// Keep only the newest `keep` classes.
recent_keep :: proc "contextless" (r: ^Recent, keep: int) {
	k := clamp(keep, 0, r.n)
	kept: Recent
	for i in r.n - k ..< r.n {recent_push(&kept, r.items[i])}
	r^ = kept
}

// Pending classes ride only on a record of their own dispatched attempt.
batch_owned :: proc "contextless" (dispatched, owner_is_live: bool, pending: int) -> bool {
	return dispatched && owner_is_live && pending > 0
}

// A stored batch of `count` consecutive callbacks ending at `last` follows the
// previous one of the same attempt. A skipped prefix is valid only in front of
// a full retained suffix.
batch_follows :: proc "contextless" (previous, last: u64, count: int) -> bool {
	if count < 1 || count > RECENT_EVENT_LIMIT || last < u64(count) {return false}
	before := last - u64(count)
	if before == previous {return true}
	return before > previous && count == RECENT_EVENT_LIMIT
}

// Publish only after every stage held. Any other combination discards the
// report.
publication :: proc "contextless" (args_ok, input_confirmed, supported, staged, final_confirmed: bool, published: int) -> bool {
	return args_ok && input_confirmed && supported && staged && final_confirmed && published == 0
}
