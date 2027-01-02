#+test

#+build darwin
package imagenative

import "core:mem"
import "core:slice"
import "core:sys/posix"
import "core:testing"
import dd "../../desktopdelivery"

@(private = "file")
Walk_Measure_Test :: struct {
	boundary: Engine_Boundary,
	latch, veto, current_error: Engine_Outcome,
	high_water: u64,
	samples, currents, polls, stop_at, current_fail_at, poll_fail_at: int,
	backing: mem.Allocator,
	allocations, releases, allocation_fail_at, release_fail_at, stop_after_allocation: int,
	last_allocation_sample: int,
	live: [5]rawptr,
	released: [5]int,
}

@(private = "file")
walk_measure_test_local :: proc(data: rawptr, boundary: Engine_Boundary) -> (u64, Engine_Outcome) {
	s := (^Walk_Measure_Test)(data)
	s.samples += 1
	if boundary != s.boundary do return 0, engine_refuse(.Authority)
	if s.samples == s.stop_at ||
	   (s.stop_after_allocation != 0 && s.allocations >= s.stop_after_allocation) {
		return 0, s.veto
	}
	return 1, engine_ok()
}

@(private = "file")
walk_measure_test_poll :: proc(data: rawptr, b: Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome) {
	s := (^Walk_Measure_Test)(data)
	s.polls += 1
	if b != s.boundary do return {}, 0, engine_refuse(.Authority)
	if s.polls == s.poll_fail_at do return {}, 0, s.veto
	return b.grant, 1, engine_ok()
}

@(private = "file")
walk_measure_test_current :: proc(data: rawptr, b: Engine_Boundary, purpose: Source_Copy_Purpose) -> Engine_Outcome {
	s := (^Walk_Measure_Test)(data)
	s.currents += 1
	if b != s.boundary || purpose != .Forward do return engine_refuse(.Authority)
	if s.currents == s.current_fail_at do return s.current_error
	return engine_ok()
}

@(private = "file")
walk_measure_test_allocate :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old: rawptr, old_size: int, loc := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	s := (^Walk_Measure_Test)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		s.allocations += 1
		s.last_allocation_sample = s.samples
		if s.allocations == s.allocation_fail_at || s.allocations > len(s.live) do return nil, .Out_Of_Memory
		bytes, err := s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
		if err == .None do s.live[s.allocations - 1] = raw_data(bytes)
		return bytes, err
	case .Free:
		for ptr, i in s.live {
			if old != ptr do continue
			bytes, err := s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
			if err != .None do return bytes, err
			s.live[i] = nil
			s.released[s.releases] = i + 1
			s.releases += 1
			// Report a failure after freeing the real storage so the test
			// can assert the outcome without leaking or retrying a release.
			if s.releases == s.release_fail_at do return nil, .Invalid_Argument
			return bytes, .None
		}
		return nil, .Invalid_Argument
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
}

@(private = "file")
walk_measure_test_begin :: proc(o: ^Source_Walk_Owner, s: ^Walk_Measure_Test, c: ^Read_Checks) {
	s^ = {
		boundary = o._copy._boundary, latch = engine_ok(), high_water = 1,
		veto = {.Unknown, .Authority, .None}, backing = context.allocator,
	}
	// lifetime: the fixture and the script stay at fixed addresses while
	// these synthetic callbacks and any observations use them.
	o._copy._custody = {s, walk_measure_test_current}
	o._read._allocator = {walk_measure_test_allocate, s}
	c^ = {
		data = s, boundary = s.boundary, local = walk_measure_test_local, poll = walk_measure_test_poll,
		high_water = &s.high_water, sampled = 1, failure = &s.latch,
	}
}

@(private = "file")
walk_measure_test_create :: proc(t: ^testing.T, f: ^Source_Copy_Test, o: ^Source_Walk_Owner) -> bool {
	f.request.boundary.grant.namespace = .Fixture
	f.request.boundary.grant.nonce[0] = 1
	f.request.boundary.grant.deadline = 1_000_000_000
	// Use the real private-copy writer with the existing synthetic fixture.
	// Only the copy subobject is initialized. No walk owner is activated.
	if out := source_copy_create(&o._copy, f.root, f.request, &f.source, {f, source_copy_test_current});
	   !testing.expect_value(t, out, engine_ok()) {
		return false
	}
	o._second, o._read._stage = &f.source, f.stage
	return true
}

@(test)
read_walk_measure_native_independent_copy :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	o: Source_Walk_Owner
	opened := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	defer testing.expect_value(t, source_copy_close(&o._copy), engine_ok())
	if !opened do return
	// The copy fixture treats the icon as opaque. Make its retained bytes
	// cross an old 1 MiB current boundary as well as checked sub-blocks.
	icon, err := make([]u8, SOURCE_COPY_COMPARE_CHUNK + 9, context.allocator)
	if !testing.expect_value(t, err, mem.Allocator_Error.None) do return
	defer delete(icon, context.allocator)
	copy(icon, f.icon[:])
	icon[len(icon)-1] = 7
	icon_index := int(Source_Copy_Slot.Icon) - int(Source_Copy_Slot.App) - 1
	f.source.files[icon_index] = icon
	f.stage.members[icon_index].length = u64(len(icon))
	f.stage.members[icon_index].digest = dd.digest_bytes(icon)
	f.source.description = f.stage
	if !walk_measure_test_create(t, &f, &o) do return
	s: Walk_Measure_Test
	c: Read_Checks
	walk_measure_test_begin(&o, &s, &c)

	nodes, opened_nodes := source_walk_open_nodes_checked(&c, &o._copy)
	defer testing.expect_value(t, source_walk_release_nodes(&nodes), dd.Error.None)
	if !testing.expect_value(t, opened_nodes, engine_ok()) do return
	testing.expect_value(t, s.currents, len(nodes) + 1)
	units := c.units
	for node, slot in nodes {
		pin := &o._copy._nodes[slot]
		testing.expect(t, node.open && node.fd != pin.fd && held_tree_stable(node.stat, pin.stat))
	}
	// Stat the independently held roots instead of deriving the expected
	// result from the creation pins or the walker's cached stats.
	roots: [Source_Copy_Slot]dd.Root_ID
	for slot in ([?]Source_Copy_Slot{.Candidate, .Source, .App}) {
		stat: posix.stat_t
		if !testing.expect_value(t, posix.fstat(nodes[slot].fd, &stat), .OK) do return
		roots[slot] = {u64(u32(stat.st_dev)), u64(stat.st_ino)}
	}
	candidate_root, source_root, app_root := roots[.Candidate], roots[.Source], roots[.App]
	named_app: posix.stat_t
	if !testing.expect_value(t, posix.fstatat(nodes[.Source].fd, dd.BUNDLE_NAME, &named_app, {.SYMLINK_NOFOLLOW}), .OK) {
		return
	}
	testing.expect_value(t, app_root, dd.Root_ID{u64(u32(named_app.st_dev)), u64(named_app.st_ino)})
	testing.expect_value(t, candidate_root, o._copy._tree.root_id)
	testing.expect_value(t, source_root, o._copy._tree.enclosing_pin.identity.id)
	testing.expect(t, candidate_root != source_root)
	testing.expect_value(t, source_walk_recheck_checked(&c, &o._copy, &nodes), engine_ok())
	testing.expect_value(t, s.currents, len(nodes) + 2)
	testing.expect(t, c.units > units)

	result, files, out := source_walk_measure_checked(&c, &o, &nodes)
	defer testing.expect_value(t, source_walk_release_files(&files), dd.Error.None)
	if !testing.expect_value(t, out, engine_ok()) do return
	// The stage-copy root is the app later passed to signing.
	testing.expect_value(t, result.root, app_root)
	testing.expect(t, result.root != source_root && result.root != candidate_root)
	testing.expect(t, result.members == f.stage.members)
	// Two rechecks per file, six original 1 MiB currents, then the
	// final complete recheck.
	testing.expect_value(t, s.currents, len(nodes) + 2 + 5*2 + 6 + 1)
	testing.expect_value(t, s.allocations, 5)
	testing.expect_value(t, s.releases, 0)
	for bytes, index in result.files {
		slot := Source_Copy_Slot(index + int(Source_Copy_Slot.App) + 1)
		testing.expect(t, slice.equal(bytes, f.source.files[index]) && raw_data(bytes) == raw_data(files[slot].bytes))
		if bytes != nil {
			testing.expect(t, raw_data(bytes) != raw_data(f.source.files[index]) &&
			                  raw_data(bytes) != raw_data(o._copy._files[slot].bytes) &&
			                  files[slot].pin == o._copy._files[slot].pin)
		}
		testing.expect(t, o._files[slot].bytes == nil)
	}
	testing.expect(t, !o._active && !o._walked && o._failure == {})
	testing.expect_value(t, s.latch, engine_ok())
	testing.expect_value(t, source_walk_release_files(&files), dd.Error.None)
	testing.expect(t, s.releases == 5 && s.released == [5]int{5, 4, 3, 2, 1} && s.live == {})
	source_copy_test_sentinel(t, &f)
}

@(test)
read_walk_measure_native_open_stop_and_error_order :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	o: Source_Walk_Owner
	opened := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	defer testing.expect_value(t, source_copy_close(&o._copy), engine_ok())
	if !opened || !walk_measure_test_create(t, &f, &o) do return
	s: Walk_Measure_Test
	c: Read_Checks
	// The sixth sample follows the first successful openat, before fstat.
	// Also stop inside a later reopen and inside the required final recheck.
	for cut in ([?]int{1, 6, 14, 8*len(o._copy._nodes) + 3}) {
		walk_measure_test_begin(&o, &s, &c)
		s.stop_at = cut
		next := posix.dup(f.root)
		if !testing.expect(t, next >= 0) || !testing.expect_value(t, posix.close(next), .OK) do return
		nodes, out := source_walk_open_nodes_checked(&c, &o._copy)
		defer testing.expect_value(t, source_walk_release_nodes(&nodes), dd.Error.None)
		testing.expect_value(t, out, s.veto)
		for node in nodes do testing.expect(t, !node.open)
		stat: posix.stat_t
		rc := posix.fstat(next, &stat)
		saved := posix.errno()
		testing.expect(t, rc != .OK && saved == .EBADF)
		testing.expect_value(t, source_walk_recheck_checked(&c, &o._copy, &nodes), s.veto)
		testing.expect_value(t, s.samples, cut)
	}

	// A failed mandatory current beats the bad capture. With clean current,
	// the invalid identity beats the next sample and no open is attempted.
	pin := &o._copy._nodes[.Candidate].creation.identity.id
	saved_id := pin^
	defer pin^ = saved_id
	pin^ = f.request.boundary.grant.parent
	for fail_current in ([?]bool{true, false}) {
		walk_measure_test_begin(&o, &s, &c)
		s.current_error = {.Failed, .IO, .None}
		s.current_fail_at = 1 if fail_current else 0
		s.stop_at = 2 if fail_current else 3
		nodes, out := source_walk_open_nodes_checked(&c, &o._copy)
		defer testing.expect_value(t, source_walk_release_nodes(&nodes), dd.Error.None)
		testing.expect_value(t, out, s.current_error if fail_current else engine_refuse(.Identity))
		testing.expect_value(t, s.samples, s.stop_at - 1)
		testing.expect_value(t, s.currents, 1)
	}
}

@(test)
read_walk_measure_native_recheck_binding_and_edges :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	o: Source_Walk_Owner
	opened := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	defer testing.expect_value(t, source_copy_close(&o._copy), engine_ok())
	if !opened || !walk_measure_test_create(t, &f, &o) do return
	s: Walk_Measure_Test
	c: Read_Checks
	walk_measure_test_begin(&o, &s, &c)
	nodes, out := source_walk_open_nodes_checked(&c, &o._copy)
	defer testing.expect_value(t, source_walk_release_nodes(&nodes), dd.Error.None)
	if !testing.expect_value(t, out, engine_ok()) do return

	walk_measure_test_begin(&o, &s, &c)
	c.boundary.grant.nonce[0] ~= 2
	testing.expect_value(t, source_walk_recheck_checked(&c, &o._copy, &nodes), engine_refuse(.Authority))
	testing.expect(t, s.currents == 0 && s.samples == 0)
	walk_measure_test_begin(&o, &s, &c)
	// Supply an invalid borrowed descriptor. The real stat failure must
	// win over the next scripted stop, before any named or listing pass.
	fd := nodes[.Candidate].fd
	nodes[.Candidate].fd = -1
	s.stop_at = 6
	testing.expect_value(t, source_walk_recheck_checked(&c, &o._copy, &nodes), Engine_Outcome{.Failed, .IO, .None})
	nodes[.Candidate].fd = fd
	testing.expect(t, s.currents == 1 && s.samples == 5)

	walk_measure_test_begin(&o, &s, &c)
	// Leave the stamps and the named route intact and spoil only the
	// captured metadata binding. The independent re-observation must
	// compare against the captured pin even when all edges agree.
	pin := &o._copy._nodes[.Candidate].creation
	binding := pin.binding
	pin.binding = {}
	defer pin.binding = binding
	testing.expect_value(t, source_walk_recheck_checked(&c, &o._copy, &nodes), engine_refuse(.Pin))
	testing.expect_value(t, s.currents, 1)
}

@(test)
read_walk_measure_native_failure_and_release_matrix :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	o: Source_Walk_Owner
	opened := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	defer testing.expect_value(t, source_copy_close(&o._copy), engine_ok())
	if !opened || !walk_measure_test_create(t, &f, &o) do return
	s: Walk_Measure_Test
	c: Read_Checks
	walk_measure_test_begin(&o, &s, &c)
	nodes, out := source_walk_open_nodes_checked(&c, &o._copy)
	defer testing.expect_value(t, source_walk_release_nodes(&nodes), dd.Error.None)
	if !testing.expect_value(t, out, engine_ok()) do return

	for item in ([?]struct {
		allocation_fail_at, stop_after_allocation, release_fail_at: int,
		want: Engine_Outcome,
	}{
		{1, 0, 0, {.Failed, .Allocation, .None}},
		{2, 0, 0, {.Failed, .Allocation, .None}},
		{3, 0, 2, {.Unknown, .Allocation, .IO}},
		{4, 0, 0, {.Failed, .Allocation, .None}},
		{5, 0, 0, {.Failed, .Allocation, .None}},
		{0, 2, 0, {.Unknown, .Authority, .None}},
		{0, 2, 1, {.Unknown, .Authority, .IO}},
		{0, 2, 2, {.Unknown, .Authority, .IO}},
	}) {
		walk_measure_test_begin(&o, &s, &c)
		s.allocation_fail_at, s.stop_after_allocation, s.release_fail_at =
			item.allocation_fail_at, item.stop_after_allocation, item.release_fail_at
		result, files, failed := source_walk_measure_checked(&c, &o, &nodes)
		defer testing.expect_value(t, source_walk_release_files(&files), dd.Error.None)
		testing.expect(t, result.root == {} && result.members == {})
		for bytes in result.files do testing.expect(t, bytes == nil)
		for file in files do testing.expect(t, file.bytes == nil)
		testing.expect_value(t, failed, item.want)
		testing.expect_value(t, s.latch, item.want)
		allocated := item.stop_after_allocation if item.allocation_fail_at == 0 else item.allocation_fail_at - 1
		testing.expect_value(t, s.releases, allocated)
		for i in 0..<allocated do testing.expect_value(t, s.released[i], allocated - i)
		testing.expect(t, s.live == {})
		want_samples := s.last_allocation_sample + 1 if item.stop_after_allocation != 0 else s.last_allocation_sample
		testing.expect_value(t, s.samples, want_samples)
		testing.expect_value(t, source_walk_recheck_checked(&c, &o._copy, &nodes), failed)
		testing.expect_value(t, s.samples, want_samples)
	}

	// Refuse at the final current after every observation and comparison.
	// The stopped path must release all five buffers and publish no result.
	walk_measure_test_begin(&o, &s, &c)
	s.current_fail_at = 5*3 + 1
	s.current_error = engine_refuse(.Timeout)
	result, files, failed := source_walk_measure_checked(&c, &o, &nodes)
	defer testing.expect_value(t, source_walk_release_files(&files), dd.Error.None)
	testing.expect_value(t, failed, s.current_error)
	testing.expect(t, result.root == {} && s.currents == s.current_fail_at && s.live == {})
	testing.expect(t, s.allocations == 5 && s.releases == 5 && s.released == [5]int{5, 4, 3, 2, 1})
}

@(test)
read_walk_measure_native_full_pin_and_exact_original :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	o: Source_Walk_Owner
	opened := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	defer testing.expect_value(t, source_copy_close(&o._copy), engine_ok())
	if !opened || !walk_measure_test_create(t, &f, &o) do return
	s: Walk_Measure_Test
	c: Read_Checks
	walk_measure_test_begin(&o, &s, &c)
	nodes, out := source_walk_open_nodes_checked(&c, &o._copy)
	defer testing.expect_value(t, source_walk_release_nodes(&nodes), dd.Error.None)
	if !testing.expect_value(t, out, engine_ok()) do return

	pl := &o._copy._files[.Plist].pin
	icon_index := int(Source_Copy_Slot.Icon) - int(Source_Copy_Slot.App) - 1
	for item in ([?]struct {
		fault: enum { Missing_Pin, Pinned_Digest, Original_Bytes, Expected_Row },
		want: dd.Error,
		allocations, currents: int,
	}{
		{.Missing_Pin, .Pin, 0, 1},
		{.Pinned_Digest, .Stale, 1, 1},
		{.Original_Bytes, .Stale, 1, 3},
		{.Expected_Row, .Stale, 5, 15},
	}) {
		walk_measure_test_begin(&o, &s, &c)
		original_pin, original_tail, expected_icon := pl^, f.plist[len(f.plist)-1], o._read._stage.members[icon_index]
		switch item.fault {
		case .Missing_Pin: pl.id = {}
		case .Pinned_Digest: pl.content.digest[0] ~= 1
		case .Original_Bytes: f.plist[len(f.plist)-1] ~= 1
		case .Expected_Row: o._read._stage.members[icon_index].digest[0] ~= 1
		}
		result, files, failed := source_walk_measure_checked(&c, &o, &nodes)
		defer testing.expect_value(t, source_walk_release_files(&files), dd.Error.None)
		pl^, f.plist[len(f.plist)-1], o._read._stage.members[icon_index] = original_pin, original_tail, expected_icon
		testing.expect_value(t, failed, engine_refuse(item.want))
		testing.expect_value(t, s.currents, item.currents)
		testing.expect(t, result.root == {} && s.allocations == item.allocations && s.releases == item.allocations)
	}
}

@(test)
read_walk_measure_compare_keeps_original_currents_and_forced_byte_cut :: proc(t: ^testing.T) {
	// The exact compare visits two operands. Its first forced poll is at
	// 8 MiB per operand even with constant time and a clean unit budget.
	size :: int(READ_FILE_BYTE_LIMIT) / 2 + 1
	a, a_err := make([]u8, size, context.allocator)
	if !testing.expect_value(t, a_err, mem.Allocator_Error.None) do return
	defer delete(a, context.allocator)
	b, b_err := make([]u8, size, context.allocator)
	if !testing.expect_value(t, b_err, mem.Allocator_Error.None) do return
	defer delete(b, context.allocator)
	o: Source_Walk_Owner
	o._copy._boundary = {grant = {operation = .Produce, namespace = .Fixture, nonce = {0 = 1}, deadline = 100}, step = .Private_Copy}
	s: Walk_Measure_Test
	c: Read_Checks
	walk_measure_test_begin(&o, &s, &c)
	b[size-1] = 1
	s.poll_fail_at = 1
	s.veto = engine_refuse(.Timeout)
	testing.expect_value(t, source_walk_compare(&o._copy, a, b, true, &c), s.veto)
	testing.expect(t, s.currents == 8 && s.polls == 1 && s.latch == s.veto)
	walk_measure_test_begin(&o, &s, &c)
	testing.expect_value(t, source_walk_compare(&o._copy, a, b, true, &c), engine_refuse(.Stale))
	testing.expect(t, s.currents == 9 && s.polls == 1)
	b[size-1] = 0
	walk_measure_test_begin(&o, &s, &c)
	testing.expect_value(t, source_walk_compare(&o._copy, a, b, true, &c), engine_ok())
	testing.expect(t, s.currents == 9 && s.polls == 1)
}
