#+test

#+build darwin
package imagenative

import "core:sys/posix"
import "core:testing"
import dd "../../desktopdelivery"

@(private = "file")
read_tree_test_custody :: proc(data: rawptr, scope: Held_Metadata_Scope) -> dd.Error {
	return .None if scope == (^Held_Metadata_Scope)(data)^ else .Authority
}

@(private = "file")
read_tree_test_create :: proc(root, parent: posix.FD, scope: Held_Metadata_Scope) -> (posix.FD, Held_Metadata_Pin, Held_Metadata_Create_Failure) {
	s := scope
	// lifetime: capture borrows s only during this private fixture call.
	return held_metadata_capture_create(root, parent, s, {&s, read_tree_test_custody})
}

foreign import read_tree_test_libc "system:c"
foreign read_tree_test_libc {
	@(private = "file", link_name = "fsetxattr")
	read_tree_test_setxattr :: proc "c"(fd: i32, name: cstring, value: rawptr, size: uint, position: u32, flags: i32) -> i32 ---
}

@(test)
read_tree_native_parent_node_and_recheck_stop_matrix :: proc(t: ^testing.T) {
	f: Create_Test_Fixture
	opened := create_test_open(t, &f)
	defer create_test_close(t, &f)
	if !opened do return

	scope := f.scope
	scope.parent, scope.slot, scope.kind = scope.root, "enclosing", .Directory
	parent, parent_pin, created := read_tree_test_create(f.root, f.root, scope)
	defer if parent >= 0 do testing.expect_value(t, posix.close(parent), .OK)
	if !testing.expect_value(t, created, Held_Metadata_Create_Failure{}) || !testing.expect(t, parent >= 0) do return
	scope.parent, scope.slot = parent_pin.identity.id, "enclosing/Noko.app"
	app, app_pin, app_created := read_tree_test_create(f.root, parent, scope)
	defer if app >= 0 do testing.expect_value(t, posix.close(app), .OK)
	if !testing.expect_value(t, app_created, Held_Metadata_Create_Failure{}) || !testing.expect(t, app >= 0) do return

	if !testing.expect_value(t, posix.fchmod(app, transmute(posix.mode_t)u16(0o755)), .OK) ||
	   !testing.expect_value(t, posix.mkdirat(app, "Contents", transmute(posix.mode_t)u16(0o755)), .OK) {
		return
	}
	ticket_name :: "org.noko.fixture-ticket"
	ticket_bytes := "Synthetic ticket"
	if !testing.expect_value(t, read_tree_test_setxattr(i32(app), ticket_name, raw_data(ticket_bytes), uint(len(ticket_bytes)), 0, 0), 0) {
		return
	}
	value := Held_Metadata_Ticket_Value{u64(len(ticket_bytes)), held_tree_hash(transmute([]u8)ticket_bytes)}
	pins := Held_Tree_Pins{
		root = f.root, root_id = scope.root, enclosing = "enclosing",
		run = scope.run, attempt = scope.attempt, request = scope.request,
		enclosing_pin = parent_pin, ticket = {mode = .Pinned, value = value},
	}
	pins.members[.App] = {policy = .Creation_Pin, identity = app_pin.identity, creation = app_pin}
	// lifetime: baseline and each trial borrow the pins and open fixture fds.
	baseline := Held_Tree_Walk{
		parent = parent, pins = &pins, device = pins.root_id.device,
		mount = {run = pins.run, attempt = pins.attempt, request = pins.request},
		result = {parent_id = parent_pin.identity.id, app_id = app_pin.identity.id, _allocator = context.allocator},
		has_attribute = true, attribute_slot = .App, attribute_name = ticket_name,
	}
	s: Create_Test_Script
	c: Read_Checks
	ready := baseline
	create_test_init(&f, &s, &c)
	if !testing.expect_value(t, read_tree_begin(&c, &ready), Held_Tree_Failure{}) do return
	node, failure := read_tree_open_node(&c, parent, dd.BUNDLE_NAME, true, 0o755, app_pin.identity.id, ready.owner, 0)
	defer if node.open do testing.expect_value(t, posix.close(node.fd), .OK)
	if !testing.expect_value(t, failure, Held_Tree_Failure{}) || !testing.expect(t, node.open) do return
	node.row = {kind = .Directory, mode = 0o755}
	node.inodes, failure = read_tree_list(&c, &ready, node.fd, .App)
	if !testing.expect_value(t, failure, Held_Tree_Failure{}) do return
	ready.nodes[.App] = node
	testing.expect_value(t, read_tree_parent_edge(&c, &ready), Held_Tree_Failure{})
	testing.expect_value(t, read_tree_check_parent(&c, &ready), Held_Tree_Failure{})
	testing.expect_value(t, read_tree_node_edge(&c, &ready, .App), Held_Tree_Failure{})
	got, metadata := read_tree_check_metadata(&c, &ready, node.fd, app_pin.identity, scope,
		pins.members[.App], {mode = .Required, host = scope.slot, name = ticket_name}, pins.ticket)
	testing.expect_value(t, metadata, Held_Tree_Failure{})
	testing.expect_value(t, got, value)

	// Reuse stationary descriptor baselines. Each trial owns its walk state.
	for op in ([?]proc(^Read_Checks, ^Held_Tree_Walk) -> Held_Tree_Failure{read_tree_begin, read_tree_recheck}) {
		start := baseline if op == read_tree_begin else ready
		trial := start
		create_test_init(&f, &s, &c)
		if !testing.expect_value(t, op(&c, &trial), Held_Tree_Failure{}) do return
		testing.expect_value(t, s.latch, engine_ok())
		if op == read_tree_recheck {
			testing.expect_value(t, trial.attribute.digest, value.digest)
			testing.expect_value(t, trial.attribute.length, value.length)
		}
		samples := s.samples
		testing.expect(t, samples > 20)
		for cut in 1..=samples {
			trial = start
			create_test_init(&f, &s, &c)
			s.stop_at = cut
			testing.expect_value(t, op(&c, &trial), Held_Tree_Failure{primary = .Invalid})
			testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Authority, .None})
			testing.expect_value(t, op(&c, &trial), Held_Tree_Failure{primary = .Invalid})
			testing.expect_value(t, s.samples, cut)
		}
	}
	// A wrong inode and an invalid content pin are local refusals.
	create_test_init(&f, &s, &c)
	bad_id := ready.result.app_id
	bad_id.inode ~= 1
	bad, rejected := read_tree_open_node(&c, parent, dd.BUNDLE_NAME, true, 0o755, bad_id, ready.owner, 0)
	testing.expect(t, !bad.open)
	testing.expect_value(t, rejected, Held_Tree_Failure{primary = .Identity})
	testing.expect_value(t, s.samples, 1)
	pins.members[.App].content.length = 1
	create_test_init(&f, &s, &c)
	testing.expect_value(t, read_tree_check_node_metadata(&c, &ready, .App), Held_Tree_Failure{primary = .Pin})
	testing.expect_value(t, s.latch, engine_ok())
}

@(private = "file")
read_tree_test_bad_readdir :: proc "c"(_: posix.DIR) -> ^posix.dirent {
	posix.set_errno(.EIO)
	return nil
}

@(private = "file")
read_tree_test_intr_readdir :: proc "c"(_: posix.DIR) -> ^posix.dirent {
	posix.set_errno(.EINTR)
	return nil
}

@(private = "file")
read_tree_test_malformed :: proc "c"(stream: posix.DIR) -> ^posix.dirent {
	entry := posix.readdir(stream)
	if entry != nil do entry.d_reclen = 0
	return entry
}

@(private = "file")
read_tree_test_bad_closedir :: proc "c"(stream: posix.DIR) -> posix.result {
	_ = posix.closedir(stream)
	return .FAIL
}

@(test)
read_tree_native_listing_eof_positions_and_errors :: proc(t: ^testing.T) {
	f: Create_Test_Fixture
	opened := create_test_open(t, &f)
	defer create_test_close(t, &f)
	if !opened do return
	pins := Held_Tree_Pins{enclosing = "ancestor"}
	walk := Held_Tree_Walk{pins = &pins}
	st: posix.stat_t
	if !testing.expect_value(t, posix.fstat(f.ancestor, &st), .OK) do return
	// A real enumeration from a dup advances the borrowed directory position
	// before the two scans. Only our test stream owns the duplicate.
	dup := posix.dup(f.root)
	if !testing.expect(t, dup >= 0) do return
	stream := posix.fdopendir(dup)
	if !testing.expect(t, stream != nil) {
		testing.expect_value(t, posix.close(dup), .OK)
		return
	}
	for posix.readdir(stream) != nil {}
	if !testing.expect_value(t, posix.closedir(stream), .OK) do return
	position := posix.lseek(f.root, 0, .CUR)
	s: Create_Test_Script
	c: Read_Checks
	create_test_init(&f, &s, &c)
	for _ in 0..<2 {
		inodes, failure := read_tree_list(&c, &walk, f.root, .App, true, true)
		testing.expect_value(t, failure, Held_Tree_Failure{})
		testing.expect_value(t, inodes[.App], u64(st.st_ino))
		testing.expect_value(t, posix.lseek(f.root, 0, .CUR), position)
	}
	// open, fdopendir, dot, dot-dot, target, unrelated FIFO, EOF per scan.
	testing.expect_value(t, c.units, u64(14))
	create_test_init(&f, &s, &c)
	c.units = 4090
	s.poll_denial = true
	inodes, veto := read_tree_list(&c, &walk, f.root, .App, true, true)
	testing.expect_value(t, inodes, [Held_Tree_Slot]u64{})
	testing.expect_value(t, veto, Held_Tree_Failure{primary = .Invalid})
	testing.expect_value(t, s.polls, 1)
	testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Authority, .None})
	// Exact byte spelling, even on a case-insensitive filesystem.
	pins.enclosing = "ANCESTOR"
	create_test_init(&f, &s, &c)
	s.stop_at = 14
	_, missing := read_tree_list(&c, &walk, f.root, .App, true, true)
	testing.expect_value(t, missing, Held_Tree_Failure{primary = .Membership})
	testing.expect_value(t, s.samples, 13)
	testing.expect_value(t, s.latch, engine_ok())

	for fault in 0..<4 {
		walk.cleanup = .None
		create_test_init(&f, &s, &c)
		s.stop_at = 6
		err: dd.Error
		switch fault {
		case 0:
			_, err = held_tree_list_impl(&walk, f.root, .App, true, true, true, &c,
				read_tree_test_bad_readdir, read_tree_test_bad_closedir)
			testing.expect_value(t, read_tree_failure(&c, err, walk.cleanup), Held_Tree_Failure{.IO, .IO})
			testing.expect_value(t, s.latch, engine_ok())
		case 1:
			_, err = held_tree_list_impl(&walk, f.root, .App, true, true, true, &c,
				read_tree_test_malformed, posix.closedir)
			testing.expect_value(t, err, dd.Error.Membership)
		case 2:
			s.stop_at = 5
			_, err = held_tree_list_impl(&walk, f.root, .App, true, true, true, &c,
				posix.readdir, read_tree_test_bad_closedir)
			testing.expect_value(t, read_tree_failure(&c, err, walk.cleanup), Held_Tree_Failure{.Invalid, .IO})
			testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Authority, .IO})
		case 3:
			s.stop_at = 0
			s.poll_denial = true
			_, err = held_tree_list_impl(&walk, f.root, .App, true, true, true, &c,
				read_tree_test_intr_readdir, posix.closedir)
			testing.expect_value(t, err, dd.Error.Invalid)
			testing.expect_value(t, s.polls, 1)
			testing.expect_value(t, c.units, u64(18))
		}
		if fault != 3 do testing.expect_value(t, s.samples, 5)
	}
}

@(private = "file")
read_tree_test_zero_inode :: proc "c"(stream: posix.DIR) -> ^posix.dirent {
	entry := posix.readdir(stream)
	if entry != nil && entry.d_namelen == len("ancestor") && string(entry.d_name[:len("ancestor")]) == "ancestor" {
		entry.d_ino = 0
	}
	return entry
}

@(test)
read_tree_native_listing_inode_and_cleanup_only :: proc(t: ^testing.T) {
	f: Create_Test_Fixture
	opened := create_test_open(t, &f)
	defer create_test_close(t, &f)
	if !opened do return
	pins := Held_Tree_Pins{enclosing = "ancestor"}
	walk := Held_Tree_Walk{pins = &pins}
	s: Create_Test_Script
	c: Read_Checks
	create_test_init(&f, &s, &c)
	inodes, err := held_tree_list_impl(&walk, f.root, .App, true, true, true, &c,
		read_tree_test_zero_inode, posix.closedir)
	testing.expect_value(t, inodes, [Held_Tree_Slot]u64{})
	testing.expect_value(t, err, dd.Error.Membership)
	testing.expect_value(t, s.latch, engine_ok())

	create_test_init(&f, &s, &c)
	s.stop_at = 14
	inodes, err = held_tree_list_impl(&walk, f.root, .App, true, true, true, &c,
		posix.readdir, read_tree_test_bad_closedir)
	testing.expect_value(t, inodes, [Held_Tree_Slot]u64{})
	testing.expect_value(t, read_tree_failure(&c, err, walk.cleanup), Held_Tree_Failure{cleanup = .IO})
	testing.expect_value(t, s.samples, 13)
	testing.expect_value(t, s.latch, engine_ok())
}
