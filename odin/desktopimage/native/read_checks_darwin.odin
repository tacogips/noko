#+build darwin
package imagenative

import dd "../../desktopdelivery"

@(private)
Read_Checks :: struct {
	// lifetime: boundary views, adapter data, clock and failure borrow from
	// one owner through this synchronous occurrence and all nested checks.
	data: rawptr,
	boundary: Engine_Boundary,
	// Adapters check the exact boundary and live local facts. The poll
	// adapter also owns its attempt allowance and any tighter deadlines.
	local: proc(rawptr, Engine_Boundary) -> (u64, Engine_Outcome),
	poll: proc(rawptr, Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome),
	high_water: ^u64,
	sampled, units: u64,
	stopped: bool,
	failure: ^Engine_Outcome,
	checking: bool,
}

@(private = "file")
READ_UNIT_LIMIT :: 4096

@(private = "file")
READ_AGE_LIMIT :: 100_000_000

@(private = "file")
read_normalize_stop :: proc(cause: Engine_Outcome) -> Engine_Outcome {
	failure := engine_normalize(cause)
	if cause.cleanup != .None && cause.primary == .None do failure.primary = .IO
	if failure.cleanup != .None || failure.primary == .Recovery_Required do failure.status = .Unknown
	return failure
}

@(private)
read_stop :: proc(c: ^Read_Checks, cause: Engine_Outcome) -> Engine_Outcome {
	failure := read_normalize_stop(cause)
	if c != nil {
		c.stopped = true
		if c.failure != nil {
			prior := c.failure^
			if engine_bad(prior) {
				later := failure
				failure = read_normalize_stop(prior)
				if failure.cleanup == .None do failure.cleanup = later.cleanup
				if later.status == .Unknown do failure.status = .Unknown
			}
		}
	}
	if c != nil && c.failure != nil do c.failure^ = failure
	return failure
}

@(private = "file")
read_sample :: proc(c: ^Read_Checks, floor: u64) -> (u64, Engine_Outcome) {
	now, outcome := c.local(c.data, c.boundary)
	if engine_bad(outcome) do return 0, read_stop(c, outcome)
	if engine_bad(c.failure^) || c.stopped do return 0, read_stop(c, engine_refuse(.Authority))
	if now == 0 || now < floor do return 0, read_stop(c, engine_refuse(.Authority))
	c.high_water^ = now
	if now >= c.boundary.grant.deadline do return 0, read_stop(c, engine_refuse(.Timeout))
	return now, engine_ok()
}

@(private = "file")
read_refresh :: proc(c: ^Read_Checks, before: u64) -> Engine_Outcome {
	lower := before
	for {
		// The adapter owns the finite allowance and charges each attempt,
		// including a reply too old to release the suspended work.
		grant, now, outcome := c.poll(c.data, c.boundary)
		if engine_bad(outcome) do return read_stop(c, outcome)
		if engine_bad(c.failure^) || c.stopped do return read_stop(c, engine_refuse(.Authority))
		if grant != c.boundary.grant || now == 0 || now < lower {
			return read_stop(c, engine_refuse(.Authority))
		}
		if now >= grant.deadline do return read_stop(c, engine_refuse(.Timeout))
		after, checked := read_sample(c, now)
		if engine_bad(checked) do return checked
		if after - now < READ_AGE_LIMIT {
			c.sampled, c.units = now, 0
			return engine_ok()
		}
		lower = after
	}
}

@(private)
read_tick :: proc(c: ^Read_Checks, units: u64) -> Engine_Outcome {
	return read_check(c, units, false)
}

@(private)
read_poll :: proc(c: ^Read_Checks) -> Engine_Outcome {
	return read_check(c, 0, true)
}

@(private)
read_veto :: proc(data: rawptr, units: u64, force: bool) -> dd.Error {
	// lifetime: data is the caller's synchronous borrow of Read_Checks.
	return read_check((^Read_Checks)(data), units, force).primary
}

@(private)
read_check :: proc(c: ^Read_Checks, units: u64, force: bool) -> Engine_Outcome {
	if c == nil || c.failure == nil do return read_stop(c, engine_refuse(.Authority))
	if engine_bad(c.failure^) || c.stopped || c.checking {
		return read_stop(c, engine_refuse(.Authority))
	}
	if c.data == nil || c.local == nil || c.poll == nil || c.high_water == nil ||
	   c.sampled == 0 || c.high_water^ < c.sampled || c.boundary.grant.deadline == 0 ||
	   c.boundary.grant.nonce == {} || c.boundary.grant.operation == .Invalid ||
	   c.boundary.step == .None {
		return read_stop(c, engine_refuse(.Authority))
	}
	if units > READ_UNIT_LIMIT || c.units > READ_UNIT_LIMIT {
		return read_stop(c, engine_refuse(.Bounds))
	}

	c.checking = true
	defer c.checking = false
	before, outcome := read_sample(c, c.high_water^)
	if engine_bad(outcome) do return outcome
	if force || units > READ_UNIT_LIMIT - c.units || before - c.sampled >= READ_AGE_LIMIT {
		if refreshed := read_refresh(c, before); engine_bad(refreshed) do return refreshed
	}
	c.units += units
	return engine_ok()
}
