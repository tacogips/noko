#+test

#+build darwin
package imagenative

import "core:mem"
import "core:sys/posix"
import "core:testing"
import dd "../../desktopdelivery"

@(private = "file")
Copy_Observe_Script :: struct {
	owner: ^Source_Copy_Owner,
	boundary: Engine_Boundary,
	slot: Source_Copy_Slot,
	latch, veto: Engine_Outcome,
	high_water: u64,
	samples, currents, polls, stop_at, stop_current, first_closed, first_comparison: int,
	stop_after_alloc, fail_alloc, fail_free: bool,
	allocs, frees, allocation_size, free_size: int,
	backing: mem.Allocator,
	fault: enum { None, Close, Name },
	fault_at: int,
	fault_result: posix.result,
}

@(private = "file")
copy_observe_test_local :: proc(data: rawptr, b: Engine_Boundary) -> (u64, Engine_Outcome) {
	s := (^Copy_Observe_Script)(data)
	s.samples += 1
	node := &s.owner._nodes[s.slot]
	if !node.open && s.first_closed == 0 do s.first_closed = s.samples
	if s.currents == 2 && s.first_comparison == 0 do s.first_comparison = s.samples
	if s.samples == s.fault_at {
		switch s.fault {
		case .None:
		case .Close: s.fault_result = posix.close(node.fd)
		case .Name:
			s.fault_result = posix.renameat(s.owner._parent, source_copy_leaf(s.owner, .Candidate),
				s.owner._parent, "fixture-moved")
		}
	}
	posix.set_errno(.EIO)
	if b != s.boundary do return 0, engine_refuse(.Authority)
	if s.samples == s.stop_at || (s.stop_after_alloc && s.allocs != 0) do return 1, s.veto
	return 1, engine_ok()
}

@(private = "file")
copy_observe_test_poll :: proc(data: rawptr, b: Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome) {
	s := (^Copy_Observe_Script)(data)
	s.polls += 1
	if b != s.boundary do return {}, 0, engine_refuse(.Authority)
	return b.grant, 1, engine_ok()
}

@(private = "file")
copy_observe_test_current :: proc(data: rawptr, b: Engine_Boundary, purpose: Source_Copy_Purpose) -> Engine_Outcome {
	s := (^Copy_Observe_Script)(data)
	if b != s.boundary || purpose != .Forward do return engine_refuse(.Authority)
	s.currents += 1
	return s.veto if s.currents == s.stop_current else engine_ok()
}

@(private = "file")
copy_observe_test_memory :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr,
	old_size: int, location := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	s := (^Copy_Observe_Script)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		s.allocs += 1
		s.allocation_size = size
		if s.fail_alloc do return nil, .Out_Of_Memory
	}
	if mode == .Free {
		s.frees += 1
		s.free_size = old_size
	}
	bytes, err := s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, location)
	// Report a cleanup error after releasing the private allocation.
	if mode == .Free && s.fail_free && err == .None do return nil, .Invalid_Argument
	return bytes, err
}

@(private = "file")
copy_observe_test_begin :: proc(f: ^Source_Copy_Test, slot: Source_Copy_Slot, s: ^Copy_Observe_Script, c: ^Read_Checks) {
	s^ = {owner = &f.owner, boundary = f.request.boundary, slot = slot,
		latch = engine_ok(), high_water = 1, veto = engine_refuse(.Cancelled), backing = context.allocator,
		fault_result = posix.result(-1)}
	s.boundary.grant.namespace = .Fixture
	s.boundary.grant.deadline = 1_000_000_000
	s.boundary.grant.nonce[0] = 1
	// lifetime: owner, script and latch stay at fixed addresses for each
	// synchronous call. Tests clear any retained script allocation first.
	f.owner._boundary = s.boundary
	f.owner._custody = {s, copy_observe_test_current}
	c^ = {data = s, boundary = s.boundary, local = copy_observe_test_local,
		poll = copy_observe_test_poll, high_water = &s.high_water, sampled = 1, failure = &s.latch}
}

@(test)
read_copy_observe_checked_first_and_repeat_readback :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	opened := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	if !opened do return
	bytes, allocated := make([]u8, 8 * SOURCE_COPY_COMPARE_CHUNK + 1)
	if !testing.expect_value(t, allocated, mem.Allocator_Error.None) do return
	defer delete(bytes)
	copy(bytes, f.icon[:])
	bytes[len(bytes) - 1] = 7
	f.source.files[7] = bytes
	f.stage.members[7].length, f.stage.members[7].digest = u64(len(bytes)), dd.digest_bytes(bytes)
	f.source.description = f.stage
	if !testing.expect_value(t, source_copy_test_create(&f), engine_ok()) do return

	s: Copy_Observe_Script
	c: Read_Checks
	o := &f.owner
	saved := &o._files[.Icon]
	pin := saved.pin
	if !testing.expect_value(t, destroy_held_file(saved), Held_File_Error.None) do return
	fd := o._nodes[.Icon].fd
	position := posix.lseek(fd, 3, .SET)
	if !testing.expect_value(t, position, 3) do return
	copy_observe_test_begin(&f, .Icon, &s, &c)
	if !testing.expect_value(t, source_copy_observe_checked(&c, o, .Icon, bytes, context.allocator), engine_ok()) do return
	testing.expect_value(t, s.currents, 11)
	testing.expect_value(t, s.polls, 1)
	testing.expect_value(t, saved.pin, pin)
	testing.expect_value(t, posix.lseek(fd, 0, .CUR), position)
	first := raw_data(saved.bytes)
	units := c.units
	testing.expect_value(t, source_copy_reopen_checked(&c, o, .Icon), engine_ok())
	testing.expect_value(t, s.currents, 13)
	testing.expect(t, c.units > units)
	testing.expect_value(t, saved.pin, pin)

	allocator := mem.Allocator{copy_observe_test_memory, &s}
	copy_observe_test_begin(&f, .Icon, &s, &c)
	testing.expect_value(t, source_copy_observe_checked(&c, o, .Icon, bytes, allocator), engine_ok())
	testing.expect_value(t, s.currents, 11)
	testing.expect_value(t, s.polls, 1)
	testing.expect_value(t, s.allocs, 1)
	testing.expect_value(t, s.frees, 1)
	testing.expect_value(t, s.allocation_size, len(bytes))
	testing.expect_value(t, s.free_size, len(bytes))
	testing.expect(t, raw_data(saved.bytes) == first)
	testing.expect_value(t, saved.pin, pin)
	comparison := s.first_comparison

	// Veto before the second half of the first legacy block. Current must
	// not move to the next 1 MiB block, and scratch is still freed.
	copy_observe_test_begin(&f, .Icon, &s, &c)
	s.stop_at = comparison + 2
	testing.expect_value(t, source_copy_observe_checked(&c, o, .Icon, bytes, allocator), s.veto)
	testing.expect_value(t, s.currents, 2)
	testing.expect_value(t, s.samples, s.stop_at)
	testing.expect_value(t, s.frees, 1)
	testing.expect(t, raw_data(saved.bytes) == first)
	testing.expect_value(t, source_copy_reopen_checked(&c, o, .Icon), s.veto)
	testing.expect_value(t, s.samples, s.stop_at)

	// A mismatch in that half must win before its return tick.
	copy_observe_test_begin(&f, .Icon, &s, &c)
	s.stop_at = comparison + 3
	bytes[SOURCE_COPY_COMPARE_CHUNK / 2] ~= 1
	testing.expect_value(t, source_copy_observe_checked(&c, o, .Icon, bytes, allocator), engine_refuse(.Stale))
	testing.expect_value(t, s.samples, s.stop_at - 1)
	testing.expect_value(t, s.currents, 2)
	testing.expect_value(t, s.frees, 1)
	testing.expect_value(t, saved.pin, pin)
	source_copy_test_sentinel(t, &f)
}

@(test)
read_copy_observe_checked_error_and_cleanup_matrix :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	opened := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	if !opened || !testing.expect_value(t, source_copy_test_create(&f), engine_ok()) do return
	s: Copy_Observe_Script
	c: Read_Checks
	o := &f.owner
	saved := &o._files[.Plist]
	pin, first := saved.pin, raw_data(saved.bytes)
	allocator := mem.Allocator{copy_observe_test_memory, &s}

	for which in ([?]string{"allocation", "read veto", "read veto and cleanup", "comparison veto and cleanup",
		"first cleanup", "cleanup only", "length mismatch and cleanup", "full pin mismatch"}) {
		copy_observe_test_begin(&f, .Plist, &s, &c)
		s.veto = {.Unknown, .Authority, .None}
		bytes := f.plist[:]
		want: Engine_Outcome
		want_frees, want_currents := 1, 1
		switch which {
		case "allocation":
			s.fail_alloc = true
			want, want_frees = {.Failed, .Allocation, .None}, 0
		case "read veto":
			s.stop_after_alloc = true
			want = s.veto
		case "read veto and cleanup":
			s.stop_after_alloc, s.fail_free = true, true
			want = {.Unknown, .Authority, .IO}
		case "comparison veto and cleanup":
			s.stop_current, s.fail_free = 2, true
			want, want_currents = {.Unknown, .Authority, .IO}, 2
		case "first cleanup":
			s.veto = {.Unknown, .Authority, .Metadata}
			s.stop_current, s.fail_free = 2, true
			want, want_currents = s.veto, 2
		case "cleanup only":
			s.fail_free = true
			want, want_currents = {.Unknown, .IO, .IO}, 2
		case "length mismatch and cleanup":
			bytes = bytes[:len(bytes) - 1]
			s.fail_free = true
			want = {.Unknown, .Stale, .IO}
		case "full pin mismatch":
			saved.pin.leaf[0] ~= 1
			want, want_frees = engine_refuse(.Stale), 0
		}
		testing.expect_value(t, source_copy_observe_checked(&c, o, .Plist, bytes, allocator), want)
		testing.expect_value(t, s.latch, want)
		testing.expect_value(t, s.currents, want_currents)
		testing.expect_value(t, s.frees, want_frees)
		testing.expect_value(t, s.allocs, 0 if which == "full pin mismatch" else 1)
		if want_frees != 0 do testing.expect_value(t, s.free_size, len(f.plist))
		testing.expect(t, raw_data(saved.bytes) == first)
		saved.pin = pin
		samples := s.samples
		testing.expect_value(t, source_copy_observe_checked(&c, o, .Plist, bytes, allocator), want)
		testing.expect_value(t, s.samples, samples)
	}
}

@(test)
read_copy_reopen_checked_descriptor_and_stop_matrix :: proc(t: ^testing.T) {
	close_cut: int
	for which in ([?]string{"success", "before close", "after close", "after open", "post custody", "close error", "missing name"}) {
		f: Source_Copy_Test
		opened := source_copy_test_init(t, &f)
		defer source_copy_test_end(t, &f)
		if !opened || !testing.expect_value(t, source_copy_test_create(&f), engine_ok()) do return
		s: Copy_Observe_Script
		c: Read_Checks
		o := &f.owner
		copy_observe_test_begin(&f, .Candidate, &s, &c)
		node := &o._nodes[.Candidate]
		pin := node.creation
		fd := node.fd
		want := engine_ok()
		want_open, want_currents := true, 1
		switch which {
		case "success":
			want_currents = 2
		case "before close":
			s.stop_at, want = close_cut - 1, s.veto
		case "after close":
			s.stop_at, want_open, want = close_cut, false, {.Unknown, .Cancelled, .None}
		case "after open":
			// After close, sample before named stat, after named validation,
			// before open, then after acquisition and before held stat.
			s.stop_at, want = close_cut + 4, {.Unknown, .Cancelled, .None}
		case "post custody":
			s.stop_current, want_currents, want = 2, 2, s.veto
		case "close error":
			s.fault, s.fault_at = .Close, close_cut - 1
			want_open, want = false, {.Unknown, .IO, .IO}
		case "missing name":
			s.fault, s.fault_at = .Name, close_cut
			want_open, want = false, {.Unknown, .Membership, .None}
		}
		testing.expect_value(t, source_copy_reopen_checked(&c, o, .Candidate), want)
		if which == "success" {
			close_cut = s.first_closed
			if !testing.expect(t, close_cut > 1) do return
		}
		testing.expect_value(t, s.latch, want)
		testing.expect_value(t, s.currents, want_currents)
		testing.expect_value(t, node.open, want_open)
		testing.expect_value(t, node.creation, pin)
		if s.stop_at != 0 do testing.expect_value(t, s.samples, s.stop_at)
		if s.fault_at != 0 do testing.expect_value(t, s.fault_result, posix.result.OK)
		if which == "close error" do testing.expect_value(t, s.samples, s.fault_at)
		if which == "before close" do testing.expect_value(t, node.fd, fd)
		if which == "success" || which == "post custody" do testing.expect_value(t, o._tree.root, node.fd)
		if node.open {
			st: posix.stat_t
			testing.expect_value(t, posix.fstat(node.fd, &st), posix.result.OK)
			testing.expect_value(t, held_tree_identity(st), pin.identity)
		}
		source_copy_test_sentinel(t, &f)
		if engine_bad(want) {
			samples := s.samples
			testing.expect_value(t, source_copy_reopen_checked(&c, o, .Candidate), want)
			testing.expect_value(t, s.samples, samples)
		}
	}
}
