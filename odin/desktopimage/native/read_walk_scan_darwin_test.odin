#+test

#+build darwin
package imagenative

import "core:sys/posix"
import "core:testing"

@(private = "file")
Walk_Scan_Fixture :: struct {
	base: Create_Test_Fixture,
	owner: Source_Copy_Owner,
	nodes: Source_Walk_Nodes,
}

@(private = "file")
walk_scan_open :: proc(t: ^testing.T, f: ^Walk_Scan_Fixture) -> bool {
	if !create_test_open(t, &f.base) do return false
	f.owner._parent = f.base.parent
	copy(f.owner._candidate[:], "candidate-fixture")
	for slot in Source_Copy_Slot {
		parent := source_walk_parent(&f.owner, &f.nodes, slot)
		leaf := source_copy_leaf(&f.owner, slot)
		fd: posix.FD
		if source_copy_kind(slot) == .Directory {
			if !testing.expect_value(t, posix.mkdirat(parent, leaf, transmute(posix.mode_t)u16(0o700)), .OK) do return false
			fd = posix.openat(parent, leaf, SOURCE_COPY_OPEN_DIR)
		} else {
			fd = posix.openat(parent, leaf, {.CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
		}
		if !testing.expect(t, fd >= 0) do return false
		node := &f.nodes[slot]
		node.fd, node.open = fd, true
	}
	// Capture the stamps after creating all children. Only the independent
	// route has descriptors, and only the copy table supplies inode pins.
	for slot in Source_Copy_Slot {
		node := &f.nodes[slot]
		if !testing.expect_value(t, posix.fstat(node.fd, &node.stat), .OK) do return false
		f.owner._nodes[slot].creation.identity = held_tree_identity(node.stat)
	}
	return testing.expect_value(t, posix.fstat(f.owner._parent, &f.owner._parent_stat), .OK)
}

@(private = "file")
walk_scan_close :: proc(t: ^testing.T, f: ^Walk_Scan_Fixture) {
	for i := len(f.nodes) - 1; i >= 0; i -= 1 {
		node := &f.nodes[Source_Copy_Slot(i)]
		if node.open do testing.expect_value(t, posix.close(node.fd), .OK)
	}
	create_test_close(t, &f.base)
}

@(test)
read_walk_scan_native_repeated_positions_and_edges :: proc(t: ^testing.T) {
	f: Walk_Scan_Fixture
	opened := walk_scan_open(t, &f)
	defer walk_scan_close(t, &f)
	if !opened do return

	fd := f.nodes[.Candidate].fd
	dup := posix.dup(fd)
	if !testing.expect(t, dup >= 0) do return
	stream := posix.fdopendir(dup)
	if !testing.expect(t, stream != nil) {
		testing.expect_value(t, posix.close(dup), .OK)
		return
	}
	for {
		posix.set_errno(.NONE)
		if posix.readdir(stream) != nil do continue
		testing.expect_value(t, posix.errno(), .NONE)
		break
	}
	if !testing.expect_value(t, posix.closedir(stream), .OK) do return
	position := posix.lseek(fd, 0, .CUR)
	if !testing.expect(t, position != -1) do return

	s: Create_Test_Script
	c: Read_Checks
	create_test_init(&f.base, &s, &c)
	for _ in 0..<2 {
		testing.expect_value(t, source_walk_edges_checked(&c, &f.owner, &f.nodes), engine_ok())
		for slot in Source_Copy_Slot {
			if source_copy_kind(slot) != .Directory do continue
			testing.expect_value(t, source_walk_list_checked(&c, &f.owner, &f.nodes, slot), engine_ok())
		}
		testing.expect_value(t, posix.lseek(fd, 0, .CUR), position)
	}
	testing.expect_value(t, s.latch, engine_ok())
	testing.expect_value(t, s.polls, 0)
	// Each edge pass attempts one root stat and two stats per node.
	// Each directory pass attempts open, fdopendir, dots, children and EOF.
	dirs := u64(0)
	for slot in Source_Copy_Slot {
		if source_copy_kind(slot) == .Directory do dirs += 1
	}
	testing.expect_value(t, c.units, 2 * (1 + 2*u64(len(f.nodes)) + dirs*5 + u64(len(f.nodes)-1)))
}

@(test)
read_walk_scan_native_veto_at_every_sample :: proc(t: ^testing.T) {
	f: Walk_Scan_Fixture
	opened := walk_scan_open(t, &f)
	defer walk_scan_close(t, &f)
	if !opened do return
	s: Create_Test_Script
	c: Read_Checks
	want := Engine_Outcome{.Unknown, .Authority, .None}
	testing.expect_value(t, source_walk_list_checked(nil, &f.owner, &f.nodes, .Candidate), engine_refuse(.Authority))
	testing.expect_value(t, source_walk_edges_checked(nil, &f.owner, &f.nodes), engine_refuse(.Authority))
	for edges in ([2]bool{false, true}) {
		create_test_init(&f.base, &s, &c)
		c.failure = nil
		if edges {
			testing.expect_value(t, source_walk_edges_checked(&c, &f.owner, &f.nodes), engine_refuse(.Authority))
		} else {
			testing.expect_value(t, source_walk_list_checked(&c, &f.owner, &f.nodes, .Candidate), engine_refuse(.Authority))
		}
		testing.expect_value(t, c.stopped, true)
		testing.expect_value(t, s.samples, 0)
	}
	for edges in ([2]bool{false, true}) {
		create_test_init(&f.base, &s, &c)
		if edges {
			if !testing.expect_value(t, source_walk_edges_checked(&c, &f.owner, &f.nodes), engine_ok()) do return
			testing.expect_value(t, s.samples, 2 + 4*len(f.nodes))
		} else {
			if !testing.expect_value(t, source_walk_list_checked(&c, &f.owner, &f.nodes, .Candidate), engine_ok()) do return
			testing.expect_value(t, s.samples, 12)
		}
		samples := s.samples
		for cut in 1..=samples {
			create_test_init(&f.base, &s, &c)
			s.stop_at = cut
			if edges {
				testing.expect_value(t, source_walk_edges_checked(&c, &f.owner, &f.nodes), want)
			} else {
				testing.expect_value(t, source_walk_list_checked(&c, &f.owner, &f.nodes, .Candidate), want)
			}
			// The next pass shares the stopped latch and cannot start.
			testing.expect_value(t, source_walk_edges_checked(&c, &f.owner, &f.nodes), want)
			testing.expect_value(t, source_walk_list_checked(&c, &f.owner, &f.nodes, .Candidate), want)
			testing.expect_value(t, s.latch, want)
			testing.expect_value(t, s.samples, cut)
			testing.expect_value(t, s.polls, 0)
		}
	}
}

@(test)
read_walk_scan_native_edge_refusal_order :: proc(t: ^testing.T) {
	f: Walk_Scan_Fixture
	opened := walk_scan_open(t, &f)
	defer walk_scan_close(t, &f)
	if !opened do return
	s: Create_Test_Script
	c: Read_Checks
	trial := f.nodes // Borrows the fixture fds. Only f.nodes closes them.
	cases := [?]struct {
		fd: posix.FD,
		stat: posix.stat_t,
		want: Engine_Outcome,
		samples: int,
	}{
		{-1, trial[.Candidate].stat, {.Failed, .IO, .None}, 3},
		{trial[.Candidate].fd, trial[.Source].stat, engine_refuse(.Identity), 5},
		{trial[.Source].fd, trial[.Source].stat, engine_refuse(.Identity), 5},
	}
	for item in cases {
		trial[.Candidate].fd, trial[.Candidate].stat = item.fd, item.stat
		create_test_init(&f.base, &s, &c)
		s.stop_at = item.samples + 1
		testing.expect_value(t, source_walk_edges_checked(&c, &f.owner, &trial), item.want)
		testing.expect_value(t, s.latch, item.want)
		testing.expect_value(t, s.samples, item.samples)
	}

	// A missing name wins over a stale held stamp, because the original
	// edge checks named stat before either comparison.
	candidate := f.nodes[.Candidate].fd
	if !testing.expect_value(t, posix.renameat(candidate, "SOURCE", candidate, "saved"), .OK) ||
	   !testing.expect_value(t, posix.fstat(candidate, &f.nodes[.Candidate].stat), .OK) {
		return
	}
	create_test_init(&f.base, &s, &c)
	s.stop_at = 10
	testing.expect_value(t, source_walk_edges_checked(&c, &f.owner, &f.nodes), engine_refuse(.Membership))
	testing.expect_value(t, s.samples, 9)

	f.owner._parent_stat.st_ino ~= 1
	create_test_init(&f.base, &s, &c)
	s.stop_at = 2
	testing.expect_value(t, source_walk_edges_checked(&c, &f.owner, &f.nodes), engine_refuse(.Identity))
	testing.expect_value(t, s.samples, 1)
}

@(test)
read_walk_scan_native_exact_membership_and_pins :: proc(t: ^testing.T) {
	f: Walk_Scan_Fixture
	opened := walk_scan_open(t, &f)
	defer walk_scan_close(t, &f)
	if !opened do return
	s: Create_Test_Script
	c: Read_Checks
	candidate := f.nodes[.Candidate].fd
	pin := &f.owner._nodes[.Source].creation.identity.id
	pin.inode ~= 1
	create_test_init(&f.base, &s, &c)
	testing.expect_value(t, source_walk_list_checked(&c, &f.owner, &f.nodes, .Candidate), engine_refuse(.Membership))
	testing.expect_value(t, source_walk_list_impl(&f.owner, &f.nodes, .Candidate, false, nil), engine_refuse(.Membership))
	pin.inode ~= 1

	if !testing.expect_value(t, posix.renameat(candidate, "SOURCE", candidate, "saved"), .OK) ||
	   !testing.expect_value(t, posix.renameat(candidate, "saved", candidate, "source"), .OK) {
		return
	}
	create_test_init(&f.base, &s, &c)
	testing.expect_value(t, source_walk_list_checked(&c, &f.owner, &f.nodes, .Candidate), engine_refuse(.Membership))

	// Rename outside the directory now being listed. Its clean EOF must
	// refuse the missing child before a later progress or publication check.
	if !testing.expect_value(t, posix.renameat(candidate, "source", f.base.parent, "saved"), .OK) do return
	create_test_init(&f.base, &s, &c)
	s.stop_at = 10
	testing.expect_value(t, source_walk_list_checked(&c, &f.owner, &f.nodes, .Candidate), engine_refuse(.Membership))
	testing.expect_value(t, s.samples, 9)
}

@(private = "file")
walk_scan_fdopendir_error :: proc "c"(_: posix.FD) -> posix.DIR {
	posix.set_errno(.EIO)
	return nil
}

@(private = "file")
walk_scan_fdopendir_interrupted :: proc "c"(_: posix.FD) -> posix.DIR {
	posix.set_errno(.EINTR)
	return nil
}

@(private = "file")
walk_scan_readdir_error :: proc "c"(_: posix.DIR) -> ^posix.dirent {
	posix.set_errno(.EIO)
	return nil
}

@(private = "file")
walk_scan_readdir_interrupted :: proc "c"(_: posix.DIR) -> ^posix.dirent {
	posix.set_errno(.EINTR)
	return nil
}

@(private = "file")
walk_scan_readdir_malformed :: proc "c"(dir: posix.DIR) -> ^posix.dirent {
	entry := posix.readdir(dir)
	if entry != nil do entry.d_reclen = 0
	return entry
}

@(private = "file")
walk_scan_close_error :: proc "c"(fd: posix.FD) -> posix.result {
	_ = posix.close(fd)
	return .FAIL
}

@(private = "file")
walk_scan_closedir_error :: proc "c"(dir: posix.DIR) -> posix.result {
	_ = posix.closedir(dir)
	return .FAIL
}

@(test)
read_walk_scan_native_errno_and_cleanup_precedence :: proc(t: ^testing.T) {
	f: Walk_Scan_Fixture
	opened := walk_scan_open(t, &f)
	defer walk_scan_close(t, &f)
	if !opened do return
	s: Create_Test_Script
	c: Read_Checks
	unknown_io := Engine_Outcome{.Unknown, .IO, .IO}
	unknown_stop := Engine_Outcome{.Unknown, .Authority, .IO}
	for flavor in 0..<7 {
		create_test_init(&f.base, &s, &c)
		got, want: Engine_Outcome
		samples: int
		switch flavor {
		case 0:
			samples, want = 3, unknown_io
			s.stop_at = samples + 1
			got = source_walk_list_scan(&f.owner, &f.nodes, .Candidate, true, &c,
				walk_scan_fdopendir_error, posix.readdir, posix.closedir, walk_scan_close_error)
		case 1:
			samples, want = 2, unknown_stop
			s.stop_at = samples
			got = source_walk_list_scan(&f.owner, &f.nodes, .Candidate, true, &c,
				posix.fdopendir, posix.readdir, posix.closedir, walk_scan_close_error)
		case 2:
			samples, want = 5, unknown_io
			s.stop_at = samples + 1
			got = source_walk_list_scan(&f.owner, &f.nodes, .Candidate, true, &c,
				posix.fdopendir, walk_scan_readdir_error, walk_scan_closedir_error, posix.close)
		case 3:
			samples, want = 5, {.Unknown, .Membership, .IO}
			s.stop_at = samples + 1
			got = source_walk_list_scan(&f.owner, &f.nodes, .Candidate, true, &c,
				posix.fdopendir, walk_scan_readdir_malformed, walk_scan_closedir_error, posix.close)
		case 4:
			samples, want = 4, unknown_stop
			s.stop_at = samples
			got = source_walk_list_scan(&f.owner, &f.nodes, .Candidate, true, &c,
				posix.fdopendir, posix.readdir, walk_scan_closedir_error, posix.close)
		case 5:
			samples, want = 11, unknown_io
			s.stop_at = samples + 1
			got = source_walk_list_scan(&f.owner, &f.nodes, .Candidate, true, &c,
				posix.fdopendir, posix.readdir, walk_scan_closedir_error, posix.close)
		case 6:
			samples, want = 1, {.Failed, .IO, .None}
			s.stop_at = samples + 1
			trial := f.nodes // Borrows descriptors and owns none.
			trial[.Candidate].fd = -1
			got = source_walk_list_checked(&c, &f.owner, &trial, .Candidate)
		}
		testing.expect_value(t, got, want)
		testing.expect_value(t, s.latch, want)
		testing.expect_value(t, s.samples, samples)
		testing.expect_value(t, source_walk_edges_checked(&c, &f.owner, &f.nodes), want)
		testing.expect_value(t, s.samples, samples)
	}
}

@(test)
read_walk_scan_native_interruption_poll_and_stop :: proc(t: ^testing.T) {
	f: Walk_Scan_Fixture
	opened := walk_scan_open(t, &f)
	defer walk_scan_close(t, &f)
	if !opened do return
	s: Create_Test_Script
	c: Read_Checks
	for opening in ([2]bool{false, true}) {
		create_test_init(&f.base, &s, &c)
		s.poll_denial = true
		got: Engine_Outcome
		if opening {
			got = source_walk_list_scan(&f.owner, &f.nodes, .Candidate, true, &c,
				walk_scan_fdopendir_interrupted, posix.readdir, posix.closedir, walk_scan_close_error)
		} else {
			got = source_walk_list_scan(&f.owner, &f.nodes, .Candidate, true, &c,
				posix.fdopendir, walk_scan_readdir_interrupted, walk_scan_closedir_error, posix.close)
		}
		testing.expect_value(t, got, Engine_Outcome{.Unknown, .Authority, .IO})
		testing.expect_value(t, s.polls, 1)
		testing.expect_value(t, c.units, u64(17 if opening else 18))
		testing.expect_value(t, s.samples, 34 if opening else 36)
		testing.expect_value(t, s.latch, got)
	}
}

@(private = "file")
walk_scan_readdir_duplicate :: proc "c"(dir: posix.DIR) -> ^posix.dirent {
	// The private fixture supplies SOURCE and sibling. Rewrite only
	// records large enough to hold the exact spelling and terminator.
	entry := posix.readdir(dir)
	if entry == nil || entry.d_namelen < len("SOURCE") do return entry
	st: posix.stat_t
	if posix.fstatat(posix.dirfd(dir), "SOURCE", &st, {.SYMLINK_NOFOLLOW}) != .OK do return nil
	copy(entry.d_name[:len("SOURCE")], "SOURCE")
	entry.d_namelen = len("SOURCE")
	entry.d_name[len("SOURCE")] = 0
	entry.d_ino = st.st_ino
	return entry
}

@(test)
read_walk_scan_native_duplicate_and_unit_cut :: proc(t: ^testing.T) {
	f: Walk_Scan_Fixture
	opened := walk_scan_open(t, &f)
	defer walk_scan_close(t, &f)
	if !opened do return
	candidate := f.nodes[.Candidate].fd
	if !testing.expect_value(t, posix.mkdirat(candidate, "sibling", transmute(posix.mode_t)u16(0o700)), .OK) do return
	s: Create_Test_Script
	c: Read_Checks
	create_test_init(&f.base, &s, &c)
	testing.expect_value(t, source_walk_list_checked(&c, &f.owner, &f.nodes, .Candidate), engine_refuse(.Membership))
	create_test_init(&f.base, &s, &c)
	testing.expect_value(t, source_walk_list_scan(&f.owner, &f.nodes, .Candidate, true, &c,
		posix.fdopendir, walk_scan_readdir_duplicate, posix.closedir, posix.close), engine_refuse(.Membership))

	// An exhausted inherited allowance must poll before attempting even
	// an open that would otherwise report IO.
	create_test_init(&f.base, &s, &c)
	s.poll_denial = true
	c.units = 4096
	trial := f.nodes // Borrows descriptors and owns none.
	trial[.Candidate].fd = -1
	want := Engine_Outcome{.Unknown, .Authority, .None}
	testing.expect_value(t, source_walk_list_checked(&c, &f.owner, &trial, .Candidate), want)
	testing.expect_value(t, s.samples, 1)
	testing.expect_value(t, s.polls, 1)
	testing.expect_value(t, s.latch, want)
}
