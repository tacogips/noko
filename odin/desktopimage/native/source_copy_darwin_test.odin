#+test

#+build darwin
package imagenative

import "base:runtime"
import "core:mem"
import "core:os"
import "core:sys/posix"
import "core:testing"
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"

@(private)
SOURCE_COPY_TEST_LEAF :: "candidate-ab000000000000000000000000000000"
@(private)
SOURCE_COPY_TEST_REVISION :: "0123456789abcdef0123456789abcdef01234567"

// Inert Darwin arm64 fixture. Each role has a different final payload word.
@(private)
SOURCE_COPY_TEST_MACH :: [27]u32le{
	0xfeedfacf, 0x0100000c, 0, 2, 3, 72, 0, 0,
	0x32, 24, 1, 0x000e0000, 0x000e0000, 0,
	0x0e, 32, 12, 0x7273752f, 0x62696c2f, 0x6c79642f, 0x64, 0,
	0x1d, 16, 104, 4, 1,
}

@(private)
Source_Copy_Test :: struct {
	path: [1024]u8,
	made: bool,
	root: posix.FD,
	source: local.Release_Source,
	request: Source_Copy_Request,
	stage: dd.Bundle,
	images: [dd.Role][27]u32le,
	plist: [132_000]u8,
	icon: [9]u8,
	owner: Source_Copy_Owner,
	stop: enum { None, Before_Create, After_Unpinned_Create, After_Unpinned_Source, Partial_Write },
	deny_containment: bool,
	seen_stop, containment_calls: int,
	sentinel: posix.stat_t,
}

@(private)
source_copy_test_current :: proc(data: rawptr, b: Engine_Boundary, purpose: Source_Copy_Purpose) -> Engine_Outcome {
	f := (^Source_Copy_Test)(data)
	if f == nil || b != f.request.boundary do return engine_refuse(.Authority)
	if purpose == .Containment {
		f.containment_calls += 1
		return engine_refuse(.Authority) if f.deny_containment else engine_ok()
	}
	stop := false
	switch f.stop {
	case .None:
	case .Before_Create: stop = true
	case .After_Unpinned_Create:
		s: posix.stat_t
		stop = !f.owner._nodes[.Candidate].owned &&
		       posix.fstatat(f.root, SOURCE_COPY_TEST_LEAF, &s, {.SYMLINK_NOFOLLOW}) == .OK
	case .After_Unpinned_Source:
		s: posix.stat_t
		candidate := &f.owner._nodes[.Candidate]
		stop = candidate.owned && !f.owner._nodes[.Source].owned &&
		       posix.fstatat(candidate.fd, "SOURCE", &s, {.SYMLINK_NOFOLLOW}) == .OK
	case .Partial_Write:
		n := f.owner._nodes[.Plist].stat.st_size
		stop = n > 0 && n < len(f.plist)
	}
	if stop {
		f.seen_stop += 1
		return engine_refuse(.Cancelled)
	}
	return engine_ok()
}

@(private)
source_copy_test_init :: proc(t: ^testing.T, f: ^Source_Copy_Test) -> bool {
	f.root = -1
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil, "Use the coordinator's private TMPDIR") do return false
	base := string(tmp)
	suffix :: "/Noko image copy.XXXXXXXX"
	if !testing.expect(t, len(base) + len(suffix) < len(f.path)) do return false
	copy(f.path[:], base)
	copy(f.path[len(base):], suffix)
	path := posix.mkdtemp(raw_data(f.path[:]))
	if !testing.expect(t, path != nil) do return false
	f.made = true
	f.root = posix.open(path, {.DIRECTORY, .NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if !testing.expect(t, f.root >= 0) do return false
	fd := posix.openat(f.root, "sentinel", {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if !testing.expect(t, fd >= 0) do return false
	sentinel := [3]u8{0x19, 0xac, 0xdd}
	wrote := posix.write(fd, raw_data(sentinel[:]), uint(len(sentinel)))
	closed := posix.close(fd)
	if !testing.expect_value(t, wrote, len(sentinel)) || !testing.expect_value(t, closed, posix.result.OK) do return false
	s: posix.stat_t
	if !testing.expect_value(t, posix.fstat(f.root, &s), posix.result.OK) ||
	   !testing.expect_value(t, posix.fstatat(f.root, "sentinel", &f.sentinel, {.SYMLINK_NOFOLLOW}), posix.result.OK) {
		return false
	}

	for &words, role in f.images {
		words = SOURCE_COPY_TEST_MACH
		words[len(words)-1] = u32le(int(role) + 1)
	}
	for &b, i in f.plist do b = u8(i % 251)
	f.icon = {'i', 'c', 'n', 's', 0, 0, 0, 9, 0xda}
	f.source = {
		build = {{0 = 0x11}, {0 = 0x22}}, bundle = {{0 = 0x33}, {0 = 0x44}},
		target = "darwin-arm64",
		files = {
			nil, f.plist[:], nil, mem.slice_to_bytes(f.images[.CLI][:]), mem.slice_to_bytes(f.images[.App][:]),
			mem.slice_to_bytes(f.images[.Storage][:]), nil, f.icon[:],
		},
	}
	copy(f.source.revision[:], SOURCE_COPY_TEST_REVISION)
	f.stage = {
		build_digest = f.source.build.digest, version = "1.2.3", build_number = 123, tree_digest = {0 = 0x55},
		members = {
			{name = "Contents", kind = .Directory, mode = 0o755},
			{name = "Contents/Info.plist", kind = .Plist, mode = 0o644},
			{name = "Contents/MacOS", kind = .Directory, mode = 0o755},
			{name = "Contents/MacOS/noko", kind = .Executable, role = .CLI, mode = 0o755},
			{name = "Contents/MacOS/noko-app", kind = .Executable, role = .App, mode = 0o755},
			{name = "Contents/MacOS/noko-storage", kind = .Executable, role = .Storage, mode = 0o755},
			{name = "Contents/Resources", kind = .Directory, mode = 0o755},
			{name = "Contents/Resources/NokoAppIcon.icns", kind = .Icon, mode = 0o644},
		},
	}
	for &member, i in f.stage.members {
		bytes := f.source.files[i]
		if bytes == nil do continue
		member.length, member.digest = u64(len(bytes)), dd.digest_bytes(bytes)
	}
	f.source.description = f.stage
	f.request = {
		boundary = {
			step = .Private_Copy,
			grant = {operation = .Produce, run = {0 = 0x45}, attempt = {0 = 0xab}, request = {0 = 0xc1},
				parent = {u64(u32(s.st_dev)), u64(s.st_ino)}},
		},
		build = f.source.build, bundle = f.source.bundle, stage = &f.stage,
		revision = SOURCE_COPY_TEST_REVISION, layout = {ticket = .Separate_File}, allocator = context.allocator,
	}
	return true
}

@(private)
source_copy_test_end :: proc(t: ^testing.T, f: ^Source_Copy_Test) {
	testing.expect_value(t, source_copy_close(&f.owner), engine_ok())
	if f.root >= 0 do testing.expect_value(t, posix.close(f.root), posix.result.OK)
	// This is only the test's mkdtemp root, including intentionally fenced
	// fixtures. Production containment never performs a recursive removal.
	if f.made do testing.expect_value(t, os.remove_all(string(cstring(raw_data(f.path[:])))), nil)
}

@(private)
source_copy_test_create :: proc(f: ^Source_Copy_Test) -> Engine_Outcome {
	// lifetime: test sources, allocator and lease data live in this fixture.
	return source_copy_create(&f.owner, f.root, f.request, &f.source, {f, source_copy_test_current})
}

@(private)
source_copy_test_sentinel :: proc(t: ^testing.T, f: ^Source_Copy_Test) {
	s: posix.stat_t
	testing.expect_value(t, posix.fstatat(f.root, "sentinel", &s, {.SYMLINK_NOFOLLOW}), posix.result.OK)
	testing.expect(t, held_tree_stable(s, f.sentinel))
}

@(private)
source_copy_test_missing :: proc(t: ^testing.T, parent: posix.FD, leaf: cstring) {
	s: posix.stat_t
	got := posix.fstatat(parent, leaf, &s, {.SYMLINK_NOFOLLOW})
	err := posix.errno()
	testing.expect_value(t, got, posix.result(-1))
	testing.expect_value(t, err, posix.Errno.ENOENT)
}

@(test)
source_copy_creates_fresh_unsigned_tree_and_full_file_pins :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	ok := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	if !ok do return
	f.request.layout = {.Attribute, "Contents/Info.plist", "org.noko.fixture-ticket"}
	if !testing.expect_value(t, source_copy_test_create(&f), engine_ok()) do return
	o := &f.owner
	testing.expect(t, o._ready)
	testing.expect_value(t, o._tree.root_id, o._nodes[.Candidate].creation.identity.id)
	testing.expect_value(t, o._tree.enclosing_pin, o._nodes[.Source].creation)
	testing.expect_value(t, o._tree.members[.Ticket], Held_Tree_Node_Pin{})
	testing.expect_value(t, o._tree.members[.Signature], Held_Tree_Node_Pin{})
	testing.expect_value(t, o._tree.members[.Seal], Held_Tree_Node_Pin{})
	testing.expect_value(t, o._tree.ticket, Held_Metadata_Ticket_Check{})

	paths := [?]cstring{
		SOURCE_COPY_TEST_LEAF,
		SOURCE_COPY_TEST_LEAF + "/SOURCE",
		SOURCE_COPY_TEST_LEAF + "/SOURCE/Noko.app",
		SOURCE_COPY_TEST_LEAF + "/SOURCE/Noko.app/Contents",
		SOURCE_COPY_TEST_LEAF + "/SOURCE/Noko.app/Contents/Info.plist",
		SOURCE_COPY_TEST_LEAF + "/SOURCE/Noko.app/Contents/MacOS",
		SOURCE_COPY_TEST_LEAF + "/SOURCE/Noko.app/Contents/MacOS/noko",
		SOURCE_COPY_TEST_LEAF + "/SOURCE/Noko.app/Contents/MacOS/noko-app",
		SOURCE_COPY_TEST_LEAF + "/SOURCE/Noko.app/Contents/MacOS/noko-storage",
		SOURCE_COPY_TEST_LEAF + "/SOURCE/Noko.app/Contents/Resources",
		SOURCE_COPY_TEST_LEAF + "/SOURCE/Noko.app/Contents/Resources/NokoAppIcon.icns",
	}
	modes := [?]u16{0o040700, 0o040700, 0o040755, 0o040755, 0o100644,
		0o040755, 0o100755, 0o100755, 0o100755, 0o040755, 0o100644}
	inodes: [len(paths)]u64
	buffer: [len(f.plist) + 1]u8
	for path, i in paths {
		fd := posix.openat(f.root, path, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
		if !testing.expect(t, fd >= 0) do return
		s: posix.stat_t
		stat := posix.fstat(fd, &s)
		got: int
		if modes[i] & 0o170000 == 0o100000 {
			for got < len(buffer) {
				n := posix.pread(fd, raw_data(buffer[got:]), uint(len(buffer) - got), posix.off_t(got))
				if n < 0 && posix.errno() == .EINTR do continue
				if n < 0 {
					got = -1
					break
				}
				if n == 0 do break
				got += n
			}
		}
		closed := posix.close(fd)
		if !testing.expect_value(t, stat, posix.result.OK) || !testing.expect_value(t, closed, posix.result.OK) do return
		inodes[i] = u64(s.st_ino)
		for prior in inodes[:i] do testing.expect(t, prior != inodes[i])
		testing.expect_value(t, transmute(u16)s.st_mode, modes[i])
		node := &o._nodes[Source_Copy_Slot(i)]
		testing.expect_value(t, node.creation.identity.id, dd.Root_ID{u64(u32(s.st_dev)), inodes[i]})
		testing.expect(t, posix.fcntl(node.fd, .GETFD) == posix.FD_CLOEXEC)
		if modes[i] & 0o170000 != 0o100000 do continue
		bytes := f.source.files[i - 3]
		if !testing.expect_value(t, got, len(bytes)) do return
		testing.expect(t, string(buffer[:got]) == string(bytes))
		first := &o._files[Source_Copy_Slot(i)]
		testing.expect(t, raw_data(first.bytes) != raw_data(bytes))
		testing.expect(t, string(first.bytes) == string(bytes))
		testing.expect_value(t, first.pin.content, Held_File_Content{u64(got), dd.digest_bytes(bytes)})
		testing.expect_value(t, first.pin.provenance, node.creation.stamp)
		testing.expect_value(t, first.pin.ticket_mode, .Forbidden if i == 4 else .No_Ticket)
		slot := Source_Copy_Slot(i)
		request := source_copy_file_request(o, slot)
		request.retain = false
		reread, err := observe_held_file(source_copy_parent_fd(o, slot), node.fd, request, context.allocator)
		testing.expect_value(t, err, Held_File_Error.None)
		testing.expect_value(t, reread.pin, first.pin)
		testing.expect_value(t, destroy_held_file(&reread), Held_File_Error.None)
	}
	contents := o._nodes[.Contents].fd
	source_copy_test_missing(t, contents, "_CodeSignature")
	source_copy_test_missing(t, contents, "CodeResources")
	testing.expect_value(t, source_copy_contain(o), engine_ok())
	source_copy_test_missing(t, f.root, SOURCE_COPY_TEST_LEAF)
	source_copy_test_sentinel(t, &f)
}

@(test)
source_copy_rejects_wrong_source_and_occupied_attempt :: proc(t: ^testing.T) {
	for variant in 0 ..< 5 {
		f: Source_Copy_Test
		ok := source_copy_test_init(t, &f)
		defer source_copy_test_end(t, &f)
		if !ok do return
		expected: dd.Error
		occupied: cstring
		switch variant {
		case 0:
			f.source.files[0] = f.icon[:0]
			expected = .Membership
		case 1:
			f.plist[0] ~= 1
			expected = .Stale
		case 2:
			f.stop = .Before_Create
			expected = .Cancelled
		case 3:
			occupied, expected = SOURCE_COPY_TEST_LEAF, .Identity
		case 4:
			occupied, expected = "Candidate-Ab000000000000000000000000000000", .Identity
		}
		original: posix.stat_t
		if occupied != nil {
			if !testing.expect_value(t, posix.mkdirat(f.root, occupied, posix.S_IRWXU), posix.result.OK) ||
			   !testing.expect_value(t, posix.fstatat(f.root, occupied, &original, {.SYMLINK_NOFOLLOW}), posix.result.OK) {
				return
			}
		}
		testing.expect_value(t, source_copy_test_create(&f), engine_refuse(expected))
		testing.expect_value(t, source_copy_contain(&f.owner), engine_ok())
		if occupied == nil {
			source_copy_test_missing(t, f.root, SOURCE_COPY_TEST_LEAF)
		} else {
			after: posix.stat_t
			testing.expect_value(t, posix.fstatat(f.root, occupied, &after, {.SYMLINK_NOFOLLOW}), posix.result.OK)
			testing.expect(t, held_tree_stable(original, after))
		}
		source_copy_test_sentinel(t, &f)
	}
}

@(test)
source_copy_refuses_truncated_mach_o_with_matching_content_pin :: proc(t: ^testing.T) {
	// The old fixture exposed 27 bytes. Also exercise a complete load-command
	// table with a signature range that extends one byte past EOF.
	for length in ([?]int{27, 107}) {
		f: Source_Copy_Test
		ok := source_copy_test_init(t, &f)
		defer source_copy_test_end(t, &f)
		if !ok do return
		cli_member :: 3
		image := f.source.files[cli_member]
		if !testing.expect_value(t, len(image), 108) do return
		truncated := image[:length]
		f.source.files[cli_member] = truncated
		f.stage.members[cli_member].length = u64(len(truncated))
		f.stage.members[cli_member].digest = dd.digest_bytes(truncated)
		f.source.description = f.stage

		original: posix.stat_t
		if !testing.expect_value(t, posix.fstat(f.root, &original), posix.result.OK) do return
		testing.expect_value(t, source_copy_test_create(&f), engine_refuse(.Image))
		for node in f.owner._nodes do testing.expect(t, !node.open && !node.owned)
		testing.expect_value(t, source_copy_contain(&f.owner), engine_ok())
		after: posix.stat_t
		testing.expect_value(t, posix.fstat(f.root, &after), posix.result.OK)
		testing.expect(t, held_tree_stable(original, after))
		source_copy_test_missing(t, f.root, SOURCE_COPY_TEST_LEAF)
		source_copy_test_sentinel(t, &f)
	}
}

@(private = "file")
Source_Copy_Test_Allocator :: struct {
	allocator: mem.Allocator,
	remaining, live: int,
}

@(private = "file")
source_copy_test_allocate :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc: runtime.Source_Code_Location,
) -> ([]u8, mem.Allocator_Error) {
	state := (^Source_Copy_Test_Allocator)(data)
	if state == nil do return nil, .Invalid_Argument
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		if state.remaining == 0 do return nil, .Out_Of_Memory
		state.remaining -= 1
	}
	bytes, err := state.allocator.procedure(state.allocator.data, mode, size, alignment, old, old_size, loc)
	if err == .None {
		if mode == .Alloc || mode == .Alloc_Non_Zeroed do state.live += 1
		if mode == .Free do state.live -= 1
	}
	return bytes, err
}

@(test)
source_copy_contains_when_each_retained_read_allocation_fails :: proc(t: ^testing.T) {
	for at in 0 ..< 5 {
		state := Source_Copy_Test_Allocator{allocator = context.allocator, remaining = at}
		f: Source_Copy_Test
		ok := source_copy_test_init(t, &f)
		defer source_copy_test_end(t, &f)
		if !ok do return
		f.request.allocator = {source_copy_test_allocate, &state}
		testing.expect_value(t, source_copy_test_create(&f), Engine_Outcome{.Failed, .Allocation, .None})
		testing.expect_value(t, state.live, at)
		testing.expect(t, !f.owner._ready)
		testing.expect_value(t, source_copy_contain(&f.owner), engine_ok())
		testing.expect_value(t, state.live, 0)
		source_copy_test_missing(t, f.root, SOURCE_COPY_TEST_LEAF)
		source_copy_test_sentinel(t, &f)
	}
}
