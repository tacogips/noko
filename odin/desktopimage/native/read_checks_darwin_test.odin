#+test

#+build darwin
package imagenative

import dd "../../desktopdelivery"
import "core:testing"

@(private = "file")
Read_Check_Script :: struct {
	boundary: Engine_Boundary,
	clock, high_water: u64,
	failure: Engine_Outcome,
	local_calls, polls: int,
	poll_at_local: int,
	remaining: int,
	stop_local: int,
	advance_local: int,
	advanced_now: u64,
	local_error, poll_error: Engine_Outcome,
	owner_now, delivery_now: u64,
	drift: bool,
	reenter: ^Read_Checks,
}

@(private = "file")
read_script_local :: proc(data: rawptr, boundary: Engine_Boundary) -> (u64, Engine_Outcome) {
	s := (^Read_Check_Script)(data)
	s.local_calls += 1
	if boundary != s.boundary do return 0, engine_refuse(.Authority)
	if s.reenter != nil { _ = read_poll(s.reenter) }
	if s.local_calls == s.advance_local do s.clock = s.advanced_now
	if s.local_calls == s.stop_local do return s.clock, s.local_error
	return s.clock, engine_ok()
}

@(private = "file")
read_script_poll :: proc(data: rawptr, boundary: Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome) {
	s := (^Read_Check_Script)(data)
	if boundary != s.boundary || s.remaining == 0 do return {}, 0, engine_refuse(.Authority)
	s.remaining -= 1
	s.polls += 1
	s.poll_at_local = s.local_calls
	grant := boundary.grant
	if s.drift do grant.request[31] = 1
	now := s.clock if s.owner_now == 0 else s.owner_now
	if s.delivery_now != 0 {
		s.clock, s.delivery_now = s.delivery_now, 0
	}
	return grant, now, s.poll_error
}

@(private = "file")
read_script_begin :: proc(s: ^Read_Check_Script, c: ^Read_Checks) {
	s^ = {
		boundary = {
			grant = {operation = .Produce, namespace = .Fixture, deadline = 1_000_000_000},
			step = .Source_Recheck,
		},
		clock = 1, high_water = 1,
		remaining = 8,
		failure = engine_ok(), poll_error = engine_ok(),
	}
	s.boundary.grant.nonce[0] = 1
	// lifetime: each test keeps the script in place through the last check.
	c^ = {
		data = s, boundary = s.boundary, local = read_script_local, poll = read_script_poll,
		high_water = &s.high_water, sampled = s.clock, failure = &s.failure,
	}
}

@(test)
read_checks_units_and_forced_retry_cut :: proc(t: ^testing.T) {
	s: Read_Check_Script
	c: Read_Checks
	read_script_begin(&s, &c)
	for _ in 0..<4096 {
		testing.expect_value(t, read_tick(&c, 1), engine_ok())
		testing.expect_value(t, read_tick(&c, 0), engine_ok())
	}
	testing.expect_value(t, c.units, u64(4096))
	testing.expect_value(t, s.polls, 0)
	testing.expect_value(t, read_tick(&c, 1), engine_ok())
	testing.expect_value(t, s.polls, 1)
	testing.expect_value(t, s.poll_at_local, 8193)
	testing.expect_value(t, c.units, u64(1))

	// A lowest-level retry loop would forward this force bit before the
	// 17th attempt. No syscall or retry policy is part of this seam.
	for _ in 1..=16 {
		testing.expect_value(t, read_veto(&c, 1, false), dd.Error.None)
		testing.expect_value(t, read_veto(&c, 0, false), dd.Error.None)
	}
	testing.expect_value(t, s.polls, 1)
	testing.expect_value(t, read_veto(&c, 1, true), dd.Error.None)
	testing.expect_value(t, s.polls, 2)
	testing.expect_value(t, c.units, u64(1))
	testing.expect_value(t, read_tick(&c, max(u64)), engine_refuse(.Bounds))
	testing.expect_value(t, c.units, u64(1))
	testing.expect_value(t, s.polls, 2)
}

@(test)
read_checks_time_and_coincident_limits :: proc(t: ^testing.T) {
	for elapsed in ([?]u64{99_999_999, 100_000_000, 100_000_001}) {
		s: Read_Check_Script
		c: Read_Checks
		read_script_begin(&s, &c)
		s.clock += elapsed
		testing.expect_value(t, read_tick(&c, 0), engine_ok())
		testing.expect_value(t, s.polls, 0 if elapsed < 100_000_000 else 1)
	}
	s: Read_Check_Script
	c: Read_Checks
	read_script_begin(&s, &c)
	c.units = 4096
	s.clock = 100_000_001
	testing.expect_value(t, read_veto(&c, 1, true), dd.Error.None)
	testing.expect_value(t, s.polls, 1)
	testing.expect_value(t, s.local_calls, 2)
	testing.expect_value(t, c.units, u64(1))
}

@(test)
read_checks_refresh_keeps_owner_sample_and_after_floor :: proc(t: ^testing.T) {
	s: Read_Check_Script
	c: Read_Checks
	read_script_begin(&s, &c)
	s.clock, s.owner_now, s.delivery_now = 10, 11, 12
	testing.expect_value(t, read_poll(&c), engine_ok())
	testing.expect_value(t, c.sampled, u64(11))
	testing.expect_value(t, s.high_water, u64(12))
	s.clock = 11
	testing.expect_value(t, read_tick(&c, 0), engine_refuse(.Authority))
	testing.expect_value(t, s.high_water, u64(12))
	testing.expect_value(t, s.polls, 1)
}

@(test)
read_checks_old_reply_requires_another_charged_poll :: proc(t: ^testing.T) {
	for allowance in 1..=2 {
		s: Read_Check_Script
		c: Read_Checks
		read_script_begin(&s, &c)
		s.remaining, s.delivery_now = allowance, 100_000_001
		c.units = 9
		o := read_poll(&c)
		testing.expect_value(t, s.remaining, 0)
		testing.expect_value(t, s.polls, allowance)
		testing.expect_value(t, s.high_water, u64(100_000_001))
		if allowance == 1 {
			testing.expect_value(t, o, engine_refuse(.Authority))
			testing.expect_value(t, c.sampled, u64(1))
			testing.expect_value(t, c.units, u64(9))
			testing.expect_value(t, s.local_calls, 2)
		} else {
			testing.expect_value(t, o, engine_ok())
			testing.expect_value(t, c.sampled, u64(100_000_001))
			testing.expect_value(t, c.units, u64(0))
			testing.expect_value(t, s.local_calls, 3)
		}
	}
}

@(test)
read_checks_reject_invalid_brackets_and_expiry :: proc(t: ^testing.T) {
	rows := [?]struct {
		before, owner, after: u64,
		local_calls, polls: int,
		primary: dd.Error,
	}{
		{0, 1, 1, 1, 0, .Authority},
		{10, 9, 11, 1, 1, .Authority},
		{10, 11, 10, 2, 1, .Authority},
		{1_000_000_000, 1, 1, 1, 0, .Timeout},
		{10, 1_000_000_000, 1_000_000_000, 1, 1, .Timeout},
		{10, 11, 1_000_000_000, 2, 1, .Timeout},
	}
	for row in rows {
		s: Read_Check_Script
		c: Read_Checks
		read_script_begin(&s, &c)
		s.clock, s.owner_now, s.delivery_now = row.before, row.owner, row.after
		testing.expect_value(t, read_poll(&c), engine_refuse(row.primary))
		testing.expect_value(t, s.local_calls, row.local_calls)
		testing.expect_value(t, s.polls, row.polls)
		testing.expect(t, c.stopped)
		testing.expect_value(t, c.sampled, u64(1))
	}
}

@(test)
read_checks_reject_missing_and_mismatched_bindings :: proc(t: ^testing.T) {
	unbound: Read_Checks
	testing.expect_value(t, read_tick(&unbound, 0), engine_refuse(.Authority))
	testing.expect(t, unbound.stopped)
	testing.expect_value(t, read_veto(nil, 0, false), dd.Error.Authority)

	s: Read_Check_Script
	c: Read_Checks
	read_script_begin(&s, &c)
	c.boundary.step = .Private_Copy
	testing.expect_value(t, read_poll(&c), engine_refuse(.Authority))
	testing.expect_value(t, s.polls, 0)

	read_script_begin(&s, &c)
	s.drift = true
	testing.expect_value(t, read_poll(&c), engine_refuse(.Authority))
	testing.expect_value(t, s.polls, 1)
	testing.expect_value(t, s.local_calls, 1)

	read_script_begin(&s, &c)
	s.reenter = &c
	testing.expect_value(t, read_poll(&c), engine_refuse(.Authority))
	testing.expect_value(t, s.polls, 0)
	testing.expect_value(t, s.local_calls, 1)
}

@(test)
read_checks_first_failure_and_cleanup_survive_veto_projection :: proc(t: ^testing.T) {
	rows := [?]struct { cause, saved: Engine_Outcome }{
		{{.Unknown, .Authority, .None}, {.Unknown, .Authority, .None}},
		{{.Failed, .IO, .None}, {.Failed, .IO, .None}},
		{{.Refused, .Cancelled, .None}, {.Refused, .Cancelled, .None}},
		{{.Refused, .Timeout, .IO}, {.Unknown, .Timeout, .IO}},
		{{.Refused, .Recovery_Required, .None}, {.Unknown, .Recovery_Required, .None}},
		{{.Complete, .None, .IO}, {.Unknown, .IO, .IO}},
		{{}, {.Unknown, .Invalid, .None}},
	}
	for row in rows {
		s: Read_Check_Script
		c: Read_Checks
		read_script_begin(&s, &c)
		s.poll_error = row.cause
		testing.expect_value(t, read_veto(&c, 1, true), row.saved.primary)
		testing.expect_value(t, s.failure, row.saved)
		testing.expect_value(t, s.local_calls, 1)
		testing.expect_value(t, read_poll(&c), row.saved)
		testing.expect_value(t, s.local_calls, 1)
		testing.expect_value(t, s.polls, 1)
		testing.expect_value(t, c.units, u64(0))
		testing.expect(t, c.stopped)
	}

	s: Read_Check_Script
	c: Read_Checks
	read_script_begin(&s, &c)
	s.failure = {.Failed, .IO, .None}
	testing.expect_value(t, read_veto(&c, 1, true), dd.Error.IO)
	testing.expect_value(t, s.local_calls, 0)
	testing.expect_value(t, s.polls, 0)
	testing.expect_value(t, read_stop(&c, {.Refused, .Cancelled, .Authority}),
		Engine_Outcome{.Unknown, .IO, .Authority})
	testing.expect_value(t, read_stop(&c, {.Unknown, .Stale, .IO}),
		Engine_Outcome{.Unknown, .IO, .Authority})
}

@(test)
read_checks_digest_matches_whole_pass_at_block_and_byte_edges :: proc(t: ^testing.T) {
	allocator := context.allocator
	bytes, err := make([]u8, 16 * 1024 * 1024 + 1, allocator)
	if !testing.expect_value(t, err, nil) do return
	defer testing.expect_value(t, delete(bytes, allocator), nil)
	for i in 0..<17 {
		at := i * 1024 * 1024
		bytes[at] = u8(i + 1)
	}
	sizes := [?]int{0, 3, 1024*1024 - 1, 1024*1024, 1024*1024 + 1, len(bytes)-2, len(bytes)-1, len(bytes)}
	for n in sizes {
		s: Read_Check_Script
		c: Read_Checks
		read_script_begin(&s, &c)
		digest, o := read_digest(&c, bytes[:n])
		testing.expect_value(t, o, engine_ok())
		testing.expect_value(t, digest, held_tree_hash(bytes[:n]))
		testing.expect_value(t, s.polls, 1 if n == len(bytes) else 0)
		if n == len(bytes) do testing.expect_value(t, s.poll_at_local, 32)
	}
	s: Read_Check_Script
	c: Read_Checks
	read_script_begin(&s, &c)
	// Spend the one available poll on time. It must not erase the byte cut.
	s.remaining, s.advance_local, s.advanced_now = 1, 2, 100_000_001
	digest, o := read_digest(&c, bytes)
	testing.expect_value(t, digest, dd.Digest{})
	testing.expect_value(t, o, engine_refuse(.Authority))
	testing.expect_value(t, s.polls, 1)
	testing.expect_value(t, s.local_calls, 33)
}

@(test)
read_checks_equal_counts_both_operands_and_stops_at_mismatch :: proc(t: ^testing.T) {
	allocator := context.allocator
	size := 8*1024*1024 + 1
	bytes, err := make([]u8, 2*size, allocator)
	if !testing.expect_value(t, err, nil) do return
	defer testing.expect_value(t, delete(bytes, allocator), nil)
	a, b := bytes[:size], bytes[size:]
	for i in 0..<17 {
		at := i * 512 * 1024
		a[at], b[at] = u8(i + 1), u8(i + 1)
	}
	for n in ([?]int{0, 512*1024 - 1, 512*1024, 512*1024 + 1, size-2, size-1, size}) {
		s: Read_Check_Script
		c: Read_Checks
		read_script_begin(&s, &c)
		equal, o := read_equal(&c, a[:n], b[:n])
		testing.expect_value(t, o, engine_ok())
		testing.expect(t, equal)
		testing.expect_value(t, s.polls, 1 if n == size else 0)
		if n == size do testing.expect_value(t, s.poll_at_local, 32)
	}
	for at in ([?]int{0, 512*1024, size-1}) {
		s: Read_Check_Script
		c: Read_Checks
		read_script_begin(&s, &c)
		b[at] ~= 0xff
		equal, o := read_equal(&c, a, b)
		b[at] ~= 0xff
		testing.expect_value(t, o, engine_ok())
		testing.expect(t, !equal)
		testing.expect_value(t, s.local_calls, 2*(at/(512*1024) + 1) + (1 if at == size-1 else 0))
		testing.expect_value(t, s.polls, 1 if at == size-1 else 0)
	}
	s: Read_Check_Script
	c: Read_Checks
	read_script_begin(&s, &c)
	equal, o := read_equal(&c, a, b[:0])
	testing.expect_value(t, o, engine_ok())
	testing.expect(t, !equal)
	testing.expect_value(t, c.units, u64(0))
	testing.expect_value(t, s.local_calls, 1)

	read_script_begin(&s, &c)
	s.poll_error = {.Unknown, .Authority, .IO}
	equal, o = read_equal(&c, a, b)
	testing.expect_value(t, o, s.poll_error)
	testing.expect(t, !equal)
	testing.expect_value(t, s.polls, 1)
	testing.expect_value(t, s.local_calls, 32)
}

@(test)
read_checks_byte_veto_withholds_results_at_entry_middle_and_exit :: proc(t: ^testing.T) {
	allocator := context.allocator
	bytes, err := make([]u8, 1024*1024 + 1, allocator)
	if !testing.expect_value(t, err, nil) do return
	defer testing.expect_value(t, delete(bytes, allocator), nil)
	for cut in 1..=4 {
		s: Read_Check_Script
		c: Read_Checks
		read_script_begin(&s, &c)
		s.stop_local, s.local_error = cut, engine_refuse(.Cancelled)
		digest, o := read_digest(&c, bytes)
		testing.expect_value(t, o, engine_refuse(.Cancelled))
		testing.expect_value(t, digest, dd.Digest{})
		testing.expect_value(t, s.local_calls, cut)
		testing.expect_value(t, s.polls, 0)
	}
	for cut in 1..=6 {
		s: Read_Check_Script
		c: Read_Checks
		read_script_begin(&s, &c)
		s.stop_local, s.local_error = cut, engine_refuse(.Cancelled)
		equal, checked := read_equal(&c, bytes, bytes)
		testing.expect_value(t, checked, engine_refuse(.Cancelled))
		testing.expect(t, !equal)
		testing.expect_value(t, s.local_calls, cut)
		testing.expect_value(t, s.polls, 0)
	}
}
