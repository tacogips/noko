#+test

#+build darwin
package imagenative

import "core:mem"
import "core:testing"
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"

@(private = "file")
Source_Valid_Script :: struct {
	boundary: Engine_Boundary,
	failure, veto: Engine_Outcome,
	high_water: u64,
	locals, polls, currents: int,
	stop_local, stop_current: int,
	stop_poll: bool,
	poll_currents: int,
}

@(private = "file")
source_valid_test_local :: proc(data: rawptr, boundary: Engine_Boundary) -> (u64, Engine_Outcome) {
	s := (^Source_Valid_Script)(data)
	s.locals += 1
	if boundary != s.boundary do return 0, engine_refuse(.Authority)
	if s.locals == s.stop_local do return 1, s.veto
	return 1, engine_ok()
}

@(private = "file")
source_valid_test_poll :: proc(data: rawptr, boundary: Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome) {
	s := (^Source_Valid_Script)(data)
	s.polls += 1
	s.poll_currents = s.currents
	if boundary != s.boundary do return {}, 0, engine_refuse(.Authority)
	return boundary.grant, 1, s.veto if s.stop_poll else engine_ok()
}

@(private = "file")
source_valid_test_current :: proc(data: rawptr, boundary: Engine_Boundary, purpose: Source_Copy_Purpose) -> Engine_Outcome {
	s := (^Source_Valid_Script)(data)
	s.currents += 1
	if boundary != s.boundary || purpose != .Forward do return engine_refuse(.Authority)
	return s.veto if s.currents == s.stop_current else engine_ok()
}

@(private = "file")
source_valid_test_checks :: proc(f: ^Source_Copy_Test, s: ^Source_Valid_Script, c: ^Read_Checks) {
	f.request.boundary.grant.namespace = .Fixture
	f.request.boundary.grant.deadline = 1_000_000_000
	f.request.boundary.grant.nonce[0] = 1
	s^ = {boundary = f.request.boundary, failure = engine_ok(), high_water = 1}
	// lifetime: f, s and c are stationary until validation and its last
	// synchronous progress or custody callback return.
	c^ = {
		data = s, boundary = s.boundary, local = source_valid_test_local, poll = source_valid_test_poll,
		high_water = &s.high_water, sampled = 1, failure = &s.failure,
	}
	f.owner._boundary = s.boundary
	f.owner._custody = {s, source_valid_test_current}
}

@(test)
source_valid_checked_stops_at_every_local_cut :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	ready := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	if !ready do return
	s: Source_Valid_Script
	c: Read_Checks
	source_valid_test_checks(&f, &s, &c)
	if !testing.expect_value(t, source_copy_source_valid(&f.owner, f.request, &f.source), engine_ok()) do return
	legacy_currents := s.currents
	testing.expect_value(t, legacy_currents, 5)
	source_valid_test_checks(&f, &s, &c)
	if !testing.expect_value(t, source_copy_source_valid_checked(&c, &f.owner, f.request, &f.source), engine_ok()) do return
	testing.expect_value(t, s.currents, legacy_currents)
	testing.expect_value(t, s.polls, 0)
	testing.expect_value(t, s.failure, engine_ok())
	cuts := s.locals
	if !testing.expect(t, cuts > 3 * legacy_currents, "includes executable load checks") do return

	vetoes := [?]Engine_Outcome{
		{.Refused, .Cancelled, .None},
		{.Unknown, .Authority, .IO},
		{.Refused, .Timeout, .None},
	}
	for cut in 1..=cuts {
		source_valid_test_checks(&f, &s, &c)
		s.stop_local, s.veto = cut, vetoes[(cut-1) % len(vetoes)]
		testing.expect_value(t, source_copy_source_valid_checked(&c, &f.owner, f.request, &f.source), s.veto)
		testing.expect_value(t, s.failure, s.veto)
		testing.expect(t, c.stopped)
		testing.expect_value(t, s.locals, cut)
		testing.expect_value(t, s.polls, 0)
		currents := s.currents
		testing.expect_value(t, source_copy_source_valid_checked(&c, &f.owner, f.request, &f.source), s.veto)
		testing.expect_value(t, s.currents, currents)
		testing.expect_value(t, s.locals, cut)
	}
	testing.expect_value(t, f.source.description, f.stage)
	testing.expect_value(t, f.owner._boundary, f.request.boundary)
	testing.expect(t, f.owner._self == nil && !f.owner._ready && f.owner._tree.root_id == {})
	source_copy_test_sentinel(t, &f)
	source_copy_test_missing(t, f.root, SOURCE_COPY_TEST_LEAF)
}

@(test)
source_valid_checked_refusal_order :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	ready := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	if !ready do return
	s: Source_Valid_Script
	c: Read_Checks
	original := f.stage
	original_files := f.source.files
	cases := [?]struct { error: dd.Error, currents: int }{
		{.Pin, 0}, {.Pin, 0}, {.Pin, 0}, {.Pin, 0}, {.Pin, 0}, {.Pin, 0},
		{.Membership, 0}, {.Membership, 0}, {.Bounds, 0}, {.Pin, 0}, {.Stale, 1}, {.Image, 2},
	}
	for item, i in cases {
		source_valid_test_checks(&f, &s, &c)
		f.stage, f.source.files = original, original_files
		f.request.stage = &f.stage
		f.request.build = f.source.build
		f.request.bundle = f.source.bundle
		f.request.revision = SOURCE_COPY_TEST_REVISION
		f.source.target = local.RELEASE_SOURCE_TARGET
		switch i {
		case 0: f.request.stage = nil
		case 1: f.stage.version = "1.2.4"
		case 2: f.request.build.generation = {}
		case 3: f.request.bundle.digest[1] = 1
		case 4: f.source.target = "darwin-x64"
		case 5: f.request.revision = "0123456789abcdef0123456789abcdef01234568"
		case 6: f.stage.members[0].mode = 0o700
		case 7: f.source.files[0] = f.icon[:]
		case 8: f.stage.members[1].length, f.stage.members[1].digest = dd.MAX_RECORD_BYTES + 1, {}
		case 9: f.stage.members[1].digest = {}
		case 10: f.stage.members[1].digest[1] = 255 - f.stage.members[1].digest[1]
		case 11:
			f.source.files[3] = f.source.files[3][:15]
			f.stage.members[3].length = 15
			f.stage.members[3].digest = dd.digest_bytes(f.source.files[3])
		}
		f.source.description = f.stage
		if i == 1 {
			f.source.description.version = original.version
			// A veto at the return cut cannot replace a known mismatch.
			s.stop_local, s.veto = 2, engine_refuse(.Cancelled)
		}
		s.stop_current = item.currents + 1
		if i != 1 do s.veto = engine_refuse(.Cancelled)
		if i == 10 do s.stop_local = 21
		expected := engine_refuse(item.error)
		testing.expect_value(t, source_copy_source_valid(&f.owner, f.request, &f.source), expected)
		testing.expect_value(t, s.currents, item.currents)
		s.currents = 0
		testing.expect_value(t, source_copy_source_valid_checked(&c, &f.owner, f.request, &f.source), expected)
		testing.expect_value(t, s.failure, expected)
		testing.expect_value(t, s.currents, item.currents)
		if i == 1 do testing.expect_value(t, s.locals, 1)
	}

	source_valid_test_checks(&f, &s, &c)
	testing.expect_value(t, source_copy_source_valid_checked(&c, &f.owner, f.request, nil), engine_refuse(.Pin))
	testing.expect_value(t, s.locals, 0)
	testing.expect_value(t, source_copy_source_valid_checked(nil, &f.owner, f.request, &f.source), engine_refuse(.Authority))
}

@(test)
source_valid_checked_custody_and_cleanup_precedence :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	ready := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	if !ready do return
	s: Source_Valid_Script
	c: Read_Checks
	outcomes := [?]struct { cause, want: Engine_Outcome }{
		{{.Failed, .IO, .None}, {.Failed, .IO, .None}},
		{{.Unknown, .Authority, .None}, {.Unknown, .Authority, .None}},
		{{.Failed, .Allocation, .IO}, {.Unknown, .Allocation, .IO}},
		{{.Unknown, .None, .IO}, {.Unknown, .IO, .IO}},
	}
	for item in outcomes {
		source_valid_test_checks(&f, &s, &c)
		s.stop_current, s.veto = 1, item.cause
		// Nine equal description strings each have a before and after
		// sample, followed by the pre-hash sample.
		s.stop_local = 20
		testing.expect_value(t, source_copy_source_valid_checked(&c, &f.owner, f.request, &f.source), item.want)
		testing.expect_value(t, s.failure, item.want)
		testing.expect_value(t, s.currents, 1)
		testing.expect_value(t, s.locals, 19)
	}
	source_valid_test_checks(&f, &s, &c)
	s.failure = {.Unknown, .Timeout, .IO}
	testing.expect_value(t, source_copy_source_valid_checked(&c, &f.owner, f.request, &f.source), s.failure)
	testing.expect_value(t, s.locals, 0)
	testing.expect_value(t, s.currents, 0)

	source_valid_test_checks(&f, &s, &c)
	c.boundary.grant.nonce[0] = 2
	testing.expect_value(t, source_copy_source_valid_checked(&c, &f.owner, f.request, &f.source), engine_refuse(.Authority))
	testing.expect_value(t, s.locals, 0)
	testing.expect_value(t, s.currents, 0)
}

@(test)
source_valid_checked_byte_poll_and_legacy_chunks :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	ready := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	if !ready do return
	limit :: 16 * SOURCE_COPY_COMPARE_CHUNK
	executable, alloc_err := make([]u8, limit + 2)
	if !testing.expect_value(t, alloc_err, mem.Allocator_Error.None) do return
	defer delete(executable)
	copy(executable, f.source.files[3])
	s: Source_Valid_Script
	c: Read_Checks
	for length in ([?]int{limit, limit + 1}) {
		f.source.files[3] = executable[:length]
		f.stage.members[3].length = u64(length)
		f.stage.members[3].digest = dd.digest_bytes(f.source.files[3])
		f.source.description = f.stage
		source_valid_test_checks(&f, &s, &c)
		testing.expect_value(t, source_copy_source_valid_checked(&c, &f.owner, f.request, &f.source), engine_ok())
		tail := 1 if length > limit else 0
		testing.expect_value(t, s.polls, tail)
		testing.expect_value(t, s.currents, 20 + tail)
	}

	source_valid_test_checks(&f, &s, &c)
	s.stop_poll, s.veto = true, {.Unknown, .Authority, .IO}
	testing.expect_value(t, source_copy_source_valid_checked(&c, &f.owner, f.request, &f.source), s.veto)
	testing.expect_value(t, s.polls, 1)
	testing.expect_value(t, s.currents, 17)
	testing.expect_value(t, s.poll_currents, s.currents)
	testing.expect_value(t, s.failure, s.veto)

	// Description equality visits both operands before the first hash or
	// custody call. The borrowed strings may be backed by separate buffers.
	first, second := executable[:limit/2+1], executable[limit/2+1:]
	copy(second, first)
	f.stage.version, f.source.description.version = string(first), string(second)
	source_valid_test_checks(&f, &s, &c)
	s.stop_poll, s.veto = true, engine_refuse(.Timeout)
	testing.expect_value(t, source_copy_source_valid_checked(&c, &f.owner, f.request, &f.source), s.veto)
	testing.expect_value(t, s.polls, 1)
	testing.expect_value(t, s.currents, 0)
}

@(test)
source_valid_legacy_copy_refuses_before_creating_candidate :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	ready := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	if !ready do return
	f.icon[0] = 'x'
	testing.expect_value(t, source_copy_test_create(&f), engine_refuse(.Stale))
	source_copy_test_missing(t, f.root, SOURCE_COPY_TEST_LEAF)
	source_copy_test_sentinel(t, &f)
}
