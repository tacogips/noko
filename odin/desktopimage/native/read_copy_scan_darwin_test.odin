#+test

#+build darwin
package imagenative

import "core:sys/posix"
import "core:testing"
import dd "../../desktopdelivery"

@(private = "file")
Copy_Scan_Test :: struct {
	fixture: ^Source_Copy_Test,
	boundary: Engine_Boundary,
	latch, veto, current_error: Engine_Outcome,
	high_water: u64,
	locals, polls, currents, stop_at, drift_at: int,
	poll_veto, drifted: bool,
	purpose: Source_Copy_Purpose,
}

@(private = "file")
copy_scan_test_local :: proc(data: rawptr, boundary: Engine_Boundary) -> (u64, Engine_Outcome) {
	s := (^Copy_Scan_Test)(data)
	s.locals += 1
	// Perturb errno at every sample. A scan must clear it before readdir
	// and classify the saved errno before calling progress again.
	posix.set_errno(.EIO)
	if boundary != s.boundary do return 0, engine_refuse(.Authority)
	if s.locals == s.stop_at do return 1, s.veto
	if s.locals == s.drift_at {
		s.drifted = posix.fchmod(s.fixture.root, {.IRUSR, .IWUSR, .IXUSR, .IRGRP}) == .OK
	}
	return 1, engine_ok()
}

@(private = "file")
copy_scan_test_poll :: proc(data: rawptr, b: Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome) {
	s := (^Copy_Scan_Test)(data)
	s.polls += 1
	if b != s.boundary || s.polls > 4 do return {}, 0, engine_refuse(.Authority)
	return b.grant, 1, s.veto if s.poll_veto else engine_ok()
}

@(private = "file")
copy_scan_test_current :: proc(data: rawptr, b: Engine_Boundary, purpose: Source_Copy_Purpose) -> Engine_Outcome {
	s := (^Copy_Scan_Test)(data)
	s.currents += 1
	s.purpose = purpose
	if b != s.boundary do return engine_refuse(.Authority)
	return s.current_error
}

@(private = "file")
copy_scan_test_begin :: proc(f: ^Source_Copy_Test, s: ^Copy_Scan_Test, c: ^Read_Checks) {
	s^ = {
		fixture = f, boundary = f.request.boundary, latch = engine_ok(), high_water = 1,
		current_error = engine_ok(),
	}
	s.boundary.grant.namespace = .Fixture
	s.boundary.grant.deadline = 1_000_000_000
	s.boundary.grant.nonce[0] = 1
	// lifetime: this fixture and the script stay at fixed addresses through
	// all synchronous progress and custody calls.
	f.owner._boundary = s.boundary
	f.owner._custody = {s, copy_scan_test_current}
	c^ = {
		data = s, boundary = s.boundary, local = copy_scan_test_local, poll = copy_scan_test_poll,
		high_water = &s.high_water, sampled = 1, failure = &s.latch,
	}
}

@(test)
read_copy_scan_check_parity_offsets_and_final_edges :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	opened := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	if !opened || !testing.expect_value(t, source_copy_test_create(&f), engine_ok()) do return
	o := &f.owner
	s: Copy_Scan_Test
	c: Read_Checks
	copy_scan_test_begin(&f, &s, &c)

	// A complete listing from a dup advances the original description. The
	// helper must still see all names and must not alter that position.
	for fd in ([?]posix.FD{f.root, o._nodes[.Candidate].fd}) {
		dup := posix.dup(fd)
		if !testing.expect(t, dup >= 0) do return
		stream := posix.fdopendir(dup)
		if !testing.expect(t, stream != nil) {
			testing.expect_value(t, posix.close(dup), posix.result.OK)
			return
		}
		defer testing.expect_value(t, posix.closedir(stream), posix.result.OK)
		for posix.readdir(stream) != nil {}
	}
	outer_position := posix.lseek(f.root, 0, .CUR)
	inner_position := posix.lseek(o._nodes[.Candidate].fd, 0, .CUR)
	if !testing.expect(t, outer_position >= 0 && inner_position >= 0) do return

	testing.expect_value(t, source_copy_check(o, .Forward), engine_ok())
	testing.expect_value(t, s.currents, 1)
	testing.expect_value(t, source_copy_check_checked(&c, o), engine_ok())
	testing.expect_value(t, s.currents, 2)
	testing.expect_value(t, s.purpose, Source_Copy_Purpose.Forward)
	testing.expect_value(t, s.latch, engine_ok())
	full_samples := s.locals
	testing.expect_value(t, posix.lseek(f.root, 0, .CUR), outer_position)
	testing.expect_value(t, posix.lseek(o._nodes[.Candidate].fd, 0, .CUR), inner_position)
	source_copy_test_sentinel(t, &f)

	copy_scan_test_begin(&f, &s, &c)
	testing.expect_value(t, source_copy_edges_checked(&c, o), engine_ok())
	final_edge_samples := s.locals
	testing.expect_value(t, c.units, u64(1 + 2*len(o._nodes)))
	copy_scan_test_begin(&f, &s, &c)
	// Change the private parent mode immediately before the first stat
	// of the final edge pass, after the metadata and listing passes.
	s.drift_at = full_samples - final_edge_samples + 1
	testing.expect_value(t, source_copy_check_checked(&c, o), engine_refuse(.Identity))
	testing.expect(t, s.drifted)
	testing.expect_value(t, s.locals, s.drift_at)
	testing.expect_value(t, posix.fchmod(f.root, posix.S_IRWXU), posix.result.OK)
}

@(test)
read_copy_scan_veto_at_each_check_cut_and_separate_containment :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	opened := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	if !opened || !testing.expect_value(t, source_copy_test_create(&f), engine_ok()) do return
	o := &f.owner
	s: Copy_Scan_Test
	c: Read_Checks
	copy_scan_test_begin(&f, &s, &c)
	if !testing.expect_value(t, source_copy_check_checked(&c, o), engine_ok()) do return
	cuts := s.locals
	vetoes := [?]Engine_Outcome{
		{.Refused, .Cancelled, .None}, {.Unknown, .Authority, .None}, {.Refused, .Timeout, .None},
	}
	for i in 1..=cuts {
		copy_scan_test_begin(&f, &s, &c)
		s.stop_at, s.veto = i, vetoes[(i-1)%len(vetoes)]
		testing.expect_value(t, source_copy_check_checked(&c, o), s.veto)
		testing.expect_value(t, s.latch, s.veto)
		testing.expect_value(t, s.locals, i)
		testing.expect_value(t, s.currents, 0 if i == 1 else 1)
		testing.expect_value(t, s.polls, 0)
		testing.expect_value(t, source_copy_list_checked(&c, o, .Candidate, true), s.veto)
		testing.expect_value(t, source_copy_edges_checked(&c, o), s.veto)
		testing.expect_value(t, s.locals, i)
		for slot in Source_Copy_Slot do testing.expect(t, o._nodes[slot].owned && o._nodes[slot].open)
	}
	// Legacy containment has its independent custody and can still remove
	// this unchanged owned subset after the passive forward latch stops.
	o._custody = {&f, source_copy_test_current}
	o._boundary = f.request.boundary
	testing.expect_value(t, source_copy_contain(o), engine_ok())
	testing.expect(t, f.containment_calls > 0)
	source_copy_test_missing(t, f.root, SOURCE_COPY_TEST_LEAF)
	source_copy_test_sentinel(t, &f)
}

@(test)
read_copy_scan_edge_and_metadata_error_order :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	opened := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	if !opened || !testing.expect_value(t, source_copy_test_create(&f), engine_ok()) do return
	o := &f.owner
	s: Copy_Scan_Test
	c: Read_Checks

	copy_scan_test_begin(&f, &s, &c)
	s.current_error = {.Unknown, .Authority, .IO}
	s.stop_at, s.veto = 2, engine_refuse(.Timeout)
	testing.expect_value(t, source_copy_check_checked(&c, o), s.current_error)
	testing.expect_value(t, s.locals, 1)
	testing.expect_value(t, s.currents, 1)

	copy_scan_test_begin(&f, &s, &c)
	c.boundary.grant.nonce[1] = 9
	testing.expect_value(t, source_copy_check_checked(&c, o), engine_refuse(.Authority))
	testing.expect_value(t, s.locals, 0)
	testing.expect_value(t, s.currents, 0)

	copy_scan_test_begin(&f, &s, &c)
	parent_stat := o._parent_stat
	o._parent_stat.st_ino += 1
	s.stop_at, s.veto = 2, engine_refuse(.Timeout)
	testing.expect_value(t, source_copy_edges(o), dd.Error.Identity)
	testing.expect_value(t, source_copy_edges_checked(&c, o), engine_refuse(.Identity))
	testing.expect_value(t, s.locals, 1)
	o._parent_stat = parent_stat

	copy_scan_test_begin(&f, &s, &c)
	s.stop_at, s.veto = 6, engine_refuse(.Timeout)
	leaf := o._candidate
	candidate := &o._nodes[.Candidate]
	identity := candidate.creation.identity
	o._candidate[0] = 'x'
	candidate.creation.identity.id.inode = 0
	// The missing named edge is classified before the paired identity
	// comparison, even when the held inode disagrees with the pin.
	testing.expect_value(t, source_copy_edges(o), dd.Error.Membership)
	testing.expect_value(t, source_copy_edges_checked(&c, o), engine_refuse(.Membership))
	testing.expect_value(t, s.locals, 5)
	o._candidate, candidate.creation.identity = leaf, identity

	copy_scan_test_begin(&f, &s, &c)
	s.stop_at, s.veto = 2, engine_refuse(.Timeout)
	o._parent = -1
	testing.expect_value(t, source_copy_list_checked(&c, o, .Candidate, true), source_copy_error(.IO))
	testing.expect_value(t, s.locals, 1)
	o._parent = f.root

	copy_scan_test_begin(&f, &s, &c)
	node := &o._nodes[.Plist]
	pin := node.creation
	node.creation.binding.run[0] = 0
	testing.expect_value(t, source_copy_edges(o), dd.Error.None)
	testing.expect_value(t, source_copy_check(o, .Forward), engine_refuse(.Pin))
	testing.expect_value(t, source_copy_check_checked(&c, o), engine_refuse(.Pin))
	pin_samples := s.locals
	copy_scan_test_begin(&f, &s, &c)
	s.stop_at, s.veto = pin_samples+1, engine_refuse(.Timeout)
	testing.expect_value(t, source_copy_check_checked(&c, o), engine_refuse(.Pin))
	testing.expect_value(t, s.locals, pin_samples)
	node.creation = pin
}

@(test)
read_copy_scan_membership_and_identity_matrix :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	opened := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	if !opened || !testing.expect_value(t, source_copy_test_create(&f), engine_ok()) do return
	o := &f.owner
	s: Copy_Scan_Test
	c: Read_Checks
	for variant in 0..<7 {
		copy_scan_test_begin(&f, &s, &c)
		candidate_name := o._candidate
		candidate := &o._nodes[.Candidate]
		candidate_id := candidate.creation.identity.id
		source := &o._nodes[.Source]
		source_id := source.creation.identity.id
		defer {
			o._candidate = candidate_name
			candidate.creation.identity.id, candidate.owned = candidate_id, true
			source.creation.identity.id = source_id
		}
		outer := variant < 5
		want := engine_refuse(.Identity)
		switch variant {
		case 0: want = engine_ok() // Unrelated sentinel is allowed.
		case 1: o._candidate[0] = 'C' // Folded alias to the issued spelling.
		case 2: o._candidate[0] = 's' // Different name, same inode.
		case 3: candidate.creation.identity.id.inode = 0
		case 4: candidate.owned = false // Occupied, even before issuance.
		case 5:
			source.creation.identity.id.inode = 0
			want = engine_refuse(.Membership)
		case 6:
			if !testing.expect_value(t, posix.mkdirat(candidate.fd, "untracked", posix.S_IRWXU), posix.result.OK) {
				return
			}
			want = engine_refuse(.Membership)
		}
		testing.expect_value(t, source_copy_list(o, .Candidate, outer), want)
		testing.expect_value(t, source_copy_list_checked(&c, o, .Candidate, outer), want)
		testing.expect_value(t, s.latch, want)
	}
	source_copy_test_sentinel(t, &f)
}

@(private = "file")
copy_scan_test_bad_fdopendir :: proc "c"(_: posix.FD) -> posix.DIR {
	posix.set_errno(.EIO)
	return nil
}

@(private = "file")
copy_scan_test_intr_fdopendir :: proc "c"(_: posix.FD) -> posix.DIR {
	posix.set_errno(.EINTR)
	return nil
}

@(private = "file")
copy_scan_test_bad_read :: proc "c"(_: posix.DIR) -> ^posix.dirent {
	posix.set_errno(.EIO)
	return nil
}

@(private = "file")
copy_scan_test_intr_read :: proc "c"(_: posix.DIR) -> ^posix.dirent {
	posix.set_errno(.EINTR)
	return nil
}

@(private = "file")
copy_scan_test_eof :: proc "c"(_: posix.DIR) -> ^posix.dirent {
	// Leave errno as set by the caller.
	return nil
}

@(private = "file")
copy_scan_test_malformed :: proc "c"(stream: posix.DIR) -> ^posix.dirent {
	entry := posix.readdir(stream)
	if entry != nil do entry.d_namelen = 0
	return entry
}

@(private = "file", thread_local)
copy_scan_duplicate_entry: posix.dirent

@(private = "file")
copy_scan_test_repeat :: proc "c"(_: posix.DIR) -> ^posix.dirent {
	return &copy_scan_duplicate_entry
}

@(private = "file")
copy_scan_test_bad_close :: proc "c"(fd: posix.FD) -> posix.result {
	_ = posix.close(fd)
	return .FAIL
}

@(private = "file")
copy_scan_test_bad_closedir :: proc "c"(stream: posix.DIR) -> posix.result {
	_ = posix.closedir(stream)
	return .FAIL
}

@(test)
read_copy_scan_stream_failures_keep_primary_and_cleanup :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	opened := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	if !opened || !testing.expect_value(t, source_copy_test_create(&f), engine_ok()) do return
	o := &f.owner
	s: Copy_Scan_Test
	c: Read_Checks
	for variant in 0..<8 {
		copy_scan_test_begin(&f, &s, &c)
		s.veto = {.Refused, .Timeout, .None}
		got, want: Engine_Outcome
		samples := 5
		switch variant {
		case 0:
			s.stop_at, samples = 4, 3 // fdopendir failed before its return sample.
			got = source_copy_test_scan(&c, o, .Candidate, true, copy_scan_test_bad_fdopendir,
				posix.readdir, copy_scan_test_bad_close, posix.closedir)
			want = {.Unknown, .IO, .IO}
		case 1:
			s.stop_at, samples = 2, 2 // Raw fd was acquired.
			got = source_copy_test_scan(&c, o, .Candidate, true, posix.fdopendir,
				posix.readdir, copy_scan_test_bad_close, posix.closedir)
			want = {.Unknown, .Timeout, .IO}
		case 2:
			s.stop_at, samples = 4, 4 // DIR owns the fd now.
			got = source_copy_test_scan(&c, o, .Candidate, true, posix.fdopendir,
				posix.readdir, posix.close, copy_scan_test_bad_closedir)
			want = {.Unknown, .Timeout, .IO}
		case 3:
			s.stop_at = 6
			got = source_copy_test_scan(&c, o, .Candidate, true, posix.fdopendir,
				copy_scan_test_bad_read, posix.close, copy_scan_test_bad_closedir)
			want = {.Unknown, .IO, .IO}
		case 4:
			s.stop_at = 6
			got = source_copy_test_scan(&c, o, .Candidate, true, posix.fdopendir,
				copy_scan_test_malformed, posix.close, copy_scan_test_bad_closedir)
			want = {.Unknown, .Membership, .IO}
		case 5:
			s.stop_at = 6
			got = source_copy_test_scan(&c, o, .Candidate, true, posix.fdopendir,
				copy_scan_test_eof, posix.close, copy_scan_test_bad_closedir)
			want = {.Unknown, .Membership, .IO} // Clean EOF with the issued name missing.
		case 6:
			s.stop_at, samples = 14, 13
			got = source_copy_test_scan(&c, o, .Candidate, true, posix.fdopendir,
				posix.readdir, posix.close, copy_scan_test_bad_closedir)
			want = {.Unknown, .IO, .IO} // Cleanup alone; no later forward sample.
		case 7:
			name_length :: len(SOURCE_COPY_TEST_LEAF)
			copy_scan_duplicate_entry = {
				d_namelen = name_length,
				d_reclen = size_of(posix.dirent),
				d_ino = o._nodes[.Candidate].stat.st_ino,
			}
			copy(copy_scan_duplicate_entry.d_name[:], SOURCE_COPY_TEST_LEAF)
			// The first row is valid. Repeating it fails before the
			// second row's return sample.
			samples = 7
			got = source_copy_test_scan(&c, o, .Candidate, true, posix.fdopendir,
				copy_scan_test_repeat, posix.close, posix.closedir)
			want = engine_refuse(.Identity)
		}
		testing.expect_value(t, got, want)
		testing.expect_value(t, s.latch, want)
		testing.expect_value(t, s.locals, samples)
		testing.expect_value(t, s.polls, 0)
	}
	// Both borrowed descriptors remain usable after all teardown paths.
	copy_scan_test_begin(&f, &s, &c)
	testing.expect_value(t, source_copy_check_checked(&c, o), engine_ok())
}

@(test)
read_copy_scan_retry_and_shared_unit_limits :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	opened := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	if !opened || !testing.expect_value(t, source_copy_test_create(&f), engine_ok()) do return
	o := &f.owner
	s: Copy_Scan_Test
	c: Read_Checks
	for convert in ([?]bool{true, false}) {
		copy_scan_test_begin(&f, &s, &c)
		s.poll_veto, s.veto = true, {.Unknown, .Authority, .None}
		got: Engine_Outcome
		if convert {
			got = source_copy_test_scan(&c, o, .Candidate, true, copy_scan_test_intr_fdopendir,
				posix.readdir, copy_scan_test_bad_close, posix.closedir)
		} else {
			got = source_copy_test_scan(&c, o, .Candidate, true, posix.fdopendir,
				copy_scan_test_intr_read, posix.close, copy_scan_test_bad_closedir)
		}
		testing.expect_value(t, got, Engine_Outcome{.Unknown, .Authority, .IO})
		testing.expect_value(t, s.latch, got)
		testing.expect_value(t, s.polls, 1)
		testing.expect_value(t, c.units, 17 if convert else 18)
		testing.expect_value(t, s.locals, 34 if convert else 36)
	}
	copy_scan_test_begin(&f, &s, &c)
	c.units = 4083
	testing.expect_value(t, source_copy_list_checked(&c, o, .Candidate, true), engine_ok())
	testing.expect_value(t, c.units, u64(4090))
	s.poll_veto, s.veto = true, engine_refuse(.Cancelled)
	// Open, convert and the four entries fit. The EOF attempt requires
	// the poll, using the same budget carried over from the first scan.
	testing.expect_value(t, source_copy_list_checked(&c, o, .Candidate, true), s.veto)
	testing.expect_value(t, c.units, u64(4096))
	testing.expect_value(t, s.polls, 1)
}
