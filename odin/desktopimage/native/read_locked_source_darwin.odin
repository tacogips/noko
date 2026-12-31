#+build darwin
package imagenative

import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"

@(private)
source_read_fence_impl :: proc(owner: ^Source_Read_Owner, failure: Engine_Outcome,
                              $checked: bool, c: ^Read_Checks) -> Engine_Outcome {
	when checked do return read_stop(c, failure)
	if !engine_bad(owner._failure) do owner._failure = failure
	return owner._failure
}

@(private = "file")
source_read_locked_ready :: proc(owner: ^Source_Read_Owner, c: ^Read_Checks) -> Engine_Outcome {
	if owner == nil || owner._address != owner || c == nil || c.failure != &owner._failure {
		return engine_refuse(.Authority)
	}
	b := owner._boundary
	if engine_bad(owner._failure) || c.stopped || c.checking || !owner._active ||
	   c.boundary != b || b.grant != owner._grant || b.grant.operation != .Produce ||
	   (b.step != .Build_Argv && b.step != .Source_Recheck && b.step != .Private_Copy) ||
	   owner._current == nil || owner._deadline == 0 || b.grant.deadline == 0 ||
	   b.grant.nonce == {} || c.data == nil || c.local == nil || c.poll == nil ||
	   c.high_water == nil || c.sampled == 0 || c.high_water^ < c.sampled ||
	   c.high_water^ < owner._clock {
		return source_read_fence_impl(owner, engine_refuse(.Authority), true, c)
	}
	// The same unit limit applies before a mandatory current can reset it.
	if c.units > 4096 do return source_read_fence_impl(owner, engine_refuse(.Bounds), true, c)
	return engine_ok()
}

@(private = "file")
source_read_lease_sample :: proc(owner: ^Source_Read_Owner, c: ^Read_Checks, floor: u64) -> (u64, Engine_Outcome) {
	now, outcome := c.local(c.data, c.boundary)
	if engine_bad(outcome) do return 0, source_read_fence_impl(owner, outcome, true, c)
	if engine_bad(owner._failure) || c.stopped || now == 0 || now < max(floor, c.high_water^) {
		return 0, source_read_fence_impl(owner, engine_refuse(.Authority), true, c)
	}
	c.high_water^ = now
	if now >= owner._grant.deadline || now >= owner._deadline {
		return 0, source_read_fence_impl(owner, engine_refuse(.Timeout), true, c)
	}
	return now, engine_ok()
}

@(private)
source_read_live_impl :: proc(owner: ^Source_Read_Owner, $checked: bool, c: ^Read_Checks) -> dd.Error {
	floor: u64
	when checked {
		if ready := source_read_locked_ready(owner, c); engine_bad(ready) do return ready.primary
		c.checking = true
	}
	defer when checked do c.checking = false
	if !engine_bad(owner._failure) {
		when checked {
			before, sampled := source_read_lease_sample(owner, c, c.high_water^)
			if engine_bad(sampled) do return sampled.primary
			floor = before
		}
		grant, now, outcome := owner._current(owner._data, owner._boundary)
		if !engine_bad(outcome) {
			if grant != owner._grant || now == 0 || now < owner._clock || now < floor {
				outcome = engine_refuse(.Authority)
			} else if now >= grant.deadline || now >= owner._deadline {
				outcome = engine_refuse(.Timeout)
			} else {
				when checked {
					if engine_bad(owner._failure) || c.stopped {
						return source_read_fence_impl(owner, engine_refuse(.Authority), true, c).primary
					}
					if _, after := source_read_lease_sample(owner, c, now); engine_bad(after) do return after.primary
					// With aliased clocks the bracket already retained the later sample.
					if c.high_water != &owner._clock do owner._clock = now
					c.sampled, c.units = now, 0
				} else {
					owner._clock = now
				}
			}
		}
		if engine_bad(outcome) do source_read_fence_impl(owner, outcome, checked, c)
	}
	if !engine_bad(owner._failure) do return .None
	return engine_normalize(owner._failure).primary
}

@(private = "file")
Source_Read_Locked_Lease :: struct {
	owner: ^Source_Read_Owner,
	checks: ^Read_Checks,
}

@(private = "file")
source_read_locked_lease :: proc(data: rawptr) -> dd.Error {
	// lifetime: deliverylocal calls this only at its original lease sites,
	// synchronously with the owner's and progress record's caller on stack.
	lease := (^Source_Read_Locked_Lease)(data)
	return source_read_live_impl(lease.owner, true, lease.checks)
}

@(private = "file")
source_read_locked_outcome :: proc(read: dd.Outcome) -> Engine_Outcome {
	if read.decision == .Allow && read.publication == .Unchanged && read.primary == .None && read.cleanup == .None {
		return engine_ok()
	}
	if read.decision == .Recovery_Required || read.publication == .Recovery_Required {
		return {.Unknown, read.primary, read.cleanup}
	}
	primary := read.primary
	if primary == .None && read.cleanup == .None do primary = .Recovery_Required
	return source_read_failure(primary, read.cleanup)
}

@(private = "file")
source_read_locked_discard :: proc(owner: ^Source_Read_Owner, next: ^local.Release_Source, outcome: Engine_Outcome,
                                  $checked: bool, c: ^Read_Checks) -> (local.Release_Source, Engine_Outcome) {
	when checked {
		// This unpublished snapshot owns its version and file allocations.
		// Release them at their recorded sizes in reverse acquisition order.
		doomed := source_read_fence_impl(owner, outcome, true, c)
		cleanup := dd.Error.None
		if next.description.version != "" && delete(next.description.version, next.allocator) != nil {
			cleanup = .Recovery_Required
		}
		#reverse for bytes in next.files {
			if bytes != nil && delete(bytes, next.allocator) != nil do cleanup = .Recovery_Required
		}
		next^ = {}
		if cleanup != .None {
			doomed = source_read_fence_impl(owner, {.Unknown, .None, cleanup}, true, c)
		}
		return {}, doomed
	}
	local.release_source_destroy(next)
	return {}, outcome
}

// lifetime: owner, its immutable inputs and the single progress record
// borrow through this call. The caller owns the returned snapshot on success.
@(private)
source_read_locked_checked :: proc(owner: ^Source_Read_Owner, c: ^Read_Checks) -> (local.Release_Source, Engine_Outcome) {
	return source_read_locked_impl(owner, true, c)
}

@(private)
source_read_locked_impl :: proc(owner: ^Source_Read_Owner, $checked: bool, c: ^Read_Checks) -> (local.Release_Source, Engine_Outcome) {
	when checked {
		if ready := source_read_locked_ready(owner, c); engine_bad(ready) do return {}, ready
	}
	if source_read_live_impl(owner, checked, c) != .None do return {}, owner._failure
	next: local.Release_Source
	read: dd.Outcome
	when checked {
		// lifetime: deliverylocal retains neither the lease nor the progress
		// data. Progress uses the same latch and cannot stand in for a lease.
		lease := Source_Read_Locked_Lease{owner, c}
		next, read = local.read_release_source_checked(&owner._workspace, owner._expected,
		                                               {&lease, source_read_locked_lease}, owner._allocator,
		                                               {c, read_veto})
	} else {
		next, read = local.read_release_source(&owner._workspace, owner._expected,
		                                       {owner, source_read_live}, owner._allocator)
	}
	if engine_bad(owner._failure) {
		when checked {
			// The delivery primary is the projection of the already latched
			// veto. Retain that full tuple and join independent cleanup.
			outcome := owner._failure
			if outcome.cleanup == .None do outcome.cleanup = read.cleanup
			if outcome.cleanup != .None || read.decision == .Recovery_Required || read.publication == .Recovery_Required {
				outcome.status = .Unknown
			}
			return source_read_locked_discard(owner, &next, outcome, checked, c)
		} else {
			local.release_source_destroy(&next)
			if owner._failure.cleanup == .None do owner._failure.cleanup = read.cleanup
			if owner._failure.cleanup != .None do owner._failure.status = .Unknown
			return {}, owner._failure
		}
	}
	if outcome := source_read_locked_outcome(read); engine_bad(outcome) {
		return source_read_locked_discard(owner, &next, outcome, checked, c)
	}
	if source_read_live_impl(owner, checked, c) != .None {
		return source_read_locked_discard(owner, &next, owner._failure, checked, c)
	}
	when checked {
		if outcome := read_tick(c, 1); engine_bad(outcome) {
			return source_read_locked_discard(owner, &next, outcome, checked, c)
		}
	}
	if !local.baseline_matches(owner._baseline, &next) {
		return source_read_locked_discard(owner, &next, engine_refuse(.Identity), checked, c)
	}
	when checked {
		if outcome := read_tick(c, 0); engine_bad(outcome) {
			return source_read_locked_discard(owner, &next, outcome, checked, c)
		}
	}
	return next, engine_ok()
}
