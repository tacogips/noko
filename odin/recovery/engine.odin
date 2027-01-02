package recovery

import fr "../flowrun"
import rs "../runstate"

@(private)
add_u64 :: proc "contextless" (a, b: u64) -> (u64, bool) {
	if a > max(u64) - b {return 0, false}
	return a + b, true
}

@(private)
live_index :: proc(e: ^Engine) -> int {
	for i in 0 ..< int(e.attempt_n) {
		#partial switch e.attempts[i].phase {
		case .Claimed, .Started, .Stopping: return i
		}
	}
	return -1
}

@(private)
find_attempt :: proc(e: ^Engine, key: rs.Key) -> int {
	for i in 0 ..< int(e.attempt_n) {
		if e.attempts[i].key == key {return i}
	}
	return -1
}

@(private)
find_receipt :: proc(e: ^Engine, id: u64) -> int {
	for i in 0 ..< int(e.receipt_n) {
		if e.receipts[i].id == id {return i}
	}
	return -1
}

@(private)
ref_used :: proc(e: ^Engine, ref: u64) -> bool {
	for i in 0 ..< int(e.attempt_n) {
		a := &e.attempts[i]
		if a.grant_ref == ref || a.charge_ref == ref {return true}
		for j in 0 ..< int(a.nudges) {
			n := &e.nudges[i][j]
			if n.grant_ref == ref || n.charge_ref == ref {return true}
		}
	}
	return false
}

@(private)
auth_equal :: proc(a, b: Auth) -> bool {
	return a.request == b.request && a.key == b.key && a.input_rev == b.input_rev &&
	       a.route == b.route && a.revision == b.revision && a.grant_ref == b.grant_ref &&
	       a.charge_ref == b.charge_ref && a.units == b.units && a.limit == b.limit
}

// Field-wise so struct padding never decides an intent comparison.
@(private)
request_equal :: proc(a, b: Request) -> bool {
	return a.id == b.id && a.op == b.op && a.key == b.key && a.parent == b.parent &&
	       a.seq == b.seq && a.input_rev == b.input_rev && a.final_bytes == b.final_bytes &&
	       auth_equal(a.auth, b.auth) && a.progress == b.progress && a.outcome == b.outcome &&
	       a.nudge == b.nudge && a.ordinal == b.ordinal && a.cost.present == b.cost.present &&
	       a.cost.units == b.cost.units
}

Field_Bit :: enum u8 {Key, Parent, Seq, Input, Bytes, Auth, Progress, Outcome, Nudge, Ordinal, Cost}

// Only the fields an operation owns may be nonzero.
@(private)
canonical :: proc(r: Request) -> bool {
	if r.id == 0 || u8(r.op) > u8(max(Op)) {return false}
	allow: bit_set[Field_Bit]
	switch r.op {
	case .None: return false
	case .Claim: allow = {.Key, .Input, .Bytes, .Auth}
	case .Retry: allow = {.Key, .Parent, .Input, .Bytes, .Auth}
	case .Start, .Heartbeat:
		allow = {.Key, .Seq}
		if r.seq == 0 {return false}
	case .Progress:
		allow = {.Key, .Seq, .Progress}
		if r.seq == 0 || r.progress == .None || u8(r.progress) > u8(max(Progress_Kind)) {return false}
	case .Tick: allow = {.Auth}
	case .Nudge_Result:
		allow = {.Key, .Ordinal, .Nudge}
		if r.ordinal == 0 || r.nudge == .None || u8(r.nudge) > u8(max(Nudge_Result)) {return false}
	case .Complete:
		allow = {.Key, .Seq, .Outcome}
		if r.seq == 0 || r.outcome == .None || u8(r.outcome) > u8(max(Outcome)) {return false}
	case .Stop_Confirmed: allow = {.Key}
	case .Usage:
		allow = {.Key, .Cost}
		if !r.cost.present && r.cost.units != 0 {return false}
	}
	if .Key not_in allow && r.key != (rs.Key{}) {return false}
	if .Parent not_in allow && r.parent != (rs.Key{}) {return false}
	if .Seq not_in allow && r.seq != 0 {return false}
	if .Input not_in allow && r.input_rev != 0 {return false}
	if .Bytes not_in allow && r.final_bytes != 0 {return false}
	if .Auth not_in allow && !auth_equal(r.auth, Auth{}) {return false}
	if .Progress not_in allow && r.progress != .None {return false}
	if .Outcome not_in allow && r.outcome != .None {return false}
	if .Nudge not_in allow && r.nudge != .None {return false}
	if .Ordinal not_in allow && r.ordinal != 0 {return false}
	if .Cost not_in allow && (r.cost.present || r.cost.units != 0) {return false}
	return true
}

@(private)
keyed :: proc(op: Op) -> bool {
	#partial switch op {
	case .Tick: return false
	}
	return true
}

@(private)
seal :: proc(s: ^Engine, req: Request, r: ^Result, attempt: int) {
	r.committed = true
	if s.receipt_n >= MAX_REQUESTS {return}
	s.receipts[s.receipt_n] = Receipt{
		id = req.id, intent = req, revision = s.revision + 1, status = r.status,
		reason = r.reason, effect = r.effect, attempt = u32(attempt + 1),
	}
	s.receipt_n += 1
	r.receipt = s.receipt_n
}

@(private)
admit_room :: proc(s: ^Engine) -> bool {
	return s.receipt_n + SETTLE_RESERVE <= MAX_REQUESTS
}

@(private)
settle_room :: proc(s: ^Engine) -> bool {
	return s.receipt_n < MAX_REQUESTS
}

@(private)
latch :: proc(s: ^Engine, cause: Cause, reason: Stop_Reason) -> Effect {
	if s.cause != .None {return {}}
	s.cause = cause
	s.next = .None
	i := live_index(s)
	if i < 0 {return {}}
	a := &s.attempts[i]
	if a.phase == .Stopping {return {}}
	a.phase = .Stopping
	a.stop = reason
	return Effect{kind = .Stop_Attempt, key = a.key, reason = reason}
}

@(private)
worker_ok :: proc(s: ^Engine, v: ^View, key: rs.Key, phase: rs.Active_Phase) -> bool {
	_, ok := rs.worker_slot(s.header, v.sched, v.active, key, phase)
	return ok
}

@(private)
auth_check :: proc(s: ^Engine, v: ^View, id: u64, key: rs.Key, input_rev: u64, a: Auth) -> Reason {
	if a.request != id || a.key != key || a.input_rev != input_rev || v.route == 0 ||
	   a.route != v.route || a.revision != v.head_revision || a.grant_ref == 0 ||
	   a.charge_ref == 0 || a.grant_ref == a.charge_ref {
		return .Auth_Binding
	}
	if a.units == 0 {return .Auth_Units}
	if ref_used(s, a.grant_ref) || ref_used(s, a.charge_ref) {return .Auth_Reused}
	return .None
}

@(private)
denied :: proc(r: Result, reason: Reason) -> Result {
	out := r
	out.status, out.reason, out.effect = .Denied, reason, {}
	return out
}

// The package test entry for the first claim rule.
@(private)
resolve_first_claim :: proc(s: ^Engine, req: Request) -> (mode: Mode, why: Reason) {
	return resolve_launch_mode(s, req)
}

// Which attempt mode a Claim or Retry request asks for, or the denial reason.
@(private = "file")
resolve_launch_mode :: proc(s: ^Engine, req: Request) -> (mode: Mode, why: Reason) {
	if req.op == .Claim {
		if s.attempt_n == 0 {
			// Host recovery rotates an unclaimed reservation to a higher
			// attempt of the same ticket. That key may take the first claim.
			// An older attempt or another ticket stays refused.
			if req.key.identity != s.first.identity || req.key.ticket != s.first.ticket ||
			   req.key.attempt < s.first.attempt {
				return .Initial, .Not_Fresh
			}
			return .Initial, .None
		}
		#partial switch s.next {
		case .Rerun: return .Rerun, .None
		case .Handover: return .Handover, .None
		}
		return .Initial, .Not_Retryable
	}
	if s.attempt_n == 0 || s.next != .Explicit {return .Initial, .Not_Retryable}
	if req.parent != s.attempts[s.attempt_n - 1].key {return .Initial, .Not_Retryable}
	return .Explicit, .None
}

// Local preflight overflow after final redacted assembly: no launch, no
// charge, no automatic retry. The row stays visible.
@(private = "file")
record_local_overflow :: proc(s: ^Engine, req: Request, now: u64, mode: Mode, idx: int, r0: Result) -> Result {
	r := r0
	if idx == 0 {s.first = req.key}
	s.attempts[idx] = Attempt{
		key = req.key, mode = mode, phase = .Closed, result = .Local_Overflow,
		input_rev = req.input_rev, final_bytes = req.final_bytes, claim_ms = now,
	}
	s.attempt_n += 1
	s.next = .Explicit
	r.status, r.reason = .Applied, .Local_Overflow
	seal(s, req, &r, idx)
	return r
}

@(private)
launch :: proc(s: ^Engine, v: ^View, req: Request, now: u64, r0: Result) -> Result {
	r := r0
	if s.cause != .None {
		r.status, r.reason = .Frozen, .Closed
		return r
	}
	mode, why := resolve_launch_mode(s, req)
	if why != .None {return denied(r, why)}
	if live_index(s) >= 0 {return denied(r, .Not_Retryable)}
	if s.attempt_n >= MAX_ATTEMPTS {
		r.status, r.reason = .Capacity, .Attempt_Capacity
		return r
	}
	if req.key.attempt == 0 || find_attempt(s, req.key) >= 0 ||
	   (s.attempt_n > 0 && req.key.attempt <= s.attempts[s.attempt_n - 1].key.attempt) {
		r.status, r.reason = .Stale_Key, .Not_Fresh
		return r
	}
	if !admit_room(s) {
		r.status, r.reason = .Capacity, .Request_Capacity
		return r
	}
	if v.sched != nil && v.sched.admitted && v.sched.cause == .Step_Limit && !(req.auth.limit > v.sched.limit) {
		return denied(r, .Step_Limit)
	}
	if !worker_ok(s, v, req.key, .Reserved) {
		r.status, r.reason = .Stale_Key, .No_Reservation
		return r
	}
	if req.input_rev == 0 || req.final_bytes == 0 {
		r.status, r.reason = .Invalid, .Empty_Assembly
		return r
	}
	last: ^Attempt
	if s.attempt_n > 0 {last = &s.attempts[s.attempt_n - 1]}
	if mode == .Explicit && (last.result == .Local_Overflow || last.result == .Provider_Overflow) {
		if req.input_rev == last.input_rev {return denied(r, .Same_Input)}
		if req.final_bytes >= last.final_bytes {return denied(r, .Not_Smaller)}
	}
	idx := int(s.attempt_n)
	if req.final_bytes > s.policy.final_limit {
		return record_local_overflow(s, req, now, mode, idx, r)
	}
	if auth_why := auth_check(s, v, req.id, req.key, req.input_rev, req.auth); auth_why != .None {
		return denied(r, auth_why)
	}
	if mode != .Initial && s.allowance_used >= s.policy.max_replacements {
		if mode == .Explicit {s.cause = .Exhausted} else {s.cause = .Stalled}
		s.next = .None
		r = denied(r, .Allowance)
		r.cause = s.cause
		seal(s, req, &r, idx - 1)
		return r
	}
	if mode == .Explicit && v.prior.gate != nil && !fr.review_retry_allowed(v.prior.gate, v.prior.sched, false) {
		return denied(r, .Gate)
	}
	if v.retry_delay_ms > 0 && mode != .Initial {
		rem, _ := fr.remaining_ms(s.header.start_ms, now, s.header.deadline_ms)
		out := denied(r, .Delay)
		out.delay_ms = v.retry_delay_ms
		out.park = v.retry_delay_ms >= rem
		return out
	}
	if idx == 0 {s.first = req.key}
	s.attempts[idx] = Attempt{
		key = req.key, mode = mode, phase = .Claimed, input_rev = req.input_rev,
		final_bytes = req.final_bytes, grant_ref = req.auth.grant_ref, charge_ref = req.auth.charge_ref,
		claim_ms = now,
	}
	s.attempt_n += 1
	if mode != .Initial {s.allowance_used += 1}
	s.next = .None
	r.status, r.reason = .Applied, .None
	r.effect = Effect{kind = .Launch, key = req.key, mode = mode, input_rev = req.input_rev, final_bytes = req.final_bytes}
	seal(s, req, &r, idx)
	return r
}

@(private)
start :: proc(s: ^Engine, v: ^View, req: Request, now: u64, r0: Result) -> Result {
	r := r0
	i := find_attempt(s, req.key)
	if i < 0 {
		r.status, r.reason = .Stale_Key, .No_Reservation
		return r
	}
	a := &s.attempts[i]
	if a.launches != 0 || req.seq != a.last_seq + 1 {
		r.status, r.reason = .Bad_Sequence, .Malformed
		return r
	}
	if a.phase == .Claimed {
		if !worker_ok(s, v, req.key, .Reserved) && !worker_ok(s, v, req.key, .Dispatched) {
			r.status, r.reason = .Stale_Key, .No_Reservation
			return r
		}
		a.phase = .Started
		a.start_ms, a.last_progress_ms, a.last_heartbeat_ms = now, now, now
	} else if a.phase != .Stopping {
		r.status, r.reason = .Stale_Key, .Closed
		return r
	}
	if !settle_room(s) {
		r.status, r.reason = .Capacity, .Request_Capacity
		return r
	}
	a.launches = 1
	a.last_seq = req.seq
	r.status, r.reason = .Applied, .None
	seal(s, req, &r, i)
	return r
}

@(private)
live_started :: proc(s: ^Engine, v: ^View, req: Request, r: Result) -> (i: int, out: Result, ok: bool) {
	out = r
	if s.cause != .None {
		out.status, out.reason = .Frozen, .Closed
		return -1, out, false
	}
	i = find_attempt(s, req.key)
	if i < 0 {
		out.status, out.reason = .Stale_Key, .No_Reservation
		return -1, out, false
	}
	a := &s.attempts[i]
	if a.phase == .Stopping || a.phase == .Fenced {
		out.status, out.reason = .Late, .Late_Result
		return -1, out, false
	}
	if a.phase != .Started {
		out.status, out.reason = .Stale_Key, .Closed
		return -1, out, false
	}
	if !worker_ok(s, v, req.key, .Dispatched) {
		out.status, out.reason = .Stale_Key, .No_Reservation
		return -1, out, false
	}
	if req.seq != a.last_seq + 1 {
		out.status, out.reason = .Bad_Sequence, .Malformed
		return -1, out, false
	}
	return i, out, true
}

@(private)
heartbeat :: proc(s: ^Engine, v: ^View, req: Request, now: u64, r0: Result) -> Result {
	i, r, ok := live_started(s, v, req, r0)
	if !ok {return r}
	a := &s.attempts[i]
	// A heartbeat proves liveness only. No progress, grace or allowance moves.
	a.last_heartbeat_ms = now
	a.last_seq = req.seq
	r.status, r.reason, r.committed = .Applied, .None, true
	return r
}

@(private)
progress :: proc(s: ^Engine, v: ^View, req: Request, now: u64, r0: Result) -> Result {
	i, r, ok := live_started(s, v, req, r0)
	if !ok {return r}
	a := &s.attempts[i]
	a.last_heartbeat_ms = now
	a.last_progress_ms = now
	a.last_seq = req.seq
	a.epoch += 1
	// New work cancels an outstanding grace and defeats a known failure but
	// never refunds the charge already consumed.
	if a.nudges > 0 {
		n := &s.nudges[i][a.nudges - 1]
		if n.state == .Claimed || n.state == .Delivered || n.state == .Failed {n.state = .Answered}
	}
	r.status, r.reason, r.committed = .Applied, .None, true
	return r
}

// Escalate a stalled attempt: fence first, then replace.
@(private)
escalate :: proc(s: ^Engine, i: int, r0: Result, req: Request, v: ^View, definite_failure: bool) -> Result {
	r := r0
	a := &s.attempts[i]
	mode := Next.Handover
	if s.policy.strategy == .Rerun || v.session.state != .Live_Conversational || v.session.bound == 0 ||
	   definite_failure || s.policy.max_nudges == 0 {
		mode = .Rerun
	}
	if s.allowance_used >= s.policy.max_replacements {mode = .None}
	a.phase = .Stopping
	a.stop = .Stall
	a.plan = mode
	r.status, r.reason = .Applied, .Stalled
	r.effect = Effect{kind = .Stop_Attempt, key = a.key, reason = .Stall}
	seal(s, req, &r, i)
	return r
}

@(private)
capacity_result :: proc(r0: Result) -> Result {
	r := r0
	r.status, r.reason = .Capacity, .Request_Capacity
	return r
}

@(private)
tick :: proc(s: ^Engine, v: ^View, req: Request, now: u64, r0: Result) -> Result {
	r := r0
	i := live_index(s)
	if s.cause != .None || i < 0 || s.attempts[i].phase != .Started {
		r.status, r.reason, r.park = .Idle, .None, true
		return r
	}
	if !s.policy.enabled {
		r.status, r.reason = .Idle, .Monitoring_Off
		return r
	}
	a := &s.attempts[i]
	if now < a.last_progress_ms {
		r.status, r.reason = .Idle, .Clock
		return r
	}
	if a.nudges > 0 {
		nudge := &s.nudges[i][a.nudges - 1]
		#partial switch nudge.state {
		case .Claimed:
			// Delivery is bounded by grace from the claim. Silence is not safety.
			if now - nudge.claim_ms < s.policy.grace_ms {
				r.status, r.reason = .Idle, .None
				return r
			}
			if !settle_room(s) {return capacity_result(r)}
			eff := latch(s, .Uncertain, .Uncertain)
			r.status, r.reason, r.effect, r.cause = .Latched, .Uncertain, eff, s.cause
			seal(s, req, &r, i)
			return r
		case .Delivered:
			if now - nudge.delivery_ms < s.policy.grace_ms {
				r.status, r.reason = .Idle, .None
				return r
			}
			if !settle_room(s) {return capacity_result(r)}
			return escalate(s, i, r, req, v, false)
		case .Failed:
			if !settle_room(s) {return capacity_result(r)}
			return escalate(s, i, r, req, v, true)
		}
	}
	if now - a.last_progress_ms < s.policy.stall_ms {
		r.status, r.reason = .Idle, .None
		return r
	}
	can_nudge := s.policy.strategy == .Nudge && a.nudges < s.policy.max_nudges &&
	             v.session.state == .Live_Conversational && v.session.bound != 0
	if !can_nudge {
		if !settle_room(s) {return capacity_result(r)}
		return escalate(s, i, r, req, v, false)
	}
	if !admit_room(s) {return capacity_result(r)}
	if why := auth_check(s, v, req.id, a.key, a.input_rev, req.auth); why != .None {
		return denied(r, why)
	}
	a.nudges += 1
	s.nudges[i][a.nudges - 1] = Nudge{
		ordinal = a.nudges, state = .Claimed, claim_ms = now, epoch = a.epoch,
		grant_ref = req.auth.grant_ref, charge_ref = req.auth.charge_ref,
	}
	r.status, r.reason = .Applied, .None
	r.effect = Effect{kind = .Send_Nudge, key = a.key, ordinal = a.nudges}
	seal(s, req, &r, i)
	return r
}

@(private)
nudge_result :: proc(s: ^Engine, _: ^View, req: Request, now: u64, r0: Result) -> Result {
	r := r0
	i := find_attempt(s, req.key)
	if i < 0 {
		r.status, r.reason = .Stale_Key, .No_Reservation
		return r
	}
	a := &s.attempts[i]
	if a.nudges == 0 || req.ordinal != a.nudges {
		r.status, r.reason = .Superseded, .None
		return r
	}
	n := &s.nudges[i][req.ordinal - 1]
	if n.state != .Claimed {
		if s.header.watch != .Off && n.state == .Answered {
			// Output can answer a claim before the transport has resolved.
			// A watch still owes exactly one delivery receipt for that claim.
			for j in 0 ..< s.receipt_n {
				intent := s.receipts[j].intent
				if intent.op == .Nudge_Result && intent.key == req.key && intent.ordinal == req.ordinal {
					r.status, r.reason = .Superseded, .None
					return r
				}
			}
			if !settle_room(s) {return capacity_result(r)}
			r.status, r.reason = .Superseded, .None
			if req.nudge == .Unknown {
				r.effect = latch(s, .Uncertain, .Uncertain)
				r.status, r.reason, r.cause = .Latched, .Uncertain, s.cause
			}
			seal(s, req, &r, i)
			return r
		}
		r.status, r.reason = .Superseded, .None
		return r
	}
	if !settle_room(s) {
		r.status, r.reason = .Capacity, .Request_Capacity
		return r
	}
	// A latched or stopping attempt is already fenced: a late delivery or
	// failure report is superseded and never rewrites the fenced record, so
	// the committed state keeps satisfying validate() (delivery >= claim).
	if (req.nudge == .Delivered || req.nudge == .Failed) &&
	   (s.cause != .None || a.phase != .Started || now < n.claim_ms) {
		r.status, r.reason = .Superseded, .None
		return r
	}
	switch req.nudge {
	case .Delivered:
		n.state, n.delivery_ms = .Delivered, now
	case .Failed:
		n.state = .Failed
	case .Unknown, .None:
		// An unknown write blocks every further effect; fence and keep draining.
		eff := latch(s, .Uncertain, .Uncertain)
		r.effect = eff
		r.status, r.reason, r.cause = .Latched, .Uncertain, s.cause
		seal(s, req, &r, i)
		return r
	}
	r.status, r.reason = .Applied, .None
	seal(s, req, &r, i)
	return r
}

@(private)
complete :: proc(s: ^Engine, v: ^View, req: Request, _: u64, r0: Result) -> Result {
	r := r0
	i := find_attempt(s, req.key)
	if i < 0 {
		r.status, r.reason = .Stale_Key, .No_Reservation
		return r
	}
	a := &s.attempts[i]
	if a.phase == .Stopping || a.phase == .Fenced {
		// A committed fence rejects every late result, success included.
		if !settle_room(s) {
			r.status, r.reason = .Late, .Late_Result
			return r
		}
		a.late_results += 1
		r.status, r.reason = .Late, .Late_Result
		seal(s, req, &r, i)
		return r
	}
	if a.phase == .Closed {
		r.status, r.reason = .Stale_Key, .Closed
		return r
	}
	if a.phase != .Started {
		return denied(r, .Not_Started)
	}
	if !worker_ok(s, v, req.key, .Dispatched) {
		r.status, r.reason = .Stale_Key, .No_Reservation
		return r
	}
	if req.seq != a.last_seq + 1 {
		r.status, r.reason = .Bad_Sequence, .Malformed
		return r
	}
	if !settle_room(s) {
		r.status, r.reason = .Capacity, .Request_Capacity
		return r
	}
	a.last_seq = req.seq
	a.phase = .Closed
	switch req.outcome {
	case .Success: a.result, s.cause = .Succeeded, .Succeeded
	case .Failed: a.result, s.next = .Failed, .Explicit
	case .Cancelled: a.result, s.cause = .Cancelled, .Cancelled
	case .Timeout: a.result, s.cause = .Timeout, .Timeout
	case .Internal, .None: a.result, s.cause = .Internal, .Internal
	case .Refused: a.result, s.next = .Provider_Overflow, .Explicit
	}
	r.status, r.reason, r.cause = .Applied, .None, s.cause
	if req.outcome == .Refused {r.reason = .Provider_Overflow}
	seal(s, req, &r, i)
	return r
}

@(private)
stop_confirmed :: proc(s: ^Engine, v: ^View, req: Request, _: u64, r0: Result) -> Result {
	r := r0
	i := find_attempt(s, req.key)
	if i < 0 || s.attempts[i].phase != .Stopping {
		r.status, r.reason = .Stale_Key, .Closed
		return r
	}
	if !settle_room(s) {
		r.status, r.reason = .Capacity, .Request_Capacity
		return r
	}
	a := &s.attempts[i]
	t := v.teardown
	safe := t.effects == .None_Outstanding || t.effects == .Reconciled
	if t.key != req.key || !t.exited || !t.joined || !t.retired || !safe {
		// Unverified teardown ends recovery even with allowance left.
		if s.cause == .None {
			s.cause = .Uncertain
			s.next = .None
		}
		r = denied(r, .Teardown)
		r.cause = s.cause
		seal(s, req, &r, i)
		return r
	}
	a.phase = .Fenced
	if a.stop == .Stall {a.result = .Stalled} else {a.result = .Fenced}
	if s.cause == .None && a.stop == .Stall {
		if a.plan == .None {s.cause = .Stalled} else {s.next = a.plan}
	}
	r.status, r.reason, r.cause = .Applied, .None, s.cause
	seal(s, req, &r, i)
	return r
}

@(private)
usage :: proc(s: ^Engine, req: Request, r0: Result) -> Result {
	r := r0
	i := find_attempt(s, req.key)
	if i < 0 || s.attempts[i].launches == 0 {
		r.status, r.reason = .Stale_Key, .Not_Started
		return r
	}
	a := &s.attempts[i]
	want := Usage_State.Reported if req.cost.present else Usage_State.Unreported
	if a.usage != .Pending {
		if a.usage == want && a.units == req.cost.units {
			r.status, r.reason = .Idle, .None
			return r
		}
		r.status, r.reason = .Conflict, .Usage_Conflict
		return r
	}
	if !settle_room(s) {
		r.status, r.reason = .Capacity, .Request_Capacity
		return r
	}
	a.usage, a.units = want, req.cost.units
	totals := totals_of(s)
	if totals.overflow {
		a.usage, a.units = .Pending, 0
		r.status, r.reason = .Invalid, .Usage_Overflow
		return r
	}
	r.status, r.reason = .Applied, .None
	seal(s, req, &r, i)
	return r
}

// Totals never conflate pending (launched, nothing reported) with a reported
// zero. Launches count only observed starts.
totals_of :: proc(e: ^Engine) -> (t: Totals) {
	for i in 0 ..< int(e.attempt_n) {
		a := &e.attempts[i]
		t.launches += a.launches
		if a.result == .Local_Overflow {t.local_overflows += 1}
		if a.result == .Provider_Overflow {t.provider_overflows += 1}
		if a.launches == 0 {continue}
		switch a.usage {
		case .Pending: t.pending_n += 1
		case .Unreported: t.unreported_n += 1
		case .Reported:
			t.reported_n += 1
			if a.units == 0 {t.zero_n += 1}
			sum, ok := add_u64(t.units, a.units)
			if !ok {t.overflow = true} else {t.units = sum}
		}
	}
	return
}

@(private)
wake :: proc(s: ^Engine, now: u64, r: ^Result) {
	if s.cause != .None || live_index(s) < 0 {
		r.park, r.delay_ms = true, 0
		return
	}
	rem, ok := fr.remaining_ms(s.header.start_ms, now, s.header.deadline_ms)
	if !ok {rem = 0}
	delay := rem
	i := live_index(s)
	a := &s.attempts[i]
	if a.phase == .Started && s.policy.enabled {
		due := a.last_progress_ms
		span := s.policy.stall_ms
		if a.nudges > 0 {
			n := &s.nudges[i][a.nudges - 1]
			if n.state == .Claimed {due, span = n.claim_ms, s.policy.grace_ms}
			if n.state == .Delivered {due, span = n.delivery_ms, s.policy.grace_ms}
		}
		at, fits := add_u64(due, span)
		if fits {
			if at > now {delay = min(delay, at - now)} else {delay = 0}
		}
		if delay == 0 || delay > s.policy.check_ms {delay = s.policy.check_ms}
		delay = min(delay, max(rem, 1))
	}
	r.park, r.delay_ms = false, delay
}

@(private)
settle_class :: proc(op: Op) -> bool {
	#partial switch op {
	case .Start, .Complete, .Stop_Confirmed, .Usage: return true
	}
	return false
}

// prepare evaluates one request. The next state is written to scratch only
// when the result is committed; the host commits that candidate to runstore
// and only then performs the single proposed effect. Current is never changed.
prepare :: proc(
	current, scratch: ^Engine, expected_revision: u64, v: ^View, sample: rs.Sample, req: Request,
) -> Result {
	if current == nil || scratch == nil || current == scratch || v == nil || !current.ready ||
	   current.revision == 0 {
		return {status = .Invalid, reason = .Malformed}
	}
	if !canonical(req) {return {status = .Invalid, reason = .Malformed, revision = current.revision}}
	if keyed(req.op) && (req.key.identity != current.header.identity ||
	   req.key.ticket.run_id != current.header.identity.run_id) {
		return {status = .Stale_Identity, reason = .Wrong_Scope, revision = current.revision}
	}
	if v.identity != current.header.identity {
		return {status = .Stale_Identity, reason = .Wrong_Scope, revision = current.revision}
	}
	// Historical duplicate lookup is information only and precedes the
	// current revision check.
	if k := find_receipt(current, req.id); k >= 0 {
		old := current.receipts[k]
		if !request_equal(old.intent, req) {
			return {status = .Conflict, reason = .Malformed, revision = current.revision}
		}
		return {
			status = .Duplicate, reason = old.reason, revision = current.revision, receipt = u32(k + 1),
			original = old.status, prior_effect = old.effect, cause = current.cause,
		}
	}
	if expected_revision != current.revision || v.head_revision < current.head {
		return {status = .Stale_Revision, reason = .Wrong_Scope, revision = current.revision}
	}
	if current.revision >= MAX_REVISION {
		return {status = .Capacity, reason = .Revision_Limit, revision = current.revision}
	}
	now := sample.now_ms
	scratch^ = current^
	s := scratch
	r := Result{revision = current.revision}

	// Final arbitration, before any new decision: cancellation, then clock
	// failure or deadline. A latch fences the live attempt and never recovers.
	latched := false
	if s.cause == .None {
		_, in_time := fr.remaining_ms(s.header.start_ms, now, s.header.deadline_ms)
		if sample.cancel {
			r.effect = latch(s, .Cancelled, .Cancelled)
			r.reason, latched = .Cancelled, true
		} else if now < s.last_ms {
			r.effect = latch(s, .Timeout, .Deadline)
			r.reason, latched = .Clock, true
		} else if !in_time {
			r.effect = latch(s, .Timeout, .Deadline)
			r.reason, latched = .Deadline, true
		}
	}
	r.cause = s.cause
	if latched {
		r.status = .Latched
		if !settle_class(req.op) {
			if settle_room(s) {
				seal(s, req, &r, live_index(s))
			}
			r.committed = true
			return finish(s, current, now, v, r)
		}
		// Settle class ops still run to record late and draining state.
		// The commit and the latch effect are forced below.
	}
	out: Result
	switch req.op {
	case .Claim, .Retry: out = launch(s, v, req, now, r)
	case .Start: out = start(s, v, req, now, r)
	case .Heartbeat: out = heartbeat(s, v, req, now, r)
	case .Progress: out = progress(s, v, req, now, r)
	case .Tick: out = tick(s, v, req, now, r)
	case .Nudge_Result: out = nudge_result(s, v, req, now, r)
	case .Complete: out = complete(s, v, req, now, r)
	case .Stop_Confirmed: out = stop_confirmed(s, v, req, now, r)
	case .Usage: out = usage(s, req, r)
	case .None: out = {status = .Invalid, reason = .Malformed}
	}
	if latched {
		out.committed = true
		if out.effect.kind == .None {out.effect = r.effect}
	}
	out.cause = s.cause
	return finish(s, current, now, v, out)
}

@(private)
finish :: proc(s, current: ^Engine, now: u64, v: ^View, r: Result) -> Result {
	out := r
	out.revision = current.revision
	if out.committed {
		s.revision = current.revision + 1
		s.last_ms = max(current.last_ms, now)
		s.head = max(current.head, v.head_revision)
		out.revision = s.revision
	}
	if out.status == .Applied || out.status == .Idle {
		wake(s, now, &out)
	}
	return out
}

// Read-only observation. Never issues an effect.
inspect :: proc(e: ^Engine) -> (sum: Summary) {
	if e == nil || !e.ready {return Summary{live = -1}}
	sum = Summary{
		cause = e.cause, next = e.next, revision = e.revision, head = e.head, last_ms = e.last_ms,
		attempts = e.attempt_n, receipts = e.receipt_n, allowance_used = e.allowance_used,
		allowance_left = e.policy.max_replacements - min(e.allowance_used, e.policy.max_replacements),
		live = live_index(e), totals = totals_of(e),
	}
	return
}

// Wrap flowrun's review restart for an eligible stop. The gate keeps its
// revision and pending repair only; evidence never carries over.
restart_gate :: proc(prior: ^fr.Review_Gate) -> (fr.Review_Gate, bool) {
	return fr.review_restart(prior)
}
