#+test

#+build darwin
package imagenative

import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"
import "core:mem"
import "core:testing"

@(private = "file")
Source_Comparison_Fixture :: struct {
	owner: Source_Read_Owner,
	images: [2][dd.Role][27]u32le,
	text: [2][8]u8,
	boundary: Engine_Boundary,
	checks: Read_Checks,
	clock: u64,
	samples, polls, current_calls, cut, poll_cut: int,
	fault: Engine_Outcome,
}

@(private = "file")
source_comparison_local :: proc(data: rawptr, boundary: Engine_Boundary) -> (u64, Engine_Outcome) {
	f := (^Source_Comparison_Fixture)(data)
	f.samples += 1
	if boundary != f.boundary do return 0, engine_refuse(.Authority)
	if f.samples == f.cut do return f.clock, f.fault
	return f.clock, engine_ok()
}

@(private = "file")
source_comparison_poll :: proc(data: rawptr, boundary: Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome) {
	f := (^Source_Comparison_Fixture)(data)
	f.polls += 1
	if boundary != f.boundary do return {}, 0, engine_refuse(.Authority)
	if f.polls == f.poll_cut do return boundary.grant, f.clock, f.fault
	return boundary.grant, f.clock, engine_ok()
}

@(private = "file")
source_comparison_current :: proc(data: rawptr, boundary: Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome) {
	f := (^Source_Comparison_Fixture)(data)
	f.current_calls += 1
	if boundary != f.boundary do return {}, 0, engine_refuse(.Authority)
	return boundary.grant, 1, engine_ok()
}

@(private = "file")
source_comparison_fixture :: proc(f: ^Source_Comparison_Fixture) {
	f^ = {}
	o := &f.owner
	f.boundary = {
		grant = {nonce = {0 = 1}, operation = .Produce, namespace = .Fixture, deadline = 1_000_000_000},
		step = .Private_Copy,
	}
	o._address, o._grant, o._boundary = o, f.boundary.grant, {f.boundary.grant, .Source_Recheck}
	o._clock, o._deadline = 1, f.boundary.grant.deadline
	o._expected.build, o._expected.bundle = {{0 = 1}, {0 = 2}}, {{0 = 3}, {0 = 4}}
	o._expected.revision = "0123456789012345678901234567890123456789"
	o._expected.target = local.RELEASE_SOURCE_TARGET
	o._stage.version = "1.2.3"
	kinds := [dd.BUNDLE_MEMBER_COUNT]dd.Member_Kind{
		.Directory, .Plist, .Directory, .Executable, .Executable, .Executable, .Directory, .Icon,
	}
	layout := ENGINE_SIGNED_LAYOUT
	for kind, i in kinds {
		entry := layout[i+1]
		o._stage.members[i] = {name = entry.path, kind = kind, role = entry.role, mode = entry.mode}
	}
	for source, slot in ([2]^local.Release_Source{&o._first, &o._second}) {
		source.build, source.bundle = o._expected.build, o._expected.bundle
		source.target = o._expected.target
		copy(source.revision[:], o._expected.revision)
		// These synthetic witnesses exercise the actual continuity predicate.
		source._continuity.build, source._continuity.bundle = source.build, source.bundle
		source._continuity.evidence_bytes[0] = 1
		for member, i in o._stage.members {
			#partial switch member.kind {
			case .Executable:
				f.images[slot][member.role] = ENGINE_TEST_MACH
				source.files[i] = mem.slice_to_bytes(f.images[slot][member.role][:])
			case .Plist:
				copy(f.text[slot][:4], "test")
				source.files[i] = f.text[slot][:4]
			case .Icon:
				copy(f.text[slot][4:], "icon")
				source.files[i] = f.text[slot][4:]
			}
			if member.kind != .Directory {
				o._stage.members[i].length = u64(len(source.files[i]))
				o._stage.members[i].digest = dd.digest_bytes(source.files[i])
			}
		}
		// The production gate uses this marker for slot occupancy. The
		// fixture owns only in-place bytes and never calls owner teardown.
		source.allocator = context.allocator
		source.description = o._stage
	}
	o._failure = engine_ok()
	// lifetime: the fixture stays in place through all synchronous calls.
	o._data, o._current = f, source_comparison_current
	f.checks = {
		data = f, boundary = f.boundary, local = source_comparison_local, poll = source_comparison_poll,
		high_water = &o._clock, sampled = o._clock, failure = &o._failure,
	}
	f.clock = o._clock
}

@(private = "file")
source_comparison_stored :: proc(f: ^Source_Comparison_Fixture) -> Engine_Outcome {
	return source_read_compare_stored_checked(&f.owner, f.boundary, &f.owner._second, &f.checks)
}

@(test)
source_read_comparison_checked_matches_legacy_and_preserves_slots :: proc(t: ^testing.T) {
	f: Source_Comparison_Fixture
	source_comparison_fixture(&f)
	o := &f.owner
	before := o._boundary
	first_bytes, second_bytes := raw_data(o._first.files[3]), raw_data(o._second.files[3])
	if !testing.expect_value(t, source_read_copy_gate(o, f.boundary, &o._second), engine_ok()) do return
	testing.expect_value(t, f.current_calls, 2)
	o._boundary = before
	testing.expect_value(t, source_read_matches_stage_checked(o, &o._first, &f.checks), engine_ok())
	testing.expect_value(t, source_read_compare_checked(&o._first, &o._second, &f.checks), engine_ok())
	testing.expect_value(t, source_comparison_stored(&f), engine_ok())
	testing.expect(t, f.samples > 0 && !f.checks.stopped && !o._active)
	testing.expect_value(t, f.current_calls, 2)
	testing.expect_value(t, o._boundary, before)
	testing.expect(t, first_bytes != second_bytes && first_bytes == raw_data(o._first.files[3]) &&
	                  second_bytes == raw_data(o._second.files[3]) &&
	                  local.release_source_same_continuity(&o._first, &o._second))
}

@(test)
source_read_comparison_checked_rejects_invalid_stored_operands :: proc(t: ^testing.T) {
	Case :: enum { Pointer, Grant, Step, Unoccupied, Active, Progress_Boundary, Foreign_Latch, Missing_Progress }
	for which in Case {
		f: Source_Comparison_Fixture
		source_comparison_fixture(&f)
		o := &f.owner
		source := &o._second
		before := o._boundary
		b := f.boundary
		c := &f.checks
		other := engine_ok()
		switch which {
		case .Pointer: source = &o._first
		case .Grant: b.grant.nonce[0] ~= 1
		case .Step: b.step = .Source_Recheck
		case .Unoccupied: o._second.allocator = {}
		case .Active: o._active = true
		case .Progress_Boundary: f.checks.boundary.step = .Source_Recheck
		case .Foreign_Latch: f.checks.failure = &other
		case .Missing_Progress: c = nil
		}
		want := engine_refuse(.Authority)
		testing.expect_value(t, source_read_compare_stored_checked(o, b, source, c), want)
		testing.expect(t, f.samples == 0 && f.polls == 0 && f.current_calls == 0)
		testing.expect_value(t, o._active, which == .Active)
		testing.expect_value(t, o._boundary, before)
		testing.expect_value(t, other, engine_ok())
		testing.expect_value(t, o._failure, engine_ok() if which >= .Foreign_Latch else want)
	}
}

@(test)
source_read_comparison_checked_preserves_stage_error_order :: proc(t: ^testing.T) {
	Case :: enum { Pin, Witness, Directory, Length, Digest, Loader, Second_Pin, Final_Witness }
	for which in Case {
		f: Source_Comparison_Fixture
		source_comparison_fixture(&f)
		o := &f.owner
		err := dd.Error.Identity
		switch which {
		case .Pin:
			o._first.target = ""
			err = .Pin
		case .Witness:
			o._first._continuity.evidence_bytes[0] = 0
		case .Directory:
			o._first.files[0] = f.text[0][:]
			o._second.target = "" // First-slot Membership precedes second-slot Pin.
			err = .Membership
		case .Length:
			o._first.files[1] = o._first.files[1][:1]
		case .Digest:
			o._first.files[1][0] ~= 1
		case .Loader:
			o._first.files[3][0] = 0
			// Keep length and digest valid to reach the executable validator.
			o._stage.members[3].digest = dd.digest_bytes(o._first.files[3])
			o._first.description, o._second.description = o._stage, o._stage
		case .Second_Pin:
			o._second.target = ""
			err = .Pin
		case .Final_Witness:
			o._second._continuity.evidence_bytes[0] = 2
		}
		want := engine_refuse(err)
		if !testing.expect_value(t, source_read_copy_gate(o, f.boundary, &o._second), want) do return
		testing.expect_value(t, f.current_calls, 1)
		// Reuse the same observations with a fresh synthetic latch.
		o._failure = engine_ok()
		testing.expect_value(t, source_comparison_stored(&f), want)
		testing.expect_value(t, o._failure, want)
		testing.expect_value(t, f.current_calls, 1)
		samples := f.samples
		testing.expect_value(t, source_comparison_stored(&f), want)
		testing.expect_value(t, f.samples, samples)
		if which <= .Length do testing.expect_value(t, samples, 0)
	}
}

@(test)
source_read_comparison_checked_stops_at_every_stored_sample :: proc(t: ^testing.T) {
	f: Source_Comparison_Fixture
	source_comparison_fixture(&f)
	if !testing.expect_value(t, source_comparison_stored(&f), engine_ok()) do return
	calls := f.samples
	if !testing.expect(t, calls > 0 && f.polls == 0) do return
	for cut in 1..=calls {
		source_comparison_fixture(&f)
		f.cut, f.fault = cut, engine_refuse(.Cancelled)
		if !testing.expect_value(t, source_comparison_stored(&f), f.fault) do return
		testing.expect_value(t, f.owner._failure, f.fault)
		testing.expect(t, f.checks.stopped)
		testing.expect_value(t, f.samples, cut)
		testing.expect(t, f.polls == 0 && f.current_calls == 0)
		testing.expect_value(t, source_comparison_stored(&f), f.fault)
		testing.expect_value(t, f.samples, cut)
	}
}

@(test)
source_read_comparison_checked_preserves_veto_and_cleanup_tuples :: proc(t: ^testing.T) {
	rows := [?]struct{ input, expected: Engine_Outcome }{
		{{.Unknown, .Authority, .None}, {.Unknown, .Authority, .None}},
		{{.Refused, .Timeout, .IO}, {.Unknown, .Timeout, .IO}},
		{{.Complete, .None, .IO}, {.Unknown, .IO, .IO}},
		{{.Failed, .IO, .None}, {.Failed, .IO, .None}},
		{{.Failed, .Allocation, .None}, {.Failed, .Allocation, .None}},
	}
	for row in rows {
		f: Source_Comparison_Fixture
		source_comparison_fixture(&f)
		f.checks.units = 4096
		f.poll_cut, f.fault = 1, row.input
		testing.expect_value(t, source_comparison_stored(&f), row.expected)
		testing.expect_value(t, f.owner._failure, row.expected)
		testing.expect_value(t, source_comparison_stored(&f), row.expected)
		testing.expect(t, f.checks.stopped && f.samples == 1 && f.polls == 1 && f.current_calls == 0)
	}
	f: Source_Comparison_Fixture
	source_comparison_fixture(&f)
	// The plist and executable digests take two samples each. The next
	// sample is the checked loader's first callback.
	f.cut, f.fault = 5, {.Unknown, .Authority, .IO}
	testing.expect_value(t, source_comparison_stored(&f), f.fault)
	testing.expect_value(t, f.owner._failure, f.fault)
	testing.expect_value(t, f.samples, f.cut)

	source_comparison_fixture(&f)
	f.owner._failure = {.Unknown, .Stale, .IO}
	f.fault, f.cut = {.Unknown, .Timeout, .Authority}, 1
	testing.expect_value(t, source_comparison_stored(&f), Engine_Outcome{.Unknown, .Stale, .IO})
	testing.expect(t, f.samples == 0 && f.polls == 0 && f.current_calls == 0)
}

@(test)
source_read_comparison_checked_equality_mismatch_precedes_return_sample :: proc(t: ^testing.T) {
	f: Source_Comparison_Fixture
	source_comparison_fixture(&f)
	o := &f.owner
	o._second.files[1][0] ~= 1
	f.cut, f.fault = 2, {.Unknown, .Timeout, .IO}
	testing.expect_value(t, source_read_compare_checked(&o._first, &o._second, &f.checks), engine_refuse(.Stale))
	testing.expect_value(t, f.samples, 1)

	source_comparison_fixture(&f)
	o._second.files[1] = o._second.files[1][:1]
	f.cut = 1
	testing.expect_value(t, source_read_compare_checked(&o._first, &o._second, &f.checks), engine_refuse(.Stale))
	testing.expect_value(t, f.samples, 0)
}

@(test)
source_read_comparison_checked_continuing_digest_and_equal_poll :: proc(t: ^testing.T) {
	size :: 16*1024*1024 + 1
	allocator := context.allocator
	buf, err := make([]u8, 2*size, allocator)
	if !testing.expect_value(t, err, nil) do return
	defer testing.expect_value(t, delete(buf, allocator), nil)
	a, b := buf[:size], buf[size:]
	mach := ENGINE_TEST_MACH
	copy(a, mem.slice_to_bytes(mach[:]))
	copy(b, a)

	f: Source_Comparison_Fixture
	for stop in ([2]bool{false, true}) {
		source_comparison_fixture(&f)
		o := &f.owner
		o._first.files[3] = a
		o._stage.members[3].length, o._stage.members[3].digest = size, dd.digest_bytes(a)
		o._first.description = o._stage
		f.fault = {.Unknown, .Authority, .IO}
		if stop do f.poll_cut = 1
		want := f.fault if stop else engine_ok()
		testing.expect_value(t, source_read_matches_stage_checked(o, &o._first, &f.checks), want)
		testing.expect_value(t, f.polls, 1)

		source_comparison_fixture(&f)
		o._first.files[3], o._second.files[3] = a, b
		f.fault = {.Unknown, .Authority, .IO}
		if stop do f.poll_cut = 1
		testing.expect_value(t, source_read_compare_checked(&o._first, &o._second, &f.checks), want)
		testing.expect_value(t, f.polls, 1 if stop else 2)
		if stop do testing.expect_value(t, f.samples, 34) // Small plist, then 16 paired blocks.
	}
}
