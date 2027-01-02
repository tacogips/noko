package quotaquery

import "core:sync"
import q "../agentquota"

@(private)
candidate_locked :: proc(o: ^Owner, p: Poll, acquired: q.Outcome) -> Result {
	if !matches_locked(o, p) { return {code = .Superseded, cleanup = acquired.cleanup} }
	switch o.phase {
	case .Idle: return {code = .Superseded, cleanup = acquired.cleanup}
	case .Pending, .Acquiring: return {code = .In_Progress, cleanup = acquired.cleanup}
	case .Stopped:
		if o.acquired.code != .Invalid {
			return {code = o.acquired.code, cleanup = o.acquired.cleanup}
		}
		return {code = o.cause, cleanup = acquired.cleanup}
	case .Consumed: return {code = .Already_Claimed, cleanup = acquired.cleanup}
	case .Ready:
	}
	if acquired != o.acquired || acquired != q.read(&o.reader, p.ticket) {
		return {code = .Mismatched_Response, cleanup = o.acquired.cleanup}
	}
	if acquired.code != .Ok { return {code = acquired.code, cleanup = acquired.cleanup} }
	if has_cleanup_failure(acquired.cleanup) { return {code = .Cleanup_Failed, cleanup = acquired.cleanup} }
	if acquired.snapshot.key != p.ticket.key { return {code = .Mismatched_Response} }
	headroom, ok := checked_headroom(acquired.snapshot)
	if !ok { return {code = .Malformed} }
	return {code = .Ok, snapshot = acquired.snapshot, headroom = headroom}
}

prepare :: proc(o: ^Owner, p: Poll, acquired: q.Outcome) -> Result {
	if o == nil { return {code = .Invalid, cleanup = acquired.cleanup} }
	sync.mutex_lock(&o.mutex)
	defer sync.mutex_unlock(&o.mutex)
	result := candidate_locked(o, p, acquired)
	if result.code == .Ok {
		_, code := time_check_locked(o, p.deadline_ms)
		if code != .Ok {
			stop_poll_locked(o, code)
			return {code = code, cleanup = acquired.cleanup}
		}
	}
	return result
}

// The host holds its trusted catalog observation while calling publish.
// The Result must match the staged candidate before releasing staged bytes.
publish :: proc(o: ^Owner, p: Poll, acquired: q.Outcome, fence: Fence) -> Result {
	if o == nil { return {code = .Invalid, cleanup = acquired.cleanup} }
	sync.mutex_lock(&o.mutex)
	defer sync.mutex_unlock(&o.mutex)
	result := candidate_locked(o, p, acquired)
	if !matches_locked(o, p) || o.phase != .Ready { return result }

	cause := q.Code.Ok
	if !fence.catalog_match || fence.authority_epoch != p.binding_epoch {
		cause = .Superseded
	} else if fence.stopped || !fence.live_attempt {
		cause = .Cancelled
	} else {
		_, cause = time_check_locked(o, min(p.deadline_ms, fence.deadline_ms))
	}
	if cause == .Superseded || (cause != .Ok && result.code == .Ok) {
		result = {code = cause, cleanup = result.cleanup}
	}
	q.revoke(&o.reader)
	if cause == .Superseded { o.binding = {} }
	o.phase, o.cause, o.acquired = .Consumed, result.code, {}
	return result
}
