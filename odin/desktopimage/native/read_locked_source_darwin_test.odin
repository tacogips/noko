#+test

#+build darwin
package imagenative

import di ".."
import local "../../desktopdelivery/local"
import "core:mem"
import "core:slice"
import "core:sys/posix"
import "core:testing"

@(private = "file")
Locked_Source_Script :: struct {
	checks: Read_Checks,
	clock, high_water: u64,
	lease_clock, after_clock: u64,
	move_clock, different_grant: bool,
	samples, polls, currents, sample_cut, current_cut: int,
	current_samples: [6]int,
	denial, poll_denial: Engine_Outcome,
}

@(private = "file")
locked_source_sample :: proc(data: rawptr, b: Engine_Boundary) -> (u64, Engine_Outcome) {
	s := (^Locked_Source_Script)(data)
	s.samples += 1
	if b != s.checks.boundary do return 0, engine_refuse(.Authority)
	if s.samples == s.sample_cut do return 0, s.denial
	return s.clock, engine_ok()
}

@(private = "file")
locked_source_poll :: proc(data: rawptr, b: Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome) {
	s := (^Locked_Source_Script)(data)
	s.polls += 1
	if b != s.checks.boundary do return {}, 0, engine_refuse(.Authority)
	if engine_bad(s.poll_denial) do return {}, 0, s.poll_denial
	return b.grant, s.clock, engine_ok()
}

@(private = "file")
locked_source_current :: proc(data: rawptr, b: Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome) {
	s := (^Locked_Source_Script)(data)
	if s.currents >= len(s.current_samples) do return {}, 0, engine_refuse(.Authority)
	s.current_samples[s.currents] = s.samples
	s.currents += 1
	if b != s.checks.boundary do return {}, 0, engine_refuse(.Authority)
	if s.currents == s.current_cut do return {}, 0, s.denial
	g, now := b.grant, s.clock
	if s.different_grant do g.nonce[0] ~= 1
	if s.move_clock {
		now += 1
		s.clock = now + 1
	}
	if s.lease_clock != 0 do now = s.lease_clock
	if s.after_clock != 0 do s.clock = s.after_clock
	return g, now, engine_ok()
}

@(private = "file")
locked_source_bind :: proc(o: ^Source_Read_Owner, s: ^Locked_Source_Script, step: di.Effect) {
	// lifetime: the test owns this synthetic already-admitted boundary and
	// borrows the script and owner only for the synchronous adapter call.
	o._active, o._boundary = true, {o._grant, step}
	o._clock = 1
	s.clock, s.high_water = 1, 1
	s.checks = {
		data = s, boundary = o._boundary, failure = &o._failure, high_water = &s.high_water,
		local = locked_source_sample, poll = locked_source_poll, sampled = 1,
	}
}

@(private = "file")
locked_source_open :: proc(f: ^Locked_Source_Fixture, o: ^Source_Read_Owner, s: ^Locked_Source_Script) -> Engine_Outcome {
	return source_read_open(o, locked_source_fixture_fd(f, .Workspace), locked_source_fixture_fd(f, .Run),
	                        &f.projection, &f.baseline, &f.input, s, locked_source_current)
}

@(private = "file")
locked_source_empty :: proc(t: ^testing.T, source: ^local.Release_Source, got, want: Engine_Outcome) {
	defer local.release_source_destroy(source)
	testing.expect_value(t, got, want)
	testing.expect(t, source.build == {} && source.bundle == {} && source.description == {} &&
	                  source.revision == {} && source.target == "" && source.allocator.procedure == nil)
	for bytes in source.files do testing.expect(t, bytes == nil)
}

@(private = "file")
locked_source_unlocked :: proc(t: ^testing.T, f: ^Locked_Source_Fixture) {
	fd := posix.openat(locked_source_fixture_fd(f, .Workspace), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, fd >= 0) do return
	testing.expect_value(t, locked_source_fixture_flock(i32(fd), 2 | 4), 0)
	testing.expect_value(t, posix.close(fd), .OK)
}

@(test)
source_read_locked_checked_matches_legacy_snapshot :: proc(t: ^testing.T) {
	f: Locked_Source_Fixture
	defer locked_source_fixture_close(t, &f)
	if !locked_source_fixture_make(t, &f) do return

	legacy: Source_Read_Owner
	legacy_script: Locked_Source_Script
	defer testing.expect_value(t, source_read_close(&legacy), engine_ok())
	if !testing.expect_value(t, locked_source_open(&f, &legacy, &legacy_script), engine_ok()) do return
	boundary := Engine_Boundary{f.input.grant, .Build_Argv}
	legacy_script.clock, legacy_script.checks.boundary = 1, boundary
	first, accepted := source_read(&legacy, boundary, &f.expected)
	if !testing.expect(t, first != nil && accepted == engine_ok() && legacy_script.currents == 6) do return

	for step in ([?]di.Effect{.Build_Argv, .Source_Recheck, .Private_Copy}) {
		o: Source_Read_Owner
		s := Locked_Source_Script{move_clock = true, poll_denial = engine_ok()}
		if !testing.expect_value(t, locked_source_open(&f, &o, &s), engine_ok()) do return
		locked_source_bind(&o, &s, step)
		defer {
			o._active = false
			testing.expect_value(t, source_read_close(&o), engine_ok())
		}
		got, outcome := source_read_locked_checked(&o, &s.checks)
		defer local.release_source_destroy(&got)
		if !testing.expect_value(t, outcome, engine_ok()) do return
		testing.expect_value(t, s.currents, 5)
		testing.expect_value(t, s.current_samples[0], 1)
		for at, i in s.current_samples[1:5] do testing.expect(t, at > s.current_samples[i]+1)
		testing.expect(t, s.samples > s.current_samples[4]+1 && !s.checks.stopped)
		testing.expect(t, o._active && o._boundary == s.checks.boundary &&
		                  o._first.allocator.procedure == nil && o._second.allocator.procedure == nil)
		testing.expect(t, s.high_water == s.clock && s.high_water > o._clock && s.checks.sampled == o._clock)
		testing.expect(t, local.release_source_same_continuity(first, &got))
		testing.expect_value(t, got.description, first.description)
		for bytes, i in got.files {
			testing.expect(t, slice.equal(bytes, first.files[i]))
			if bytes != nil do testing.expect(t, raw_data(bytes) != raw_data(first.files[i]))
		}
		locked_source_unlocked(t, &f)
	}
}

@(test)
source_read_locked_checked_rejects_before_callbacks :: proc(t: ^testing.T) {
	Case :: enum { Copied, Inactive, Wrong_Step, Wrong_Boundary, Wrong_Grant, Foreign_Latch, No_Checks,
	               Missing_Local, Prior_Unknown, Prior_Stop, Unit_Overflow }
	for which in Case {
		o: Source_Read_Owner
		o._address, o._failure, o._deadline = &o, engine_ok(), 100
		o._grant = {operation = .Produce, deadline = 100, nonce = {0 = 1}}
		o._current = locked_source_current
		s: Locked_Source_Script
		o._data = &s
		locked_source_bind(&o, &s, .Build_Argv)
		c, owner := &s.checks, &o
		// Deliberately simulate a copied address without copying a live workspace.
		copy_of_owner := Source_Read_Owner{_address = &o, _failure = engine_ok()}
		foreign_latch := engine_ok()
		want := engine_refuse(.Authority)
		switch which {
		case .Copied: owner = &copy_of_owner
		case .Inactive: o._active = false
		case .Wrong_Step:
			o._boundary.step = .Sign_Storage
			c.boundary = o._boundary
		case .Wrong_Boundary: c.boundary.step = .Source_Recheck
		case .Wrong_Grant:
			o._boundary.grant.nonce[0] ~= 1
			c.boundary = o._boundary
		case .Foreign_Latch: c.failure = &foreign_latch
		case .No_Checks: c = nil
		case .Missing_Local: c.local = nil
		case .Prior_Unknown:
			want = {.Unknown, .Cancelled, .IO}
			o._failure = want
		case .Prior_Stop: c.stopped = true
		case .Unit_Overflow:
			c.units = max(u64)
			want = engine_refuse(.Bounds)
		}
		got, denied := source_read_locked_checked(owner, c)
		locked_source_empty(t, &got, denied, want)
		testing.expect(t, s.samples == 0 && s.currents == 0 && s.polls == 0)
		testing.expect_value(t, foreign_latch, engine_ok())
		if which == .Copied || which == .Foreign_Latch || which == .No_Checks {
			testing.expect_value(t, o._failure, engine_ok())
		} else {
			testing.expect(t, s.checks.stopped && o._failure == want)
		}
	}
}

@(test)
source_read_locked_checked_keeps_lease_cuts_and_veto_causes :: proc(t: ^testing.T) {
	f: Locked_Source_Fixture
	defer locked_source_fixture_close(t, &f)
	if !locked_source_fixture_make(t, &f) do return
	for cut in 0..=5 {
		o: Source_Read_Owner
		s := Locked_Source_Script{current_cut = cut, denial = {.Unknown, .Authority, .None}, poll_denial = engine_ok()}
		// The first progress veto occurs after the pre-lock lease bracket.
		if cut == 0 {
			s.sample_cut = 3
			s.denial = engine_refuse(.Cancelled)
		}
		if !testing.expect_value(t, locked_source_open(&f, &o, &s), engine_ok()) do return
		locked_source_bind(&o, &s, .Source_Recheck)
		defer {
			o._active = false
			testing.expect_value(t, source_read_close(&o), engine_ok())
		}
		got, denied := source_read_locked_checked(&o, &s.checks)
		locked_source_empty(t, &got, denied, s.denial)
		want_samples := s.current_samples[cut-1] if cut != 0 else s.sample_cut
		testing.expect(t, o._failure == s.denial && s.checks.stopped &&
		                  s.currents == max(1, cut) && s.samples == want_samples)
		again, repeated := source_read_locked_checked(&o, &s.checks)
		locked_source_empty(t, &again, repeated, s.denial)
		testing.expect(t, s.currents == max(1, cut) && s.samples == want_samples)
		locked_source_unlocked(t, &f)
	}
}

@(test)
source_read_locked_checked_rejects_clock_regressions_and_expiry :: proc(t: ^testing.T) {
	Case :: enum { Local_Before, Current, Local_After, Grant_Substitution, Grant_Expiry, Request_Expiry, After_Expiry }
	for which in Case {
		o: Source_Read_Owner
		o._address, o._failure, o._deadline = &o, engine_ok(), 120
		o._grant = {operation = .Produce, deadline = 100, nonce = {0 = 1}}
		s: Locked_Source_Script
		o._data, o._current = &s, locked_source_current
		locked_source_bind(&o, &s, .Build_Argv)
		o._clock, s.high_water, s.clock = 2, 2, 2
		want := engine_refuse(.Authority)
		calls, samples := 1, 1
		switch which {
		case .Local_Before:
			s.clock = 1
			calls = 0
		case .Current:
			s.lease_clock = 1
		case .Local_After:
			s.lease_clock, s.after_clock = 4, 3
			samples = 2
		case .Grant_Substitution:
			s.different_grant = true
		case .Grant_Expiry:
			s.lease_clock = o._grant.deadline
			want = engine_refuse(.Timeout)
		case .Request_Expiry:
			o._deadline, s.lease_clock = 90, 90
			want = engine_refuse(.Timeout)
		case .After_Expiry:
			s.after_clock = o._grant.deadline
			samples = 2
			want = engine_refuse(.Timeout)
		}
		got, outcome := source_read_locked_checked(&o, &s.checks)
		locked_source_empty(t, &got, outcome, want)
		testing.expect(t, s.checks.stopped && o._failure == want &&
		                  s.currents == calls && s.samples == samples && s.polls == 0)
		testing.expect(t, o._clock == 2 && s.high_water >= o._clock)
	}
}

@(test)
source_read_locked_checked_checks_freshness_before_resuming_local_work :: proc(t: ^testing.T) {
	f: Locked_Source_Fixture
	defer locked_source_fixture_close(t, &f)
	if !locked_source_fixture_make(t, &f) do return
	o: Source_Read_Owner
	s := Locked_Source_Script{
		poll_denial = engine_refuse(.Timeout),
		// The mandatory reply is stale at delivery even though the clock is
		// monotone and the original current still succeeded.
		after_clock = 100_000_001,
	}
	if !testing.expect_value(t, locked_source_open(&f, &o, &s), engine_ok()) do return
	locked_source_bind(&o, &s, .Build_Argv)
	defer {
		o._active = false
		testing.expect_value(t, source_read_close(&o), engine_ok())
	}
	got, outcome := source_read_locked_checked(&o, &s.checks)
	locked_source_empty(t, &got, outcome, s.poll_denial)
	testing.expect(t, s.samples == 3 && s.currents == 1 && s.polls == 1 &&
	                  s.checks.sampled == 1 && s.high_water == s.after_clock && s.checks.stopped)
	locked_source_unlocked(t, &f)
}

@(private = "file")
Locked_Source_Allocation :: struct {
	base: mem.Allocator,
	script: ^Locked_Source_Script,
	calls, frees, allocation_cut, free_cut: int,
	samples_at_allocation_failure, samples_at_free_failure: int,
}

@(private = "file")
locked_source_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                               old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	a := (^Locked_Source_Allocation)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		a.calls += 1
		if a.calls == a.allocation_cut {
			a.samples_at_allocation_failure = a.script.samples
			return nil, .Out_Of_Memory
		}
	}
	bytes, err := a.base.procedure(a.base.data, mode, size, alignment, old, old_size, loc)
	if mode == .Free && err == nil {
		a.frees += 1
		if a.frees == a.free_cut {
			// Return a fault after exercising the real free so the test does
			// not leave an allocation behind.
			a.samples_at_free_failure = a.script.samples
			return nil, .Invalid_Pointer
		}
	}
	return bytes, err
}

@(test)
source_read_locked_checked_joins_local_errors_and_cleanup :: proc(t: ^testing.T) {
	f: Locked_Source_Fixture
	defer locked_source_fixture_close(t, &f)
	if !locked_source_fixture_make(t, &f) do return

	Case :: enum { Success, Local_Allocation, Local_And_Free, Local_Pin_And_Free, Veto_Then_Free,
	               Veto_And_Free, Local_Cleanup_Only, Final_Lease_And_Free, Baseline_And_Free }
	final_local_free, second_allocation_sample: int
	for which in Case {
		o: Source_Read_Owner
		s := Locked_Source_Script{poll_denial = engine_ok()}
		a := Locked_Source_Allocation{base = context.allocator, script = &s}
		// lifetime: allocator, owner and progress script all outlive the read
		// and any returned snapshot.
		f.input.allocator = {locked_source_allocate, &a}
		defer f.input.allocator = context.allocator
		if !testing.expect_value(t, locked_source_open(&f, &o, &s), engine_ok()) do return
		locked_source_bind(&o, &s, .Private_Copy)
		defer {
			o._active = false
			testing.expect_value(t, source_read_close(&o), engine_ok())
		}
		bad_baseline: local.Release_Baseline
		want := engine_ok()
		calls := 2
		switch which {
		case .Success:
			calls = 5
		case .Local_Allocation:
			a.allocation_cut = 2
			want = {.Failed, .Allocation, .None}
		case .Local_And_Free:
			a.allocation_cut, a.free_cut = 2, 1
			want = {.Unknown, .Allocation, .Recovery_Required}
		case .Local_Pin_And_Free:
			o._expected.build.digest[0] ~= 1
			a.free_cut = 1
			want = {.Unknown, .Pin, .Recovery_Required}
		case .Veto_Then_Free:
			s.sample_cut, a.free_cut = second_allocation_sample, 1
			s.denial = engine_refuse(.Cancelled)
			want = {.Unknown, .Cancelled, .Recovery_Required}
		case .Veto_And_Free:
			s.sample_cut, a.free_cut = second_allocation_sample, 1
			s.denial = {.Unknown, .Authority, .IO}
			want = {.Unknown, .Authority, .IO}
		case .Local_Cleanup_Only:
			a.free_cut = final_local_free
			calls = 4
			want = {.Unknown, .IO, .Recovery_Required}
		case .Final_Lease_And_Free:
			s.current_cut, a.free_cut = 5, final_local_free+1
			s.denial = {.Failed, .IO, .None}
			calls = 5
			want = {.Unknown, .IO, .Recovery_Required}
		case .Baseline_And_Free:
			a.free_cut = final_local_free+1
			o._baseline = &bad_baseline
			calls = 5
			want = {.Unknown, .Identity, .Recovery_Required}
		}
		got, outcome := source_read_locked_checked(&o, &s.checks)
		if which == .Success {
			final_local_free = a.frees
			local.release_source_destroy(&got)
			if !testing.expect(t, outcome == want && s.currents == calls &&
			                      final_local_free > 0 && a.calls == a.frees) {
				return
			}
		} else {
			locked_source_empty(t, &got, outcome, want)
			testing.expect(t, s.checks.stopped && o._failure == want && s.currents == calls)
			if a.allocation_cut != 0 {
				testing.expect(t, a.calls == 2 && a.frees == 1 && s.samples == a.samples_at_allocation_failure)
			} else {
				testing.expect(t, a.calls > 0 && a.calls == a.frees && s.samples == a.samples_at_free_failure)
			}
			if which == .Local_Allocation {
				second_allocation_sample = s.samples
				if !testing.expect(t, second_allocation_sample > s.current_samples[1]) do return
			}
			if a.free_cut != 0 do testing.expect_value(t, a.samples_at_free_failure, s.samples)
		}
		locked_source_unlocked(t, &f)
	}
}

@(test)
source_read_locked_checked_preserves_local_argument_order :: proc(t: ^testing.T) {
	f: Locked_Source_Fixture
	defer locked_source_fixture_close(t, &f)
	if !locked_source_fixture_make(t, &f) do return
	for want in ([?]Engine_Outcome{{.Failed, .Allocation, .None}, engine_refuse(.Pin), engine_refuse(.Bounds)}) {
		o: Source_Read_Owner
		s := Locked_Source_Script{sample_cut = 3, denial = engine_refuse(.Cancelled), poll_denial = engine_ok()}
		if !testing.expect_value(t, locked_source_open(&f, &o, &s), engine_ok()) do return
		locked_source_bind(&o, &s, .Build_Argv)
		defer {
			o._active = false
			testing.expect_value(t, source_read_close(&o), engine_ok())
		}
		path: [1020]u8
		for &part, i in path do part = '/' if i % 240 == 0 else 'x'
		o._expected.toolchain.path = string(path[:])
		if want.primary != .Bounds do o._expected.build = {}
		if want.primary == .Allocation do o._allocator = {}
		got, denied := source_read_locked_checked(&o, &s.checks)
		locked_source_empty(t, &got, denied, want)
		testing.expect(t, o._failure == want && s.checks.stopped && s.currents == 1 && s.samples == 2)
		locked_source_unlocked(t, &f)
	}
}
