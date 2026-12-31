#+test

#+build darwin
package imagenative

import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import image ".."
import dd "../../desktopdelivery"

foreign import read_walk_fixture_libc "system:c"
foreign read_walk_fixture_libc {
	@(private = "file", link_name = "fsetxattr")
	read_walk_fixture_setxattr :: proc "c"(fd: i32, name: cstring, value: rawptr, size: uint, position: u32, flags: i32) -> i32 ---
}

@(private = "file")
WALK_TEST_TICKET :: "org.noko.fixture-ticket"
@(private = "file")
WALK_TEST_LARGE :: int(READ_FILE_BYTE_LIMIT) + 1024
@(private = "file")
WALK_TEST_MACH :: [27]u32le{
	0xfeedfacf, 0x0100000c, 0, 2, 3, 72, 0, 0,
	0x32, 24, 1, 0x000e0000, 0x000e0000, 0,
	0x0e, 32, 12, 0x7273752f, 0x62696c2f, 0x6c79642f, 0x64, 0,
	0x1d, 16, 104, 4, 1,
}

@(private = "file")
Walk_Test_Fault :: enum { None, Identity, Size, Digest, Forgery, Loader, Primary, Cleanup, Both, Veto_Cleanup }

@(private = "file")
Walk_Test_Fixture :: struct {
	path: [1024]u8,
	enclosing: posix.FD,
	pins: Held_Tree_Pins,
	stage: dd.Bundle,
	layout: image.Inventory_Layout,
	phase: Held_Tree_Phase,
	scratch: []u8,
}

@(private = "file")
read_walk_fixture_open_root :: proc(t: ^testing.T, f: ^Walk_Test_Fixture) -> bool {
	base := posix.getenv("TMPDIR")
	if !testing.expect(t, base != nil, "Use the coordinator's private TMPDIR") do return false
	prefix := string(base)
	suffix :: "/noko held walk.XXXXXXXX"
	if !testing.expect(t, len(prefix) + len(suffix) < len(f.path)) do return false
	copy(f.path[:], prefix)
	copy(f.path[len(prefix):], suffix)
	made := posix.mkdtemp(raw_data(f.path[:]))
	if !testing.expect(t, made != nil, "private walk root creation") {
		f.path[0] = 0
		return false
	}
	f.pins.root = posix.open(made, HELD_METADATA_OPEN_DIR)
	if !testing.expect(t, f.pins.root >= 0, "private walk root open") do return false
	st: posix.stat_t
	if !testing.expect_value(t, posix.fstat(f.pins.root, &st), .OK) do return false
	f.pins.root_id = held_metadata_identity(st).id
	// Exercise the outer listing's unrelated-entry path with a FIFO sibling.
	return testing.expect_value(t, posix.mkfifoat(f.pins.root, "z-fifo", transmute(posix.mode_t)u16(0o600)), .OK)
}

@(private = "file")
read_walk_fixture_make :: proc(
	t: ^testing.T, f: ^Walk_Test_Fixture, ticket: image.App_Ticket_Layout,
	phase := Held_Tree_Phase.Final, fault := Walk_Test_Fault.None, large := false,
) -> bool {
	f.enclosing, f.pins.root = -1, -1
	if !read_walk_fixture_open_root(t, f) do return false
	f.layout = {ticket = ticket}
	f.phase = phase
	f.pins.enclosing = "held"
	f.pins.run[0], f.pins.attempt[0], f.pins.request[0] = 1, 2, 3
	scope := Held_Metadata_Scope{
		run = f.pins.run, attempt = f.pins.attempt, request = f.pins.request,
		root = f.pins.root_id, parent = f.pins.root_id, slot = f.pins.enclosing, kind = .Directory,
	}
	parent, pin, failure := read_walk_fixture_create(f.pins.root, f.pins.root, scope)
	f.enclosing, f.pins.enclosing_pin = parent, pin
	if !testing.expectf(t, failure == {} && parent >= 0,
	                    "enclosing creation: primary=%v cleanup=%v entry_may_exist=%v",
	                    failure.primary, failure.cleanup, failure.entry_may_exist) {
		return false
	}
	if ticket == .Attribute {
		f.layout.attribute_path, f.layout.attribute_name = image.APP_SEAL_PATH, WALK_TEST_TICKET
		if phase == .Final do f.pins.ticket = {mode = .Measure}
	}

	scratch_size := WALK_TEST_LARGE if large else 256
	scratch, allocation := make([]u8, scratch_size, context.allocator)
	if !testing.expect_value(t, allocation, nil) do return false
	f.scratch = scratch
	fds: [Held_Tree_Slot]posix.FD
	for &fd in fds do fd = -1
	defer for fd in fds {
		if fd >= 0 do testing.expect_value(t, posix.close(fd), .OK)
	}

	for spec, slot in HELD_TREE_LAYOUT {
		if slot == .Ticket && (ticket != .Separate_File || phase != .Final) do continue
		fd_parent := parent if slot == .App else fds[spec.parent]
		scope.parent = pin.identity.id if slot == .App else f.pins.members[spec.parent].identity.id
		scope.kind = .Directory if spec.kind == .Directory else .File
		path, joined := strings.concatenate({f.pins.enclosing, "/", dd.BUNDLE_NAME,
		                                    "/" if spec.path != "" else "", spec.path}, context.allocator)
		if !testing.expectf(t, joined == nil, "scope allocation at %v: %v", slot, joined) do return false
		scope.slot = path
		fd, created, failed := read_walk_fixture_create(f.pins.root, fd_parent, scope)
		delete(path, context.allocator)
		fds[slot] = fd
		if !testing.expectf(t, failed == {} && fd >= 0,
		                    "member creation at %v: primary=%v cleanup=%v entry_may_exist=%v",
		                    slot, failed.primary, failed.cleanup, failed.entry_may_exist) {
			return false
		}
		node := &f.pins.members[slot]
		node^ = {policy = .Creation_Pin, identity = created.identity, creation = created}
		if spec.kind == .Directory do continue

		mach := WALK_TEST_MACH
		mach[26] = u32le(int(slot))
		if slot == .CLI && fault == .Loader do mach[17] = 0x72737521
		bytes := mem.slice_to_bytes(mach[:]) if spec.kind == .Executable else transmute([]u8)spec.path
		if !testing.expectf(t, read_walk_write(fd, bytes), "payload write at %v", slot) do return false
		node.content = {u64(len(bytes)), dd.digest_bytes(bytes)}
		if slot == .CLI && large {
			for &byte in f.scratch do byte = 0
			copy(f.scratch, bytes)
			if !testing.expect_value(t, posix.ftruncate(fd, posix.off_t(len(f.scratch))), .OK) do return false
			node.content = {u64(len(f.scratch)), dd.digest_bytes(f.scratch)}
		}
		if slot == .Plist && fault == .Forgery {
			copy(f.scratch, bytes)
			f.scratch[0] ~= 1
			node.content.digest = dd.digest_bytes(f.scratch[:len(bytes)])
		}

		mode := posix.fchmod(fd, transmute(posix.mode_t)spec.mode)
		if !testing.expectf(t, mode == .OK, "file mode at %v: %v", slot, mode) do return false
		if slot == .Seal && ticket == .Attribute && phase == .Final {
			content := "inert xattr ticket"
			set := read_walk_fixture_setxattr(i32(fd), WALK_TEST_TICKET, raw_data(content), uint(len(content)), 0, 0)
			if !testing.expect_value(t, set, 0) do return false
		}
	}

	// Exclusive creation requires every immediate parent to remain 0700.
	// Apply the walk's final modes after capturing all real creation pins.
	for spec, slot in HELD_TREE_LAYOUT {
		if spec.kind != .Directory do continue
		mode := posix.fchmod(fds[slot], transmute(posix.mode_t)spec.mode)
		if !testing.expectf(t, mode == .OK, "directory mode at %v: %v", slot, mode) do return false
	}

	slots := [?]Held_Tree_Slot{.Contents, .Plist, .MacOS, .CLI, .Main, .Storage, .Resources, .Icon}
	kinds := [?]dd.Member_Kind{.Directory, .Plist, .Directory, .Executable, .Executable, .Executable, .Directory, .Icon}
	for slot, i in slots {
		spec := held_tree_spec(slot)
		content := f.pins.members[slot].content
		f.stage.members[i] = {spec.path, kinds[i], spec.role, spec.mode, content.length, content.digest}
	}
	return true
}

@(private = "file")
read_walk_fixture_custody :: proc(data: rawptr, scope: Held_Metadata_Scope) -> dd.Error {
	return .None if scope == (^Held_Metadata_Scope)(data)^ else .Authority
}

@(private = "file")
read_walk_fixture_create :: proc(root, parent: posix.FD, scope: Held_Metadata_Scope) -> (posix.FD, Held_Metadata_Pin, Held_Metadata_Create_Failure) {
	expected := scope
	// lifetime: held_metadata_capture_create borrows this fixture scope synchronously.
	return held_metadata_capture_create(root, parent, scope, {&expected, read_walk_fixture_custody})
}

@(private = "file")
read_walk_write :: proc(fd: posix.FD, input: []u8) -> bool {
	bytes := input
	for len(bytes) > 0 {
		count := posix.write(fd, raw_data(bytes), uint(len(bytes)))
		if count < 0 && posix.errno() == .EINTR do continue
		if count <= 0 || count > len(bytes) do return false
		bytes = bytes[count:]
	}
	return true
}

@(private = "file")
read_walk_fixture_destroy :: proc(t: ^testing.T, f: ^Walk_Test_Fixture) {
	if f.enclosing >= 0 do testing.expect_value(t, posix.close(f.enclosing), .OK)
	if f.scratch != nil do testing.expect_value(t, delete(f.scratch, context.allocator), nil)
	if f.pins.root >= 0 do testing.expect_value(t, posix.close(f.pins.root), .OK)
	if f.path[0] != 0 do testing.expect_value(t, os.remove_all(string(cstring(raw_data(f.path[:])))), nil)
}

@(private = "file")
Walk_Test_Script :: struct {
	fixture: ^Walk_Test_Fixture,
	fault: Walk_Test_Fault,
	checks: ^Read_Checks,
	samples, stop_at, polls, calls: int,
	observed_at: [image.MAX_FINAL_MEMBERS]int,
	stop, latch: Engine_Outcome,
	clock: u64,
	backing: mem.Allocator,
	result_allocations, result_frees, fail_allocation: int,
	large_allocated_at, deny_clone_at, clone_poll: int,
	free_fault: bool,
}

@(private = "file")
read_walk_sample :: proc(data: rawptr, _: Engine_Boundary) -> (u64, Engine_Outcome) {
	s := (^Walk_Test_Script)(data)
	s.samples += 1
	if s.samples == s.stop_at do return 1, s.stop
	return 1, engine_ok()
}

@(private = "file")
read_walk_poll :: proc(data: rawptr, boundary: Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome) {
	s := (^Walk_Test_Script)(data)
	s.polls += 1
	if s.large_allocated_at != 0 && s.samples - s.large_allocated_at >= s.deny_clone_at {
		s.clone_poll = s.samples - s.large_allocated_at
		if s.deny_clone_at > 0 do return {}, 1, s.stop
	}
	return boundary.grant, 1, engine_ok()
}

@(private = "file")
read_walk_init :: proc(f: ^Walk_Test_Fixture, s: ^Walk_Test_Script, c: ^Read_Checks) {
	s^ = {fixture = f, checks = c, clock = 1, latch = engine_ok(),
	      stop = {.Unknown, .Authority, .None}, backing = context.allocator}
	boundary := Engine_Boundary{
		grant = {operation = .Produce, namespace = .Fixture, deadline = 1_000_000_000},
		step = .Source_Recheck,
	}
	boundary.grant.nonce[0] = 1
	// lifetime: both stationary records borrow each other for this synchronous walk.
	c^ = {data = s, boundary = boundary, local = read_walk_sample, poll = read_walk_poll,
	      high_water = &s.clock, failure = &s.latch, sampled = 1}
}

// Faults below exercise the prepared observer contract at its original call
// site. The positive reader opens its own descriptor and reuses one buffer.
@(private = "file")
read_walk_observer :: proc(data: rawptr, r: Held_Tree_File_Request) -> (Held_Tree_File_Observation, Held_Tree_Failure) {
	s := (^Walk_Test_Script)(data)
	s.observed_at[s.calls] = s.samples
	s.calls += 1
	if r.kind == .Plist {
		#partial switch s.fault {
		case .Primary: return {}, {primary = .Invalid}
		case .Cleanup: return {}, {cleanup = .IO}
		case .Both: return {}, {.Metadata, .IO}
		case .Veto_Cleanup:
			s.stop_at = s.samples + 1
			_ = read_tick(s.checks, 0)
			return {}, {.Invalid, .IO}
		case:
		}
	}

	bytes := s.fixture.scratch
	if r.content.length == 0 || r.content.length > u64(len(bytes)) do return {}, {primary = .Bounds}
	bytes = bytes[:int(r.content.length)]
	fd := posix.openat(r.parent, r.leaf, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 do return {}, {primary = .IO}
	st: posix.stat_t
	ok := posix.fstat(fd, &st) == .OK
	for at := 0; ok && at < len(bytes); {
		n := posix.pread(fd, raw_data(bytes[at:]), uint(min(16 * 1024, len(bytes) - at)), posix.off_t(at))
		if n < 0 && posix.errno() == .EINTR do continue
		ok = n > 0 && n <= min(16 * 1024, len(bytes) - at)
		if ok do at += n
	}
	closed := posix.close(fd)
	if !ok || closed != .OK do return {}, {.IO if !ok else .None, .IO if closed != .OK else .None}
	got := Held_Tree_File_Observation{held_tree_identity(st).id, u64(len(bytes)), dd.digest_bytes(bytes), bytes}
	if r.kind == .Plist {
		#partial switch s.fault {
		case .Identity: got.id.inode ~= 1
		case .Size: got.length += 1
		case .Digest: got.digest[0] ~= 1
		case .Forgery:
			bytes[0] ~= 1
			got.digest = dd.digest_bytes(bytes)
		}
	}
	return got, {}
}

// Only the output allocations have these sizes in this fixture. Forward the
// real frees so cleanup error injection leaves the test allocator balanced.
@(private = "file")
read_walk_allocator :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old: rawptr, old_size: int, loc := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	s := (^Walk_Test_Script)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if size == size_of(WALK_TEST_MACH) || size == WALK_TEST_LARGE || size == len(WALK_TEST_TICKET) {
			s.result_allocations += 1
			if s.result_allocations == s.fail_allocation do return nil, .Out_Of_Memory
			if size == WALK_TEST_LARGE do s.large_allocated_at = s.samples
		}
	case:
	}
	bytes, err := s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
	if err == nil && mode == .Free &&
	   (old_size == size_of(WALK_TEST_MACH) || old_size == WALK_TEST_LARGE || old_size == len(WALK_TEST_TICKET)) {
		s.result_frees += 1
		if s.free_fault do return nil, .Invalid_Argument
	}
	return bytes, err
}

@(private = "file")
read_walk_test_app :: proc(s: ^Walk_Test_Script) -> (Held_Tree, Held_Tree_Failure) {
	f := s.fixture
	// lifetime: the observer and allocator borrow s. Destroy any successful tree before reusing s.
	return read_tree_observe_app(s.checks, f.enclosing, f.pins.enclosing_pin.identity.id,
		f.pins.members[.App].identity.id, &f.stage, f.layout, f.phase, &f.pins,
		{s, read_walk_observer}, {read_walk_allocator, s})
}

@(private = "file")
read_walk_expect_empty :: proc(t: ^testing.T, got: ^Held_Tree, actual, expected: Held_Tree_Failure) {
	testing.expect_value(t, actual, expected)
	testing.expect(t, got.phase == .Invalid && got.count == 0 && got.final == {} && got.final_digest == {} &&
	                  got.mount_pins == {} && got._allocator.procedure == nil)
	for bytes in got.executables do testing.expect(t, bytes == nil)
	held_tree_destroy(got)
}

@(test)
read_walk_app_legacy_parity_and_callback_expiry :: proc(t: ^testing.T) {
	variants := [?]struct {ticket: image.App_Ticket_Layout, phase: Held_Tree_Phase}{
		{.Separate_File, .Final}, {.Attribute, .Final}, {.Separate_File, .Pre_Ticket}, {.Attribute, .Pre_Ticket},
	}
	for variant in variants {
		f: Walk_Test_Fixture
		ready := read_walk_fixture_make(t, &f, variant.ticket, variant.phase)
		defer read_walk_fixture_destroy(t, &f)
		if !ready do return

		s: Walk_Test_Script
		c: Read_Checks
		read_walk_init(&f, &s, &c)
		legacy, legacy_failure := observe_held_app_tree(f.enclosing, f.pins.enclosing_pin.identity.id,
			f.pins.members[.App].identity.id, &f.stage, f.layout, f.phase, &f.pins,
			{&s, read_walk_observer}, context.allocator)
		defer held_tree_destroy(&legacy)
		if !testing.expectf(t, legacy_failure == {}, "legacy walk at %v/%v: %v",
		                    variant.ticket, variant.phase, legacy_failure) {
			return
		}
		calls := s.calls
		read_walk_init(&f, &s, &c)
		name: [len(WALK_TEST_TICKET)]u8
		if f.layout.ticket == .Attribute {
			copy(name[:], f.layout.attribute_name)
			f.layout.attribute_name = string(name[:])
		}
		got, failure := read_walk_test_app(&s)
		defer held_tree_destroy(&got)
		if !testing.expectf(t, failure == {}, "checked walk at %v/%v: %v",
		                    variant.ticket, variant.phase, failure) {
			return
		}
		testing.expect(t, got.phase == variant.phase && got.count == legacy.count && got.members == legacy.members &&
		                  got.final_digest == legacy.final_digest && got.final == legacy.final && got.mount_pins == {})
		testing.expect(t, s.calls == calls && s.samples > 0 && s.latch == engine_ok())
		for &byte in f.scratch do byte = 0
		name[0] = 'z'
		testing.expect_value(t, got.final.attribute.name, legacy.final.attribute.name)
		for bytes, role in got.executables {
			testing.expect(t, len(bytes) == size_of(WALK_TEST_MACH) && slice.equal(bytes, legacy.executables[role]))
		}
	}
}

@(test)
read_walk_app_refuses_mismatched_containing_pins :: proc(t: ^testing.T) {
	f: Walk_Test_Fixture
	ready := read_walk_fixture_make(t, &f, .Separate_File)
	defer read_walk_fixture_destroy(t, &f)
	if !ready do return

	saved := f.pins
	s: Walk_Test_Script
	c: Read_Checks
	Pin_Fault :: enum { Enclosing_Slot, Member_Parent, Member_Creation_Identity }
	for fault in ([?]Pin_Fault{
		.Enclosing_Slot, .Member_Parent, .Member_Creation_Identity,
	}) {
		f.pins = saved
		switch fault {
		case .Enclosing_Slot:
			f.pins.enclosing_pin.binding.slot = saved.members[.App].creation.binding.slot
		case .Member_Parent:
			f.pins.members[.Contents].creation.binding.parent = saved.enclosing_pin.identity.id
		case .Member_Creation_Identity:
			f.pins.members[.Contents].creation.identity = saved.members[.App].creation.identity
		}

		read_walk_init(&f, &s, &c)
		got, failure := read_walk_test_app(&s)
		testing.expectf(t, failure.primary == .Pin, "containing pin %v: %v", fault, failure)
		read_walk_expect_empty(t, &got, failure, {primary = .Pin})
		if !testing.expect(t, s.samples > 0 && s.calls == 0 && s.result_allocations == 0 &&
		                     !c.stopped && s.latch == engine_ok()) {
			return
		}

		last := s.samples
		read_walk_init(&f, &s, &c)
		s.stop_at = last + 1
		got, failure = read_walk_test_app(&s)
		read_walk_expect_empty(t, &got, failure, {primary = .Pin})
		testing.expect(t, s.samples == last && s.calls == 0 && !c.stopped && s.latch == engine_ok())
	}
}

@(test)
read_walk_app_progress_stop_matrix :: proc(t: ^testing.T) {
	f: Walk_Test_Fixture
	ready := read_walk_fixture_make(t, &f, .Separate_File)
	defer read_walk_fixture_destroy(t, &f)
	if !ready do return
	s: Walk_Test_Script
	c: Read_Checks
	read_walk_init(&f, &s, &c)
	baseline, failure := read_walk_test_app(&s)
	held_tree_destroy(&baseline)
	if !testing.expect(t, failure == {} && s.calls == 7 && s.samples > s.observed_at[6] + 10) do return

	cuts := [?]struct {at, calls: int, outcome: Engine_Outcome}{
		{1, 0, engine_refuse(.Cancelled)},
		{s.observed_at[0] - 1, 0, engine_refuse(.Timeout)},
		{s.observed_at[0], 0, {.Unknown, .Authority, .None}},
		{s.observed_at[0] + 1, 1, {.Unknown, .Authority, .None}},
		{s.observed_at[0] + 3, 1, engine_refuse(.Cancelled)},
		{s.observed_at[6], 6, engine_refuse(.Timeout)},
		{s.samples - 1, 7, {.Unknown, .Authority, .None}},
		{s.samples, 7, engine_refuse(.Cancelled)},
	}
	for cut in cuts {
		read_walk_init(&f, &s, &c)
		s.stop_at, s.stop = cut.at, cut.outcome
		got, why := read_walk_test_app(&s)
		read_walk_expect_empty(t, &got, why, {primary = .Invalid})
		testing.expect(t, c.stopped && s.latch == cut.outcome && s.calls == cut.calls && s.samples == cut.at)
		testing.expect_value(t, s.result_frees, s.result_allocations)

		got, why = read_walk_test_app(&s)
		read_walk_expect_empty(t, &got, why, {primary = .Invalid})
		testing.expect(t, s.calls == cut.calls && s.samples == cut.at && s.latch == cut.outcome)
	}
}

@(test)
read_walk_app_preserves_primary_and_cleanup_order :: proc(t: ^testing.T) {
	rows := [?]struct {fault: Walk_Test_Fault, failure: Held_Tree_Failure}{
		{.Identity, {primary = .Identity}}, {.Size, {primary = .Bounds}}, {.Digest, {primary = .Pin}},
		{.Forgery, {primary = .Pin}}, {.Primary, {primary = .Invalid}}, {.Cleanup, {cleanup = .IO}},
		{.Both, {.Metadata, .IO}}, {.Veto_Cleanup, {.Invalid, .IO}},
	}
	for row in rows {
		f: Walk_Test_Fixture
		ready := read_walk_fixture_make(t, &f, .Attribute, fault = row.fault)
		defer read_walk_fixture_destroy(t, &f)
		if !ready do return
		s: Walk_Test_Script
		c: Read_Checks
		read_walk_init(&f, &s, &c)
		s.fault = row.fault
		got, failure := read_walk_test_app(&s)
		read_walk_expect_empty(t, &got, failure, row.failure)
		testing.expect_value(t, s.calls, 1)
		if row.fault == .Veto_Cleanup {
			testing.expect(t, c.stopped && s.samples == s.observed_at[0] + 1)
			testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Authority, .IO})
		} else {
			testing.expect(t, !c.stopped && s.latch == engine_ok())
			if row.fault == .Primary || row.fault == .Cleanup || row.fault == .Both {
				testing.expect_value(t, s.samples, s.observed_at[0])
			}
		}
	}
	loader: Walk_Test_Fixture
	ready := read_walk_fixture_make(t, &loader, .Separate_File, fault = .Loader)
	defer read_walk_fixture_destroy(t, &loader)
	if !ready do return
	s: Walk_Test_Script
	c: Read_Checks
	read_walk_init(&loader, &s, &c)
	got, failure := read_walk_test_app(&s)
	read_walk_expect_empty(t, &got, failure, {primary = .Image})
	testing.expect(t, s.calls == 3 && s.result_allocations == 0 && !c.stopped)
}

@(test)
read_walk_app_stage_and_owned_allocation_failures :: proc(t: ^testing.T) {
	f: Walk_Test_Fixture
	ready := read_walk_fixture_make(t, &f, .Attribute)
	defer read_walk_fixture_destroy(t, &f)
	if !ready do return
	s: Walk_Test_Script
	c: Read_Checks
	for at in 1..=4 {
		read_walk_init(&f, &s, &c)
		s.fail_allocation = at
		got, failure := read_walk_test_app(&s)
		read_walk_expect_empty(t, &got, failure, {primary = .Allocation})
		testing.expect(t, !c.stopped && s.latch == engine_ok() && s.result_allocations == at && s.result_frees == at - 1)
	}
	f.stage.members[1].digest[0] ~= 1
	read_walk_init(&f, &s, &c)
	got, failure := read_walk_test_app(&s)
	read_walk_expect_empty(t, &got, failure, {primary = .Pin})
	samples_at_failure := s.samples
	read_walk_init(&f, &s, &c)
	s.free_fault, s.stop_at = true, samples_at_failure + 1
	got, failure = read_walk_test_app(&s)
	read_walk_expect_empty(t, &got, failure, {.Pin, .IO})
	testing.expect_value(t, s.samples, samples_at_failure)
	testing.expect(t, s.calls == 6 && s.result_allocations == 3 && s.result_frees == 3 &&
	                  !c.stopped && s.latch == engine_ok())
}

@(test)
read_walk_app_large_clone_veto_releases_exact_size :: proc(t: ^testing.T) {
	f: Walk_Test_Fixture
	ready := read_walk_fixture_make(t, &f, .Separate_File, large = true)
	defer read_walk_fixture_destroy(t, &f)
	if !ready do return
	s: Walk_Test_Script
	c: Read_Checks
	read_walk_init(&f, &s, &c)
	got, failure := read_walk_test_app(&s)
	ok := testing.expect(t, failure == {} && len(got.executables[.CLI]) == WALK_TEST_LARGE &&
	                       dd.digest_bytes(got.executables[.CLI]) == f.pins.members[.CLI].content.digest)
	held_tree_destroy(&got)
	if !ok do return

	read_walk_init(&f, &s, &c)
	// After allocation, the clone samples once on return and twice per 1 MiB.
	// Other polls may occur earlier on the digest and fd comparison passes.
	s.deny_clone_at, s.free_fault = 33, true
	got, failure = read_walk_test_app(&s)
	read_walk_expect_empty(t, &got, failure, {.Invalid, .IO})
	testing.expect(t, s.clone_poll == 33 && s.calls == 3 && s.result_allocations == 1 &&
	                  s.result_frees == 1 && c.stopped)
	testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Authority, .IO})
}

@(test)
read_walk_mount_and_app_argument_refusal_order :: proc(t: ^testing.T) {
	f: Walk_Test_Fixture
	ready := read_walk_fixture_make(t, &f, .Separate_File)
	defer read_walk_fixture_destroy(t, &f)
	if !ready do return
	s: Walk_Test_Script
	c: Read_Checks
	read_walk_init(&f, &s, &c)
	got, failure := read_tree_observe_app(nil, -1, {}, {}, nil, {}, .Invalid, nil, {}, {})
	read_walk_expect_empty(t, &got, failure, {primary = .Pin})
	got, failure = read_tree_observe_app(nil, -1, {}, {}, nil, {}, .Invalid, &f.pins, {}, {})
	read_walk_expect_empty(t, &got, failure, {primary = .Invalid})
	got, failure = read_tree_observe_app(nil, f.enclosing, f.pins.enclosing_pin.identity.id,
		f.pins.members[.App].identity.id, &f.stage, {}, .Final, &f.pins, {&s, read_walk_observer}, context.allocator)
	read_walk_expect_empty(t, &got, failure, {primary = .Unsupported})

	request := Held_Tree_Mount_Request{f.pins.run, f.pins.attempt, f.pins.request, nil}
	frozen := dd.Digest{0 = 1}
	got, failure = read_tree_observe_mount(&c, -1, {}, {}, nil, {}, {}, request, {}, {})
	read_walk_expect_empty(t, &got, failure, {primary = .Pin})
	stale := Held_Tree_Mount_Pins{}
	request.prior = &stale
	got, failure = read_tree_observe_mount(&c, -1, {}, {}, nil, {}, frozen, request, {}, {})
	read_walk_expect_empty(t, &got, failure, {primary = .Pin})
	testing.expect(t, s.samples == 0 && s.calls == 0 && s.latch == engine_ok())

	parent, app := f.pins.enclosing_pin.identity.id, f.pins.members[.App].identity.id
	stale.run, stale.attempt, stale.request, stale.frozen_digest = request.run, request.attempt, request.request, frozen
	got, failure = read_tree_observe_mount(&c, f.enclosing, parent, app, &f.stage,
		f.layout, frozen, request, {&s, read_walk_observer}, context.allocator)
	read_walk_expect_empty(t, &got, failure, {primary = .Identity})
	testing.expect(t, s.samples > 0 && s.calls == 0 && s.latch == engine_ok())

	request.prior = nil
	read_walk_init(&f, &s, &c)
	got, failure = read_tree_observe_mount(&c, f.enclosing, parent, app, &f.stage,
		f.layout, frozen, request, {&s, read_walk_observer}, context.allocator)
	read_walk_expect_empty(t, &got, failure, {primary = .Metadata})
	testing.expect(t, s.samples > 0 && s.calls == 0 && s.latch == engine_ok())
}
