#+test

#+build darwin
package deliverylocal

import "base:runtime"
import "core:mem"
import "core:slice"
import "core:sys/posix"
import "core:testing"
import dd ".."

@(private = "file")
Release_Node_Fixture :: struct {
	path: [PATH_CAP]u8,
	created: bool,
	dir: posix.FD,
	device: u64,
}

@(private = "file")
release_node_fixture_open :: proc(t: ^testing.T, f: ^Release_Node_Fixture) -> bool {
	f.dir = -1
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil, "Use the coordinator's private TMPDIR") do return false
	base := string(tmp)
	suffix :: "/noko release nodes.XXXXXXXX"
	if !testing.expect(t, len(base) + len(suffix) < len(f.path)) do return false
	copy(f.path[:], base)
	copy(f.path[len(base):], suffix)
	path := posix.mkdtemp(raw_data(f.path[:]))
	if !testing.expect(t, path != nil) do return false
	f.created = true
	f.dir = posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, f.dir >= 0) do return false
	st: posix.stat_t
	if !testing.expect_value(t, posix.fstat(f.dir, &st), posix.result.OK) do return false
	f.device = identity(st).device
	return true
}

@(private = "file")
release_node_fixture_close :: proc(t: ^testing.T, f: ^Release_Node_Fixture) {
	if f.dir >= 0 do testing.expect_value(t, posix.close(f.dir), posix.result.OK)
	if f.created do testing.expect_value(t, posix.rmdir(cstring(raw_data(f.path[:]))), posix.result.OK)
}

@(private = "file")
release_node_fixture_file :: proc(t: ^testing.T, parent: posix.FD, name: cstring, bytes: []u8) -> posix.FD {
	fd := posix.openat(parent, name, {.CREAT, .EXCL, .RDWR, .NOFOLLOW, .CLOEXEC}, file_mode(0o600))
	if !testing.expect(t, fd >= 0) do return -1
	if testing.expect_value(t, posix.fchmod(fd, file_mode(0o600)), posix.result.OK) &&
	   testing.expect_value(t, write_all(fd, bytes), dd.Error.None) {
		return fd
	}
	testing.expect_value(t, posix.close(fd), posix.result.OK)
	testing.expect_value(t, posix.unlinkat(parent, name, {}), posix.result.OK)
	return -1
}

@(private = "file")
release_node_fixture_unlink :: proc(t: ^testing.T, parent: posix.FD, name: cstring) {
	status := posix.unlinkat(parent, name, {})
	testing.expect(t, status == .OK || posix.errno() == .ENOENT)
}

@(private = "file")
Release_Node_Trace :: struct {
	ticks, deny_at: int,
}

@(private = "file")
release_node_test_tick :: proc(data: rawptr, _: u64, _: bool) -> dd.Error {
	trace := cast(^Release_Node_Trace)data
	trace.ticks += 1
	return .Timeout if trace.ticks == trace.deny_at else .None
}

@(test)
read_release_nodes_native_open_and_current_cuts :: proc(t: ^testing.T) {
	f: Release_Node_Fixture
	defer release_node_fixture_close(t, &f)
	if !release_node_fixture_open(t, &f) do return
	payload := [?]u8{1, 4, 9}
	fd := release_node_fixture_file(t, f.dir, "leaf", payload[:])
	if fd < 0 do return
	defer release_node_fixture_unlink(t, f.dir, "leaf")
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)
	mode :: FILE_MODE | 0o600
	legacy: Release_Source_Node
	cleanup: dd.Error
	if !testing.expect_value(t, release_open_node(&legacy, f.dir, "leaf", mode, f.device, &cleanup), dd.Error.None) do return
	defer release_close_node(&legacy, &cleanup)
	open_cuts, current_cuts := 0, 0
	for cut := 0; cut <= open_cuts; cut += 1 {
		node: Release_Source_Node
		trace := Release_Node_Trace{deny_at = cut}
		progress := read_progress_begin({&trace, release_node_test_tick})
		io := Read_IO_Check{progress = &progress}
		failure := release_open_node_checked(&node, f.dir, "leaf", mode, f.device, &io)
		if cut == 0 {
			open_cuts = trace.ticks
			testing.expect(t, open_cuts > 6)
			testing.expect(t, failure == {} && node.held && node.fd != legacy.fd && same_node(node.node, legacy.node))
		} else {
			testing.expect_value(t, failure, Read_IO_Failure{primary = .Timeout})
			testing.expect_value(t, trace.ticks, cut)
			testing.expect_value(t, node, Release_Source_Node{})
		}
		testing.expect_value(t, release_close_node_checked(&node, &io), failure)
	}
	for cut := 0; cut <= current_cuts; cut += 1 {
		trace := Release_Node_Trace{deny_at = cut}
		progress := read_progress_begin({&trace, release_node_test_tick})
		io := Read_IO_Check{progress = &progress}
		ok, failure := release_node_current_checked(&legacy, &io)
		if cut == 0 {
			current_cuts = trace.ticks
			testing.expect(t, ok && failure == {} && current_cuts > 0)
		} else {
			testing.expect(t, !ok && failure == {primary = .Timeout} && trace.ticks == cut)
		}
	}
	// The final return sample cannot veto an already observed witness mismatch.
	legacy.node.stamp.digest[0] ~= 0xff
	trace := Release_Node_Trace{deny_at = current_cuts}
	progress := read_progress_begin({&trace, release_node_test_tick})
	io := Read_IO_Check{progress = &progress}
	ok, failure := release_node_current_checked(&legacy, &io)
	testing.expect(t, !ok && failure == {primary = .Identity} && trace.ticks == current_cuts - 1)
	trace = {deny_at = 2}
	progress = read_progress_begin({&trace, release_node_test_tick})
	absent: Release_Source_Node
	testing.expect_value(t, release_open_node_checked(&absent, f.dir, "missing", mode, f.device, &io),
	                     Read_IO_Failure{primary = .Identity})
	testing.expect(t, !absent.held && trace.ticks == 1)
}

@(test)
read_release_nodes_native_read_readback_and_reopen_cuts :: proc(t: ^testing.T) {
	f: Release_Node_Fixture
	defer release_node_fixture_close(t, &f)
	if !release_node_fixture_open(t, &f) do return
	payload: [READ_IO_BLOCK+3]u8
	payload[0], payload[len(payload)-1] = 0x61, 0xd7
	fd := release_node_fixture_file(t, f.dir, "leaf", payload[:])
	if fd < 0 do return
	defer release_node_fixture_unlink(t, f.dir, "leaf")
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)
	node: Release_Source_Node
	cleanup: dd.Error
	if !testing.expect_value(t, release_open_node(&node, f.dir, "leaf", FILE_MODE | 0o600, f.device, &cleanup), dd.Error.None) do return
	defer release_close_node(&node, &cleanup)
	if !testing.expect_value(t, posix.lseek(node.fd, 1, .SET), 1) do return
	for kind in ([?]enum{Read, Read_Back, Reopen}{.Read, .Read_Back, .Reopen}) {
		cuts := 0
		for cut := 0; cut <= cuts; cut += 1 {
			trace := Release_Node_Trace{deny_at = cut}
			progress := read_progress_begin({&trace, release_node_test_tick})
			io := Read_IO_Check{progress = &progress}
			failure: Read_IO_Failure
			switch kind {
			case .Read:
				bytes: []u8
				bytes, failure = release_read_checked(&node, len(payload), context.allocator, &io)
				if cut == 0 {
					testing.expect(t, slice.equal(bytes, payload[:]))
				} else {
					testing.expect(t, bytes == nil)
				}
				if bytes != nil do testing.expect(t, delete(bytes) == nil)
			case .Read_Back:
				failure = release_readback_checked(&node, payload[:], &io)
			case .Reopen:
				failure = release_reopen_checked(&node, payload[:], &io)
			}
			if cut == 0 {
				cuts = trace.ticks
				testing.expect(t, failure == {} && cuts > 4)
			} else {
				testing.expect_value(t, failure, Read_IO_Failure{primary = .Timeout})
				testing.expect_value(t, trace.ticks, cut)
			}
			testing.expect_value(t, posix.lseek(node.fd, 0, .CUR), 1)
		}
	}
	trace := Release_Node_Trace{deny_at = 1}
	progress := read_progress_begin({&trace, release_node_test_tick})
	io := Read_IO_Check{progress = &progress}
	testing.expect_value(t, release_readback_checked(&node, payload[:1], &io), Read_IO_Failure{primary = .Pin})
	testing.expect_value(t, trace.ticks, 0)
	trace = {deny_at = 4}
	progress = read_progress_begin({&trace, release_node_test_tick})
	payload[0] ~= 0xff
	testing.expect_value(t, release_readback_checked(&node, payload[:], &io), Read_IO_Failure{primary = .Identity})
	testing.expect_value(t, trace.ticks, 3)
	trace = {deny_at = 1}
	progress = read_progress_begin({&trace, release_node_test_tick})
	bytes, bounded := release_read_checked(&node, len(payload)-1, context.allocator, &io)
	testing.expect(t, bytes == nil && bounded == {primary = .Bounds} && trace.ticks == 0)
	if bytes != nil do delete(bytes)

	// A shortened file yields real pread IO without a post-error tick.
	if !testing.expect_value(t, posix.ftruncate(fd, 0), posix.result.OK) do return
	trace = {deny_at = 4}
	progress = read_progress_begin({&trace, release_node_test_tick})
	short_bytes, io_error := release_read_checked(&node, len(payload), context.allocator, &io)
	testing.expect(t, short_bytes == nil && io_error == {primary = .IO} && trace.ticks == 3)
	if short_bytes != nil do delete(short_bytes)
}

@(private = "file")
Release_Node_Allocator :: struct {
	original: mem.Allocator,
	allocations, frees: int,
	fail_alloc, report_free_error: bool,
}

@(private = "file")
release_node_test_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                                   old_memory: rawptr, old_size: int, loc: runtime.Source_Code_Location) -> ([]u8, mem.Allocator_Error) {
	state := cast(^Release_Node_Allocator)data
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		state.allocations += 1
		if state.fail_alloc do return nil, .Out_Of_Memory
	}
	bytes, err := state.original.procedure(state.original.data, mode, size, alignment, old_memory, old_size, loc)
	if mode == .Free {
		state.frees += 1
		if err == nil && state.report_free_error do return nil, .Invalid_Pointer
	}
	return bytes, err
}

@(test)
read_release_nodes_native_allocation_and_cleanup_precedence :: proc(t: ^testing.T) {
	f: Release_Node_Fixture
	defer release_node_fixture_close(t, &f)
	if !release_node_fixture_open(t, &f) do return
	content := [?]u8{1, 2, 3}
	fd := release_node_fixture_file(t, f.dir, "leaf", content[:])
	if fd < 0 do return
	defer release_node_fixture_unlink(t, f.dir, "leaf")
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)
	node: Release_Source_Node
	cleanup: dd.Error
	if !testing.expect_value(t, release_open_node(&node, f.dir, "leaf", FILE_MODE | 0o600, f.device, &cleanup), dd.Error.None) do return
	defer release_close_node(&node, &cleanup)

	for fail_alloc in ([?]bool{true, false}) {
		state := Release_Node_Allocator{original = context.allocator, fail_alloc = fail_alloc, report_free_error = true}
		// lifetime: this state outlives the allocating read and its cleanup.
		allocator := mem.Allocator{release_node_test_allocate, &state}
		trace := Release_Node_Trace{deny_at = 5}
		progress := read_progress_begin({&trace, release_node_test_tick})
		io := Read_IO_Check{progress = &progress}
		bytes, failure := release_read_checked(&node, len(content), allocator, &io)
		testing.expect(t, bytes == nil && node.held)
		if bytes != nil do delete(bytes, allocator)
		testing.expect_value(t, state.allocations, 1)
		if fail_alloc {
			testing.expect_value(t, failure, Read_IO_Failure{primary = .Allocation})
			testing.expect(t, state.frees == 0 && trace.ticks == 1)
		} else {
			// Allocation and pread succeeded. Veto in the later node
			// revalidation discards the owned buffer with its allocator.
			testing.expect_value(t, failure, Read_IO_Failure{.Timeout, .Recovery_Required})
			testing.expect(t, state.frees == 1 && trace.ticks == 5)
		}
		failed_close := Release_Source_Node{held = true, fd = -1}
		expected := failure
		if expected.cleanup == .None do expected.cleanup = .IO
		testing.expect_value(t, release_close_node_checked(&failed_close, &io), expected)
		testing.expect_value(t, failed_close, Release_Source_Node{})
		testing.expect_value(t, release_reopen_checked(&node, content[:], &io), expected)
	}
}

@(test)
read_release_nodes_native_exact_boxes_and_eof_precedence :: proc(t: ^testing.T) {
	f: Release_Node_Fixture
	defer release_node_fixture_close(t, &f)
	if !release_node_fixture_open(t, &f) do return
	if !testing.expect_value(t, posix.mkdirat(f.dir, "build-box", file_mode(0o700)), posix.result.OK) do return
	defer testing.expect_value(t, posix.unlinkat(f.dir, "build-box", {.REMOVEDIR}), posix.result.OK)
	if !testing.expect_value(t, posix.mkdirat(f.dir, "stage-box", file_mode(0o700)), posix.result.OK) do return
	defer testing.expect_value(t, posix.unlinkat(f.dir, "stage-box", {.REMOVEDIR}), posix.result.OK)
	r: Release_Source_Read
	defer release_close_read(&r)
	mode :: DIR_MODE | 0o700
	if !testing.expect_value(t, release_open_node(&r.build_box, f.dir, "build-box", mode, f.device, &r.cleanup), dd.Error.None) ||
	   !testing.expect_value(t, release_open_node(&r.stage_box, f.dir, "stage-box", mode, f.device, &r.cleanup), dd.Error.None) {
		return
	}
	build, stage := RELEASE_BUILD_NAMES, RELEASE_STAGE_NAMES
	defer for name in build do release_node_fixture_unlink(t, r.build_box.fd, name)
	defer for name in stage do release_node_fixture_unlink(t, r.stage_box.fd, name)
	for name, i in build {
		if i == len(build)-1 do break
		fd := release_node_fixture_file(t, r.build_box.fd, name, nil)
		if fd < 0 do return
		testing.expect_value(t, posix.close(fd), posix.result.OK)
	}
	trace: Release_Node_Trace
	progress := read_progress_begin({&trace, release_node_test_tick})
	io := Read_IO_Check{progress = &progress}
	testing.expect_value(t, release_box_names_checked(&r, &io), Read_IO_Failure{primary = .Membership})
	missing_cut := trace.ticks
	testing.expect(t, missing_cut > 0)
	trace = {deny_at = missing_cut + 1}
	progress = read_progress_begin({&trace, release_node_test_tick})
	testing.expect_value(t, release_exact_names_checked(r.build_box.fd, build[:], &io),
	                     Read_IO_Failure{primary = .Membership})
	testing.expect_value(t, trace.ticks, missing_cut)
	last := release_node_fixture_file(t, r.build_box.fd, build[len(build)-1], nil)
	if last < 0 do return
	testing.expect_value(t, posix.close(last), posix.result.OK)
	for name in stage {
		fd := release_node_fixture_file(t, r.stage_box.fd, name, nil)
		if fd < 0 do return
		testing.expect_value(t, posix.close(fd), posix.result.OK)
	}
	testing.expect_value(t, release_box_names(&r), dd.Error.None)
	cuts := 0
	for cut := 0; cut <= cuts; cut += 1 {
		trace = {deny_at = cut}
		progress = read_progress_begin({&trace, release_node_test_tick})
		failure := release_box_names_checked(&r, &io)
		if cut == 0 {
			cuts = trace.ticks
			testing.expect(t, failure == {} && cuts > missing_cut)
		} else {
			testing.expect(t, failure == {primary = .Timeout} && trace.ticks == cut)
		}
	}
	extra := release_node_fixture_file(t, r.stage_box.fd, "extra", nil)
	if extra < 0 do return
	defer release_node_fixture_unlink(t, r.stage_box.fd, "extra")
	testing.expect_value(t, posix.close(extra), posix.result.OK)
	trace = {}
	progress = read_progress_begin({&trace, release_node_test_tick})
	testing.expect_value(t, release_box_names_checked(&r, &io), Read_IO_Failure{primary = .Membership})
	testing.expect_value(t, release_box_names(&r), dd.Error.Membership)

	trace = {deny_at = 1}
	progress = read_progress_begin({&trace, release_node_test_tick})
	r.cleanup = .IO
	testing.expect_value(t, release_box_names_checked(&r, &io), Read_IO_Failure{cleanup = .IO})
	testing.expect_value(t, trace.ticks, 0)
}

@(test)
read_release_nodes_native_capture_and_unconditional_close :: proc(t: ^testing.T) {
	f: Release_Node_Fixture
	defer release_node_fixture_close(t, &f)
	if !release_node_fixture_open(t, &f) do return
	r: Release_Source_Read
	trace: Release_Node_Trace
	progress := read_progress_begin({&trace, release_node_test_tick})
	io := Read_IO_Check{progress = &progress}
	defer release_close_read_checked(&r, &io)
	content := [?]u8{2, 5}
	fd := release_node_fixture_file(t, f.dir, "leaf", content[:])
	if fd < 0 do return
	defer release_node_fixture_unlink(t, f.dir, "leaf")
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)
	for node in ([?]^Release_Source_Node{&r.build_record, &r.images[.Storage], &r.evidence, &r.app[0]}) {
		if !testing.expect_value(t, release_open_node_checked(node, f.dir, "leaf", FILE_MODE | 0o600, f.device, &io),
		                         Read_IO_Failure{}) {
			return
		}
	}
	roots := Release_Baseline_Roots{
		{identity(r.build_record.node.stat), "/workspace"}, {{f.device, 2}, "/owner"},
		{{f.device, 3}, "/source"}, {{f.device, 4}, "/toolchain"},
	}
	build := dd.Build_Pin{generation = {0 = 4}, digest = {0 = 10}}
	bundle := dd.Bundle_Pin{generation = {0 = 5}, digest = {0 = 11}}
	creation: Stage_Creation
	evidence := [STAGE_METADATA_SIZE]u8{0 = 5, STAGE_METADATA_SIZE-1 = 17}
	expected: Release_Baseline
	release_capture_continuity(&expected._witness, &r, roots, build, bundle, &creation, &evidence)
	for cut in 0..=2 {
		trace = {deny_at = cut}
		progress = read_progress_begin({&trace, release_node_test_tick})
		witness: Release_Baseline
		failure := release_capture_continuity_checked(&witness._witness, &r, roots, build, bundle, &creation, &evidence, &io)
		if cut == 0 {
			testing.expect(t, failure == {} && witness == expected && trace.ticks == 2)
		} else {
			testing.expect(t, failure == {primary = .Timeout} && witness == {} && trace.ticks == cut)
		}
	}

	app, evidence_fd, image, record := r.app[0].fd, r.evidence.fd, r.images[.Storage].fd, r.build_record.fd
	r.app[1] = {held = true, fd = -1} // Close fails before later owned descriptors.
	testing.expect_value(t, release_close_read_checked(&r, &io), Read_IO_Failure{.Timeout, .IO})
	testing.expect_value(t, r, Release_Source_Read{})
	testing.expect_value(t, trace.ticks, 2)
	for closed in ([?]posix.FD{app, evidence_fd, image, record}) {
		st: posix.stat_t
		testing.expect(t, posix.fstat(closed, &st) != .OK && posix.errno() == .EBADF)
	}
	testing.expect_value(t, release_close_read_checked(&r, &io), Read_IO_Failure{.Timeout, .IO})

	progress = read_progress_begin({&trace, release_node_test_tick})
	io.cleanup = .None
	testing.expect_value(t, release_open_node_checked(&r.build_record, f.dir, "leaf", FILE_MODE | 0o600, f.device, &io),
	                     Read_IO_Failure{})
	testing.expect_value(t, release_close_node_checked(&r.build_record, nil), Read_IO_Failure{primary = .Invalid})
	testing.expect_value(t, r.build_record, Release_Source_Node{})
}

@(test)
read_release_nodes_native_reopen_rejects_identical_replacement :: proc(t: ^testing.T) {
	f: Release_Node_Fixture
	defer release_node_fixture_close(t, &f)
	if !release_node_fixture_open(t, &f) do return
	payload := [?]u8{3, 1, 4}
	fd := release_node_fixture_file(t, f.dir, "leaf", payload[:])
	if fd < 0 do return
	defer release_node_fixture_unlink(t, f.dir, "leaf")
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)
	mode :: FILE_MODE | 0o600
	node: Release_Source_Node
	cleanup: dd.Error
	if !testing.expect_value(t, release_open_node(&node, f.dir, "leaf", mode, f.device, &cleanup), dd.Error.None) do return
	defer release_close_node(&node, &cleanup)
	if !testing.expect_value(t, posix.unlinkat(f.dir, "leaf", {}), posix.result.OK) do return
	replacement := release_node_fixture_file(t, f.dir, "leaf", payload[:])
	if replacement < 0 do return
	defer testing.expect_value(t, posix.close(replacement), posix.result.OK)
	trace: Release_Node_Trace
	progress := read_progress_begin({&trace, release_node_test_tick})
	io := Read_IO_Check{progress = &progress}
	separate: Release_Source_Node
	opened := release_open_node_checked(&separate, f.dir, "leaf", mode, f.device, &io)
	if !testing.expect_value(t, opened, Read_IO_Failure{}) do return
	open_cuts := trace.ticks
	testing.expect(t, identity(separate.node.stat) != identity(node.node.stat))
	testing.expect_value(t, release_close_node_checked(&separate, &io), Read_IO_Failure{})
	trace = {deny_at = open_cuts}
	progress = read_progress_begin({&trace, release_node_test_tick})
	testing.expect_value(t, release_reopen_checked(&node, payload[:], &io), Read_IO_Failure{primary = .Identity})
	testing.expect(t, node.held && trace.ticks == open_cuts - 1)
}

@(test)
read_release_nodes_native_named_stat_refusal_precedes_open :: proc(t: ^testing.T) {
	f: Release_Node_Fixture
	defer release_node_fixture_close(t, &f)
	if !release_node_fixture_open(t, &f) do return
	payload := [?]u8{7}
	fd := release_node_fixture_file(t, f.dir, "original", payload[:])
	if fd < 0 do return
	defer release_node_fixture_unlink(t, f.dir, "original")
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)
	mode :: FILE_MODE | 0o600
	for kind in ([?]enum{Hard_Link, Symlink, FIFO}{.Hard_Link, .Symlink, .FIFO}) {
		switch kind {
		case .Hard_Link:
			if !testing.expect_value(t, posix.linkat(f.dir, "original", f.dir, "leaf", {}), posix.result.OK) do return
		case .Symlink:
			if !testing.expect_value(t, posix.symlinkat("original", f.dir, "leaf"), posix.result.OK) do return
		case .FIFO:
			path: [PATH_CAP]u8
			base := string(cstring(raw_data(f.path[:])))
			suffix :: "/leaf"
			if !testing.expect(t, len(base) + len(suffix) < len(path)) do return
			copy(path[:], base)
			copy(path[len(base):], suffix)
			if !testing.expect_value(t, posix.mkfifo(cstring(raw_data(path[:])), {.IRUSR, .IWUSR}), posix.result.OK) do return
		}
		defer release_node_fixture_unlink(t, f.dir, "leaf")

		legacy: Release_Source_Node
		cleanup: dd.Error
		defer release_close_node(&legacy, &cleanup)
		testing.expect_value(t, release_open_node(&legacy, f.dir, "leaf", mode, f.device, &cleanup), dd.Error.Identity)
		testing.expect_value(t, legacy, Release_Source_Node{})
		testing.expect_value(t, cleanup, dd.Error.None)

		// stat attempt, stat return, uid attempt. A veto at any of
		// these cuts stops validation. A rejected stat has no uid return tick.
		for cut in 0..=4 {
			trace := Release_Node_Trace{deny_at = cut}
			progress := read_progress_begin({&trace, release_node_test_tick})
			io := Read_IO_Check{progress = &progress}
			node: Release_Source_Node
			defer release_close_node_checked(&node, &io)
			want := Read_IO_Failure{primary = .Identity}
			ticks := 3
			if cut > 0 && cut < 4 {
				want.primary = .Timeout
				ticks = cut
			}
			testing.expect_value(t, release_open_node_checked(&node, f.dir, "leaf", mode, f.device, &io), want)
			testing.expect_value(t, node, Release_Source_Node{})
			testing.expect_value(t, trace.ticks, ticks)
			// The root rejection stays first across the same borrowed latch.
			testing.expect_value(t, release_close_node_checked(&node, &io), want)
			testing.expect_value(t, release_open_node_checked(&node, f.dir, "", mode, f.device, &io), want)
			testing.expect_value(t, trace.ticks, ticks)
		}
	}
}
