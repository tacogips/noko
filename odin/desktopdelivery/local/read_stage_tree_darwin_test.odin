#+test

#+build darwin
package deliverylocal

import "base:runtime"
import "core:compress/deflate"
import "core:hash"
import "core:mem"
import "core:os"
import "core:slice"
import "core:sys/posix"
import "core:testing"
import dd ".."

// Inert bytes with a Darwin arm64 header, macOS build version, the one dyld
// path and a bounded signature range. Tests never execute these bytes.
@(private = "file")
STAGE_TREE_IMAGE :: [27]u32le{
	0xfeedfacf, 0x0100000c, 0, 2, 3, 72, 0, 0,
	0x32, 24, 1, 0x000e0000, 0x000e0000, 0,
	0x0e, 32, 12, 0x7273752f, 0x62696c2f, 0x6c79642f, 0x64, 0,
	0x1d, 16, 104, 4,
	1,
}

@(private = "file")
stage_tree_test_be32 :: proc(bytes: []u8, word: u32) {
	for i in 0..<4 do bytes[i] = u8(word >> uint(24 - i*8))
}

@(private = "file")
stage_tree_test_png_chunk :: proc(out: []u8, name: string, payload: []u8) -> int {
	stage_tree_test_be32(out, u32(len(payload)))
	copy(out[4:8], name)
	copy(out[8:], payload)
	end := 8 + len(payload)
	stage_tree_test_be32(out[end:], hash.crc32(out[4:end]))
	return end + 4
}

@(private = "file")
stage_tree_test_icon :: proc(out: []u8) -> []u8 {
	tags := [?]string{"icp4", "icp5", "ic07", "ic08", "ic09", "ic10", "ic11", "ic12", "ic13", "ic14"}
	sizes := [?]u32{16, 32, 128, 256, 512, 1024, 32, 64, 256, 512}
	at := 8
	for tag, i in tags {
		side := sizes[i]
		rows, allocated := make([]u8, int(side*(side+1)))
		if allocated != nil do return nil
		defer delete(rows)
		compressed: [dynamic]u8
		defer delete(compressed)
		if deflate.compress_zlib(&compressed, rows) != nil || len(out)-at < 65+len(compressed) do return nil
		start := at
		copy(out[at:], tag)
		copy(out[at+8:], "\x89PNG\r\n\x1a\n")
		at += 16
		header: [13]u8
		stage_tree_test_be32(header[:], side)
		stage_tree_test_be32(header[4:], side)
		header[8] = 8
		at += stage_tree_test_png_chunk(out[at:], "IHDR", header[:])
		at += stage_tree_test_png_chunk(out[at:], "IDAT", compressed[:])
		at += stage_tree_test_png_chunk(out[at:], "IEND", nil)
		stage_tree_test_be32(out[start+4:], u32(at-start))
	}
	copy(out, "icns")
	stage_tree_test_be32(out[4:], u32(at))
	return out[:at]
}

@(private = "file")
Stage_Tree_Defect :: enum { Clean, Record, Plist, Image, Icon, Evidence, Absent_Evidence }

@(private = "file")
Stage_Tree_Fixture :: struct {
	path: string,
	workspace, owner: Workspace,
	box: posix.FD,
	pin: dd.Bundle_Pin,
	manifest: [4096]u8,
	manifest_size: int,
}

@(private = "file")
stage_tree_fixture_make :: proc(t: ^testing.T, f: ^Stage_Tree_Fixture, defect := Stage_Tree_Defect.Clean,
                                 bound := true) -> bool {
	f.box = -1
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil, "Use the coordinator's private TMPDIR") do return false
	path, made := os.make_directory_temp(string(tmp), "noko stage tree-", context.allocator)
	if !testing.expect_value(t, made, nil) do return false
	f.path = path
	parent, opened := os.open(path)
	if !testing.expect_value(t, opened, nil) do return false
	defer testing.expect_value(t, os.close(parent), nil)
	for leaf, i in ([?]cstring{"workspace", "metadata owner"}) {
		id: dd.Root_ID
		node, created := create_dir(posix.FD(os.fd(parent)), leaf, &id)
		if !testing.expect_value(t, created, dd.Error.None) do return false
		defer testing.expect_value(t, close_fd(node.fd), dd.Error.None)
		slot := &f.workspace if i == 0 else &f.owner
		err: dd.Error
		slot^, err = workspace_open(node.fd, id)
		if !testing.expect_value(t, err, dd.Error.None) do return false
	}
	if bound && !testing.expect_value(t, workspace_bind_stage_metadata(&f.workspace, &f.owner), dd.Error.None) do return false

	f.pin.generation = {0 = 0x51}
	name: [64]u8
	id: dd.Root_ID
	box, created := create_dir(f.workspace.directory.fd, pin_name("stage-", f.pin.generation, &name), &id)
	if !testing.expect_value(t, created, dd.Error.None) do return false
	f.box = box.fd
	creation: Stage_Creation
	cleanup: dd.Error
	dirs: [dd.BUNDLE_MEMBER_COUNT+1]posix.FD
	for &fd in dirs do fd = -1
	defer {
		#reverse for fd in dirs {
			if fd >= 0 do testing.expect_value(t, close_fd(fd), dd.Error.None)
		}
	}
	err: dd.Error
	dirs[0], err = stage_create_directory(box.fd, dd.BUNDLE_NAME, id.device, &creation, 0, &cleanup)
	if !testing.expect(t, err == .None && cleanup == .None) do return false

	bundle := dd.Bundle{version = "1.2.3", build_number = 45, build_digest = {0 = 1}, members = BUNDLE_LAYOUT}
	plist_buffer: [4096]u8
	plist := transmute([]u8)render_plist(bundle.version, bundle.build_number, plist_buffer[:])
	icon_buffer: [64*1024]u8
	icon := stage_tree_test_icon(icon_buffer[:])
	if !testing.expect(t, len(icon) > 0) do return false
	image := STAGE_TREE_IMAGE
	if defect == .Plist do plist[0] ~= 1
	if defect == .Icon do icon[0] ~= 1
	if defect == .Image do image[1] = 0x01000007
	for part, i in install_layout {
		dir := dirs[part.parent+1]
		if part.kind == .Directory {
			dirs[i+1], err = stage_create_directory(dir, part.name, id.device, &creation, i+1, &cleanup)
		} else {
			bytes := mem.slice_to_bytes(image[:])
			if part.kind == .Plist do bytes = plist
			if part.kind == .Icon do bytes = icon
			bundle.members[i].length = u64(len(bytes))
			bundle.members[i].digest = hash_bytes(bytes)
			err = stage_write_member(dir, part.name, id.device, bundle.members[i].mode, bytes, &creation, i+1, &cleanup)
		}
		if !testing.expect(t, err == .None && cleanup == .None) do return false
	}
	for fd in dirs {
		if fd >= 0 && !testing.expect_value(t, posix.fchmod(fd, file_mode(0o755)), posix.result.OK) do return false
	}
	bundle.tree_digest = tree_digest(&bundle)
	bytes := write_bundle_record(f.manifest[:], f.pin.generation, &bundle)
	if !testing.expect(t, len(bytes) != 0) do return false
	if defect == .Record do bytes[len(bytes)-1] ~= 1
	f.manifest_size = len(bytes)
	f.pin.digest = hash_bytes(bytes)
	if !testing.expect_value(t, write_leaf(box.fd, BUNDLE_RECORD, 0o600, bytes, &id), dd.Error.None) do return false
	if bound {
		#partial switch defect {
		case .Evidence:
			evidence := pin_name("stage-metadata-", f.pin.generation, &name)
			err = write_leaf(f.owner.directory.fd, evidence, 0o400, {1}, &id)
		case .Absent_Evidence:
			// The passive staged reader accepts absent evidence only for
			// nodes with the existing absent stamp. Source admission is separate.
		case:
			err = stage_seal_metadata(&f.workspace, box.fd, dd.BUNDLE_NAME, f.pin, creation, &cleanup)
		}
	}
	return testing.expect(t, err == .None && cleanup == .None)
}

@(private = "file")
stage_tree_fixture_destroy :: proc(t: ^testing.T, f: ^Stage_Tree_Fixture) {
	testing.expect_value(t, close_fd(f.box), dd.Error.None)
	testing.expect_value(t, workspace_close(&f.workspace), dd.Error.None)
	testing.expect_value(t, workspace_close(&f.owner), dd.Error.None)
	if f.path != "" {
		testing.expect_value(t, os.remove_all(f.path), nil)
		delete(f.path)
	}
}

@(private = "file")
Stage_Tree_Trace :: struct {
	ticks, stop_at, forced, stop_force: int,
	veto: dd.Error,
}

@(private = "file")
stage_tree_test_tick :: proc(data: rawptr, _: u64, force: bool) -> dd.Error {
	trace := cast(^Stage_Tree_Trace)data
	trace.ticks += 1
	if force {
		trace.forced += 1
		if trace.forced == trace.stop_force do return trace.veto
	}
	return trace.veto if trace.ticks == trace.stop_at else .None
}

@(test)
staged_read_checked_parity_and_every_native_cut :: proc(t: ^testing.T) {
	for variant in 0..=2 {
		bound := variant > 0
		defect := Stage_Tree_Defect.Absent_Evidence if variant == 1 else .Clean
		f: Stage_Tree_Fixture
		defer stage_tree_fixture_destroy(t, &f)
		if !stage_tree_fixture_make(t, &f, defect, bound) do return
		allocator := context.allocator
		legacy, expected, allowed := open_staged(&f.workspace, f.pin, allocator)
		defer if expected != nil do delete(expected, allocator)
		defer testing.expect_value(t, close_fd(legacy), dd.Error.None)
		if !testing.expect(t, legacy >= 0 && allowed == refusal(.None)) do return
		trace: Stage_Tree_Trace
		progress := read_progress_begin({&trace, stage_tree_test_tick})
		io := Read_IO_Check{progress = &progress}
		fd, bytes, got := open_staged_checked(&f.workspace, f.pin, allocator, &io)
		defer if bytes != nil do delete(bytes, allocator)
		defer testing.expect_value(t, close_fd(fd), dd.Error.None)
		legacy_stat, checked_stat: posix.stat_t
		if !testing.expect(t, fd >= 0 && got == allowed && slice.equal(bytes, expected) &&
		                    posix.fstat(legacy, &legacy_stat) == .OK && posix.fstat(fd, &checked_stat) == .OK &&
		                    identity(checked_stat) == identity(legacy_stat)) {
			return
		}
		cuts := trace.ticks
		if !testing.expect(t, cuts > 0) do return
		// The bound variant also sweeps the common prefix of the unbound one.
		if variant != 2 do continue
		for stop in 1..=cuts {
			veto := dd.Error.Timeout if stop % 2 == 0 else .Cancelled
			trace = {stop_at = stop, veto = veto}
			progress = read_progress_begin({&trace, stage_tree_test_tick})
			io = {progress = &progress}
			denied, scratch, outcome := open_staged_checked(&f.workspace, f.pin, allocator, &io)
			if scratch != nil do delete(scratch, allocator)
			if denied >= 0 do close_fd(denied)
			if !testing.expectf(t, denied == -1 && scratch == nil && outcome == refusal(veto) &&
			                     read_io_failure(&io) == {primary = veto} && trace.ticks == stop,
			                     "stage veto at %d of %d: %v", stop, cuts, outcome) {
				return
			}
			// A caller reusing the borrowed latch cannot resume this read.
			_, failure := inspect_tree_checked(f.box, dd.BUNDLE_NAME, nil, &io)
			if !testing.expect(t, failure == {primary = veto} && trace.ticks == stop) do return
		}
	}
}

@(test)
staged_read_checked_native_error_order :: proc(t: ^testing.T) {
	cases := [?]struct{defect: Stage_Tree_Defect, primary: dd.Error}{
		{.Record, .Record}, {.Plist, .Metadata}, {.Image, .Image}, {.Icon, .Icon}, {.Evidence, .Identity},
	}
	for test_case in cases {
		f: Stage_Tree_Fixture
		defer stage_tree_fixture_destroy(t, &f)
		if !stage_tree_fixture_make(t, &f, test_case.defect) do return
		trace: Stage_Tree_Trace
		for pass in 0..=1 {
			progress := read_progress_begin({&trace, stage_tree_test_tick})
			io := Read_IO_Check{progress = &progress}
			fd, bytes, outcome := open_staged_checked(&f.workspace, f.pin, context.allocator, &io)
			if bytes != nil do delete(bytes)
			if fd >= 0 do close_fd(fd)
			expected := refusal(test_case.primary)
			if test_case.primary == .Identity {
				expected.decision, expected.publication = .Recovery_Required, .Recovery_Required
			}
			if !testing.expectf(t, fd == -1 && bytes == nil && outcome == expected &&
			                     read_io_failure(&io) == {primary = test_case.primary},
			                     "%v: %v", test_case.defect, outcome) {
				return
			}
			// A sample at the next position must never replace the actual error.
			if pass == 0 {
				trace = {stop_at = trace.ticks + 1, veto = .Authority}
			} else {
				testing.expect_value(t, trace.ticks + 1, trace.stop_at)
			}
		}
	}
}

@(private = "file")
Stage_Tree_Allocator :: struct {
	base: mem.Allocator,
	trace: ^Stage_Tree_Trace,
	allocs, frees, fail_at, free_tick, fail_free_size, failed_free_tick: int,
	fail_free: bool,
}

@(private = "file")
stage_tree_test_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                                 old_memory: rawptr, old_size: int, loc: runtime.Source_Code_Location) -> ([]u8, mem.Allocator_Error) {
	a := cast(^Stage_Tree_Allocator)data
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		a.allocs += 1
		if a.fail_at == a.allocs do return nil, .Out_Of_Memory
	}
	result, err := a.base.procedure(a.base.data, mode, size, alignment, old_memory, old_size, loc)
	if mode == .Free {
		a.frees += 1
		a.free_tick = a.trace.ticks
		// Release actual storage once and script the allocator's failure report.
		if err == nil && (a.fail_free || (a.fail_free_size > 0 && a.fail_free_size == old_size)) {
			a.failed_free_tick = a.trace.ticks
			return nil, .Invalid_Pointer
		}
	}
	return result, err
}

@(test)
staged_read_checked_preserves_primary_and_release_failures :: proc(t: ^testing.T) {
	for defect in ([?]Stage_Tree_Defect{.Clean, .Plist}) {
		f: Stage_Tree_Fixture
		defer stage_tree_fixture_destroy(t, &f)
		if !stage_tree_fixture_make(t, &f, defect) do return
		bundle, parsed := parse_bundle_record(f.manifest[:f.manifest_size], f.pin)
		if !testing.expect_value(t, parsed, dd.Error.None) do return
		trace: Stage_Tree_Trace
		progress := read_progress_begin({&trace, stage_tree_test_tick})
		io := Read_IO_Check{progress = &progress}
		tree: Bundle_Files
		if !testing.expect_value(t, bundle_dirs_checked(&tree, f.box, dd.BUNDLE_NAME, &io), Read_IO_Failure{}) {
			close_bundle_dirs_checked(&tree, f.box, dd.BUNDLE_NAME, true, &io)
			return
		}
		// Only the member's allocation uses this allocator.
		a := Stage_Tree_Allocator{base = context.allocator, trace = &trace, fail_free = true}
		member := bundle.members[1]
		got: Read_IO_Failure
		{
			context.allocator = {stage_tree_test_allocate, &a}
			got = verify_member_checked(tree.dirs[.Contents].fd, member, bundle.version, bundle.build_number, &io)
		}
		expected := Read_IO_Failure{primary = .Metadata if defect == .Plist else .None, cleanup = .Recovery_Required}
		testing.expect_value(t, got, expected)
		testing.expect_value(t, a.allocs, 1)
		testing.expect_value(t, a.frees, 1)
		testing.expect_value(t, close_bundle_dirs_checked(&tree, f.box, dd.BUNDLE_NAME, true, &io), expected)
		testing.expect(t, tree.held == {} && trace.ticks == a.free_tick)
		for node in tree.dirs {
			st: posix.stat_t
			testing.expect(t, posix.fstat(node.fd, &st) != .OK || identity(st) != identity(node.stat))
		}
	}
}

@(test)
staged_read_checked_allocation_and_manifest_cleanup :: proc(t: ^testing.T) {
	f: Stage_Tree_Fixture
	defer stage_tree_fixture_destroy(t, &f)
	if !stage_tree_fixture_make(t, &f, .Record) do return
	for fail_alloc in ([?]bool{true, false}) {
		trace: Stage_Tree_Trace
		progress := read_progress_begin({&trace, stage_tree_test_tick})
		io := Read_IO_Check{progress = &progress}
		a := Stage_Tree_Allocator{base = context.allocator, trace = &trace, fail_at = 1 if fail_alloc else 0, fail_free = true}
		allocator := mem.Allocator{stage_tree_test_allocate, &a}
		fd, bytes, outcome := open_staged_checked(&f.workspace, f.pin, allocator, &io)
		if bytes != nil do delete(bytes, allocator)
		if fd >= 0 do close_fd(fd)
		expected := refusal(.Allocation if fail_alloc else .Record)
		if !fail_alloc {
			expected.cleanup = .Recovery_Required
			expected.decision, expected.publication = .Recovery_Required, .Recovery_Required
			testing.expect_value(t, trace.ticks, a.free_tick)
		}
		testing.expect(t, fd == -1 && bytes == nil && outcome == expected)
		testing.expect_value(t, a.allocs, 1)
		testing.expect_value(t, a.frees, 0 if fail_alloc else 1)
	}
}

@(test)
staged_read_checked_directory_close_fault_stops_revalidation :: proc(t: ^testing.T) {
	f: Stage_Tree_Fixture
	defer stage_tree_fixture_destroy(t, &f)
	if !stage_tree_fixture_make(t, &f, bound = false) do return
	for primary in ([?]dd.Error{.None, .Membership}) {
		trace: Stage_Tree_Trace
		progress := read_progress_begin({&trace, stage_tree_test_tick})
		io := Read_IO_Check{progress = &progress}
		tree: Bundle_Files
		if !testing.expect_value(t, bundle_dirs_checked(&tree, f.box, dd.BUNDLE_NAME, &io), Read_IO_Failure{}) {
			close_bundle_dirs_checked(&tree, f.box, dd.BUNDLE_NAME, true, &io)
			return
		}
		// Use a guaranteed invalid positive FD for EBADF without racing
		// descriptor reuse. The other three descriptors must still close.
		testing.expect_value(t, close_fd(tree.dirs[.Resources].fd), dd.Error.None)
		tree.dirs[.Resources].fd = posix.FD(max(i32))
		read_io_primary(&io, true, primary)
		ticks := trace.ticks
		got := close_bundle_dirs_checked(&tree, f.box, dd.BUNDLE_NAME, false, &io)
		if primary == .None {
			// fstat on the invalid descriptor fails after its named stat.
			testing.expect_value(t, got, Read_IO_Failure{primary = .IO, cleanup = .Recovery_Required})
			testing.expect_value(t, trace.ticks, ticks+3)
		} else {
			testing.expect_value(t, got, Read_IO_Failure{primary = primary, cleanup = .Recovery_Required})
			testing.expect_value(t, trace.ticks, ticks)
		}
		testing.expect_value(t, tree.held, bit_set[Bundle_Dir]{})
		for node in tree.dirs {
			st: posix.stat_t
			testing.expect(t, posix.fstat(node.fd, &st) != .OK || identity(st) != identity(node.stat))
		}
	}
}

@(test)
staged_read_checked_all_native_allocation_sites_and_cleanup_only :: proc(t: ^testing.T) {
	f: Stage_Tree_Fixture
	defer stage_tree_fixture_destroy(t, &f)
	if !stage_tree_fixture_make(t, &f) do return
	bundle, parsed := parse_bundle_record(f.manifest[:f.manifest_size], f.pin)
	if !testing.expect_value(t, parsed, dd.Error.None) do return
	base := context.allocator
	count := 0
	for fail_at := 0; fail_at <= count+1; fail_at += 1 {
		trace: Stage_Tree_Trace
		progress := read_progress_begin({&trace, stage_tree_test_tick})
		io := Read_IO_Check{progress = &progress}
		a := Stage_Tree_Allocator{base = base, trace = &trace}
		if fail_at != 0 {
			if fail_at <= count do a.fail_at = fail_at
			else do a.fail_free_size = int(bundle.members[1].length)
		}
		allocator := mem.Allocator{stage_tree_test_allocate, &a}
		fd: posix.FD
		bytes: []u8
		outcome: dd.Outcome
		{
			context.allocator = allocator
			fd, bytes, outcome = open_staged_checked(&f.workspace, f.pin, allocator, &io)
		}
		if bytes != nil do delete(bytes, allocator)
		if fd >= 0 do close_fd(fd)
		if fail_at == 0 {
			if !testing.expect(t, fd >= 0 && outcome == refusal(.None) && a.allocs > 0) do return
			count = a.allocs
			testing.expect_value(t, a.frees, count)
		} else if fail_at <= count {
			if !testing.expectf(t, fd == -1 && bytes == nil && outcome == refusal(.Allocation) &&
			                     a.allocs == fail_at && a.frees == fail_at-1,
			                     "allocation %d of %d: %v", fail_at, count, outcome) {
				return
			}
		} else {
			expected := dd.Outcome{decision = .Recovery_Required, publication = .Recovery_Required, cleanup = .Recovery_Required}
			testing.expect(t, fd == -1 && bytes == nil && outcome == expected)
			testing.expect(t, a.failed_free_tick > 0 && trace.ticks == a.failed_free_tick && a.allocs == a.frees)
		}
	}
}

@(test)
staged_read_checked_inventory_precedes_member_digest :: proc(t: ^testing.T) {
	f: Stage_Tree_Fixture
	defer stage_tree_fixture_destroy(t, &f)
	if !stage_tree_fixture_make(t, &f, bound = false) do return
	bundle, parsed := parse_bundle_record(f.manifest[:f.manifest_size], f.pin)
	if !testing.expect_value(t, parsed, dd.Error.None) do return
	trace: Stage_Tree_Trace
	progress := read_progress_begin({&trace, stage_tree_test_tick})
	io := Read_IO_Check{progress = &progress}
	id, failure := inspect_tree_checked(f.box, dd.BUNDLE_NAME, &bundle, &io)
	expected_id, legacy := inspect_tree(f.box, dd.BUNDLE_NAME, &bundle)
	if !testing.expect(t, failure == {} && legacy == .None && id == expected_id && id != {}) do return

	bundle.members[1].digest[0] ~= 1
	progress = read_progress_begin({&trace, stage_tree_test_tick})
	id, failure = inspect_tree_checked(f.box, dd.BUNDLE_NAME, &bundle, &io)
	testing.expect(t, id == {} && failure == {primary = .Pin})

	tree: Bundle_Files
	if !testing.expect_value(t, bundle_dirs(&tree, f.box, dd.BUNDLE_NAME, false), dd.Error.None) do return
	defer testing.expect_value(t, close_bundle_dirs(&tree, f.box, dd.BUNDLE_NAME, false), dd.Error.None)
	extra: dd.Root_ID
	if !testing.expect_value(t, write_leaf(tree.dirs[.Resources].fd, "extra", 0o644, {1}, &extra), dd.Error.None) do return
	progress = read_progress_begin({&trace, stage_tree_test_tick})
	testing.expect_value(t, verify_tree_checked(&tree, &bundle, &io), Read_IO_Failure{primary = .Membership})
}

@(test)
staged_read_checked_member_read_and_digest_force_separately :: proc(t: ^testing.T) {
	f: Stage_Tree_Fixture
	defer stage_tree_fixture_destroy(t, &f)
	if !stage_tree_fixture_make(t, &f, bound = false) do return
	bytes, allocation := make([]u8, READ_IO_POLL_BYTES+1)
	if !testing.expect_value(t, allocation, nil) do return
	defer delete(bytes)
	id: dd.Root_ID
	if !testing.expect_value(t, write_leaf(f.box, "large-inert", 0o755, bytes, &id), dd.Error.None) do return
	member := dd.Member{name = "large-inert", kind = .Executable, mode = 0o755,
	                    length = u64(len(bytes)), digest = hash_bytes(bytes)}
	last_tick := 0
	for stop_force in 0..=2 {
		trace := Stage_Tree_Trace{stop_force = stop_force, veto = .Timeout}
		progress := read_progress_begin({&trace, stage_tree_test_tick})
		io := Read_IO_Check{progress = &progress}
		failure := verify_member_checked(f.box, member, "1.2.3", 1, &io)
		if stop_force == 0 {
			testing.expect(t, failure == {primary = .Image} && trace.forced == 2)
		} else {
			testing.expect(t, failure == {primary = .Timeout} && trace.forced == stop_force && trace.ticks > last_tick)
		}
		if stop_force != 0 do last_tick = trace.ticks
	}
}
