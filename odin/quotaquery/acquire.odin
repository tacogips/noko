package quotaquery

import "core:mem"
import "core:sync"
import "core:thread"
import "core:time"
import q "../agentquota"

@(private)
enter_acquisition :: proc(o: ^Owner, p: Poll) -> q.Code {
	if o == nil { return .Invalid }
	sync.mutex_lock(&o.mutex)
	defer sync.mutex_unlock(&o.mutex)
	if !matches_locked(o, p) { return .Superseded }
	if o.phase == .Stopped { return o.cause }
	if o.phase != .Pending { return .Already_Claimed }
	_, code := time_check_locked(o, p.deadline_ms)
	if code != .Ok {
		stop_poll_locked(o, code)
		return code
	}
	if o.active == 2 {
		stop_poll_locked(o, .Busy)
		return .Busy
	}
	o.active += 1
	o.phase = .Acquiring
	return .Ok
}

@(private)
retire_acquisition :: proc(o: ^Owner, p: Poll, outcome: q.Outcome) -> q.Outcome {
	sync.mutex_lock(&o.mutex)
	defer sync.mutex_unlock(&o.mutex)
	o.active -= 1
	if o.active == 0 { sync.cond_broadcast(&o.drained) }
	if !matches_locked(o, p) { return {code = .Superseded, cleanup = outcome.cleanup} }
	if o.phase == .Stopped {
		if outcome.code == .Ok || outcome.code == .Cancelled || outcome.code == .Invalid {
			o.acquired = {code = o.cause, cleanup = outcome.cleanup}
		} else {
			o.acquired = outcome
		}
		return o.acquired
	}
	if outcome.code == .Busy {
		stop_poll_locked(o, .Busy)
		return outcome
	}
	o.phase = .Ready
	o.acquired = outcome
	return outcome
}

acquire :: proc(o: ^Owner, p: Poll) -> q.Outcome {
	code := enter_acquisition(o, p)
	if code != .Ok { return {code = code} }
	return retire_acquisition(o, p, q.acquire(&o.reader, p.ticket, {transport = .Process}))
}

@(private)
Job :: struct {
	reader: ^q.Reader,
	ticket: q.Ticket,
	allocator: mem.Allocator,
	done: sync.Sema,
	outcome: q.Outcome,
}

@(private)
worker :: proc(job: ^Job) {
	context.allocator = job.allocator
	job.outcome = q.acquire(job.reader, job.ticket, {transport = .Process})
	sync.sema_post(&job.done)
}

// Call the host outside the locks and linearize its observation only for
// this ticket. An observer for retired work cannot stop its successor.
@(private)
observe_poll :: proc(o: ^Owner, p: Poll, observation: Observe) -> (u64, q.Code) {
	sync.mutex_lock(&o.mutex)
	previous := acquisition_status_locked(o, p)
	sync.mutex_unlock(&o.mutex)
	if previous != .Ok { return 0, previous }

	host_code := observation.check(observation.ctx, p)
	sync.mutex_lock(&o.mutex)
	defer sync.mutex_unlock(&o.mutex)
	current := acquisition_status_locked(o, p)
	if current != .Ok { return 0, current }
	if host_code != .Ok && host_code != .Timeout {
		stop_poll_locked(o, host_code)
		return 0, host_code
	}
	wait, code := time_check_locked(o, p.deadline_ms)
	if code == .Ok && host_code == .Timeout { code = .Timeout }
	if code != .Ok { stop_poll_locked(o, code) }
	return min(wait, u64(10)), code
}

@(private)
acquisition_status_locked :: proc(o: ^Owner, p: Poll) -> q.Code {
	if !matches_locked(o, p) { return .Superseded }
	if o.phase == .Stopped { return o.cause }
	return .Ok
}

@(private)
fail_start :: proc(o: ^Owner, p: Poll, cause: q.Code) -> q.Outcome {
	sync.mutex_lock(&o.mutex)
	if matches_locked(o, p) { stop_poll_locked(o, cause) }
	sync.mutex_unlock(&o.mutex)
	return {}
}

// allocator must support concurrent allocations. observe is mandatory on
// this path and remains on the caller's thread, including after join.
supervise :: proc(o: ^Owner, p: Poll, observe: Observe, allocator: mem.Allocator) -> q.Outcome {
	code := enter_acquisition(o, p)
	if code != .Ok { return {code = code} }
	return retire_acquisition(o, p, run_supervised(o, p, observe, allocator))
}

@(private)
run_supervised :: proc(o: ^Owner, p: Poll, observe: Observe, allocator: mem.Allocator) -> q.Outcome {
	if observe.check == nil || allocator.procedure == nil { return fail_start(o, p, .Invalid) }

	_, before := observe_poll(o, p, observe)
	if before != .Ok { return {} }
	job, err := new(Job, allocator)
	if err != nil { return fail_start(o, p, .Out_Of_Memory) }
	defer free(job, allocator)
	job^ = Job{reader = &o.reader, ticket = p.ticket, allocator = allocator}
	_, admission := observe_poll(o, p, observe)
	if admission != .Ok { return {} }

	// lifetime: this call owns job and joins before freeing it. Its entered
	// acquisition retains the Reader and clock until after the join.
	context.allocator = allocator
	handle := thread.create_and_start_with_poly_data(job, worker)
	if handle == nil { return fail_start(o, p, .Out_Of_Memory) }
	for {
		wait, waiting := observe_poll(o, p, observe)
		if waiting != .Ok {
			sync.sema_wait(&job.done)
			break
		}
		if sync.sema_wait_with_timeout(&job.done, time.Duration(wait) * time.Millisecond) { break }
	}
	thread.destroy(handle)
	observe_poll(o, p, observe)
	return job.outcome
}
