#+test

#+build darwin
package deliverylocal

import "core:os"
import "core:sys/posix"
import "core:testing"
import dd ".."

@(private = "file")
Stage_Read_Fixture :: struct {
	path: string,
	workspace, owner: Workspace,
	pin: dd.Bundle_Pin,
	creation: Stage_Creation,
}

// Only private temporary nodes and inert bytes. No build, signing or app launch.
@(private = "file")
stage_read_fixture :: proc(t: ^testing.T, f: ^Stage_Read_Fixture) -> bool {
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil, "Use the coordinator's private TMPDIR") do return false
	path, made := os.make_directory_temp(string(tmp), "noko stage read-", context.allocator)
	if !testing.expect_value(t, made, nil) do return false
	f.path = path
	parent, opened := os.open(path)
	if !testing.expect_value(t, opened, nil) do return false
	defer testing.expect_value(t, os.close(parent), nil)
	for leaf, i in ([?]cstring{"workspace", "metadata owner"}) {
		if !testing.expect_value(t, posix.mkdirat(posix.FD(os.fd(parent)), leaf, file_mode(0o700)), posix.result.OK) do return false
		fd := posix.openat(posix.FD(os.fd(parent)), leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, fd >= 0) do return false
		defer testing.expect_value(t, posix.close(fd), posix.result.OK)
		st: posix.stat_t
		if !testing.expect_value(t, posix.fchmod(fd, file_mode(0o700)), posix.result.OK) ||
		   !testing.expect_value(t, posix.fstat(fd, &st), posix.result.OK) {
			return false
		}
		slot := &f.workspace if i == 0 else &f.owner
		err: dd.Error
		slot^, err = workspace_open(fd, identity(st))
		if !testing.expect_value(t, err, dd.Error.None) do return false
	}
	if !testing.expect_value(t, workspace_bind_stage_metadata(&f.workspace, &f.owner), dd.Error.None) do return false
	d := &f.workspace.directory
	dirs: [dd.BUNDLE_MEMBER_COUNT + 1]posix.FD
	for &fd in dirs do fd = -1
	defer {
		#reverse for fd in dirs {
			if fd >= 0 do testing.expect_value(t, posix.close(fd), posix.result.OK)
		}
	}
	cleanup: dd.Error
	err: dd.Error
	dirs[0], err = stage_create_directory(d.fd, dd.BUNDLE_NAME, d.id.device, &f.creation, 0, &cleanup)
	if !testing.expect(t, err == .None && cleanup == .None) do return false
	for part, i in install_layout {
		parent_fd := dirs[part.parent+1]
		if part.kind == .Directory {
			dirs[i+1], err = stage_create_directory(parent_fd, part.name, d.id.device, &f.creation, i+1, &cleanup)
		} else {
			contents := [1]u8{u8(i)}
			err = stage_write_member(parent_fd, part.name, d.id.device, part.mode & 0o777, contents[:], &f.creation, i+1, &cleanup)
		}
		if !testing.expect(t, err == .None && cleanup == .None) do return false
	}
	for fd in dirs {
		if fd >= 0 && !testing.expect_value(t, posix.fchmod(fd, file_mode(0o755)), posix.result.OK) do return false
	}
	f.pin = {generation = {0 = 1}, digest = {0 = 2}}
	err = stage_seal_metadata(&f.workspace, d.fd, dd.BUNDLE_NAME, f.pin, f.creation, &cleanup)
	return testing.expect(t, err == .None && cleanup == .None)
}

@(private = "file")
stage_read_fixture_destroy :: proc(t: ^testing.T, f: ^Stage_Read_Fixture) {
	testing.expect_value(t, workspace_close(&f.workspace), dd.Error.None)
	testing.expect_value(t, workspace_close(&f.owner), dd.Error.None)
	if f.path != "" {
		testing.expect_value(t, os.remove_all(f.path), nil)
		delete(f.path)
	}
}

@(private = "file")
Stage_Read_Trace :: struct {
	ticks, stop_at: int,
	stop_error: dd.Error,
	released: [dd.BUNDLE_MEMBER_COUNT + 1]dd.Root_ID,
	release_ticks: [dd.BUNDLE_MEMBER_COUNT + 1]int,
	release_count: int,
}

@(private = "file")
stage_read_tick :: proc(data: rawptr, _: u64, _: bool) -> dd.Error {
	trace := cast(^Stage_Read_Trace)data
	trace.ticks += 1
	return trace.stop_error if trace.ticks == trace.stop_at else .None
}

@(test)
stage_metadata_checked_native_parity_and_every_stop :: proc(t: ^testing.T) {
	f: Stage_Read_Fixture
	defer stage_read_fixture_destroy(t, &f)
	if !stage_read_fixture(t, &f) do return
	d := &f.workspace.directory
	cleanup: dd.Error
	legacy, err := load_stage_metadata(&f.workspace, f.pin, &cleanup)
	testing.expect(t, legacy == f.creation && err == .None && cleanup == .None)
	testing.expect_value(t, verify_stage_tree(d.fd, dd.BUNDLE_NAME, d.id.device, &legacy, &cleanup), dd.Error.None)
	testing.expect_value(t, cleanup, dd.Error.None)

	// One latch spans the load and every descendant, including final observations.
	cuts := 0
	for cut := 0; cut <= cuts; cut += 1 {
		trace := Stage_Read_Trace{stop_at = cut, stop_error = .Timeout if cut % 2 == 0 else .Cancelled}
		progress := read_progress_begin({&trace, stage_read_tick})
		io := Read_IO_Check{progress = &progress}
		creation, loaded := load_stage_metadata_checked(&f.workspace, f.pin, &io)
		load_ticks := trace.ticks
		verified := verify_stage_tree_checked(d.fd, dd.BUNDLE_NAME, d.id.device, &legacy, &io)
		if cut == 0 {
			testing.expect(t, creation == legacy && loaded == {} && verified == {})
			cuts = trace.ticks
			if !testing.expect(t, load_ticks > 0 && cuts > load_ticks) do return
		} else {
			denied := Read_IO_Failure{primary = trace.stop_error}
			if cut <= load_ticks {
				testing.expect_value(t, creation, Stage_Creation{})
				testing.expect_value(t, loaded, denied)
			} else {
				testing.expect_value(t, creation, legacy)
				testing.expect_value(t, loaded, Read_IO_Failure{})
			}
			testing.expect_value(t, verified, denied)
			testing.expect_value(t, trace.ticks, cut)
		}
	}
	// The retained owners are still usable after all stops.
	testing.expect(t, directory_current(d) && directory_current(&f.owner.directory))
}

@(test)
stage_metadata_checked_optional_lookup_and_bad_evidence :: proc(t: ^testing.T) {
	f: Stage_Read_Fixture
	defer stage_read_fixture_destroy(t, &f)
	if !stage_read_fixture(t, &f) do return
	trace: Stage_Read_Trace
	progress := read_progress_begin({&trace, stage_read_tick})
	io := Read_IO_Check{progress = &progress}
	absent, missing := load_stage_metadata_checked(&f.owner, f.pin, &io)
	testing.expect(t, absent == {} && missing == {} && trace.ticks == 0)
	missing_pin := f.pin
	missing_pin.generation[0] = 3
	absent, missing = load_stage_metadata_checked(&f.workspace, missing_pin, &io)
	testing.expect(t, absent == {} && missing == {} && trace.ticks > 0)

	// The expected pin differs while the record name and all filesystem checks pass.
	wrong_pin := f.pin
	wrong_pin.digest[0] = 3
	rejected, bad := load_stage_metadata_checked(&f.workspace, wrong_pin, &io)
	testing.expect(t, rejected == {} && bad == {primary = .Identity})
	ticks := trace.ticks
	absent, bad = load_stage_metadata_checked(&f.workspace, f.pin, &io)
	testing.expect(t, absent == {} && bad == {primary = .Identity} && trace.ticks == ticks)

	// Replace only the private fixture evidence with the wrong length. Once
	// the open admits the node, the size failure must skip all final checks.
	owner := f.owner.directory.fd
	name_buffer: [64]u8
	name := pin_name("stage-metadata-", f.pin.generation, &name_buffer)
	if !testing.expect_value(t, posix.unlinkat(owner, name, {}), posix.result.OK) do return
	fd := posix.openat(owner, name, {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, file_mode(0o400))
	if !testing.expect(t, fd >= 0) do return
	mode := posix.fchmod(fd, file_mode(0o400))
	closed := posix.close(fd)
	if !testing.expect(t, mode == .OK && closed == .OK) do return

	trace = {}
	progress = read_progress_begin({&trace, stage_read_tick})
	current, failure := directory_current_checked(&f.owner.directory, &io)
	testing.expect(t, current && failure == {})
	_, found, lookup := named_install_checked(owner, name, &io)
	testing.expect(t, found && lookup == {})
	held, _, open_failure := open_install_node_checked(owner, name, FILE_MODE | 0o400, f.owner.directory.id.device, &io)
	if !testing.expect(t, held >= 0 && open_failure == {}) do return
	testing.expect_value(t, close_install_read_checked(held, &io), Read_IO_Failure{})
	size_cut := trace.ticks
	trace = {stop_at = size_cut+1, stop_error = .Cancelled}
	progress = read_progress_begin({&trace, stage_read_tick})
	absent, bad = load_stage_metadata_checked(&f.workspace, f.pin, &io)
	testing.expect(t, absent == {} && bad == {primary = .Identity} && trace.ticks == size_cut)
}

@(test)
stage_metadata_checked_tree_refusals :: proc(t: ^testing.T) {
	f: Stage_Read_Fixture
	defer stage_read_fixture_destroy(t, &f)
	if !stage_read_fixture(t, &f) do return
	d := &f.workspace.directory
	trace: Stage_Read_Trace
	progress := read_progress_begin({&trace, stage_read_tick})
	io := Read_IO_Check{progress = &progress}
	bad := verify_stage_tree_checked(d.fd, "bad/leaf", d.id.device, &f.creation, &io)
	testing.expect(t, bad == {primary = .Invalid} && trace.ticks == 0)
	progress = read_progress_begin({&trace, stage_read_tick})
	bad = verify_stage_node_checked(d.fd, dd.BUNDLE_NAME, DIR_MODE | 0o755, d.id.device, &f.creation, dd.BUNDLE_MEMBER_COUNT, &io)
	testing.expect(t, bad == {primary = .Invalid} && trace.ticks == 0)
	progress = read_progress_begin({&trace, stage_read_tick})
	bad = verify_stage_node_checked(d.fd, dd.BUNDLE_NAME, DIR_MODE | 0o755, d.id.device, &f.creation, -1, &io)
	testing.expect_value(t, bad, Read_IO_Failure{})

	for i in 0..<len(f.creation.nodes) {
		changed := f.creation
		changed.nodes[i].id.inode += 1
		progress = read_progress_begin({&trace, stage_read_tick})
		bad = verify_stage_tree_checked(d.fd, dd.BUNDLE_NAME, d.id.device, &changed, &io)
		testing.expect_value(t, bad, Read_IO_Failure{primary = .Identity})
	}
	root := posix.openat(d.fd, dd.BUNDLE_NAME, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, root >= 0) do return
	defer testing.expect_value(t, posix.close(root), posix.result.OK)
	if !testing.expect_value(t, posix.symlinkat("Contents", root, "extra"), posix.result.OK) do return
	progress = read_progress_begin({&trace, stage_read_tick})
	bad = verify_stage_tree_checked(d.fd, dd.BUNDLE_NAME, d.id.device, &f.creation, &io)
	testing.expect_value(t, bad, Read_IO_Failure{primary = .Membership})
}

// Statically selected only by this test. Release the real descriptor once
// and report one synthetic close failure after recording the unwind order.
@(private = "file")
stage_read_close_fault :: proc(fd: posix.FD, io: ^Read_IO_Check) -> Read_IO_Failure {
	trace := cast(^Stage_Read_Trace)io.progress.progress.data
	st: posix.stat_t
	if posix.fstat(fd, &st) == .OK && trace.release_count < len(trace.released) {
		trace.released[trace.release_count] = identity(st)
		trace.release_ticks[trace.release_count] = trace.ticks
	}
	trace.release_count += 1
	close_install_read_checked(fd, io)
	if trace.release_count == 1 do read_io_cleanup(io, true, .IO)
	return read_io_failure(io)
}

@(test)
stage_metadata_checked_close_failure_stops_and_unwinds :: proc(t: ^testing.T) {
	f: Stage_Read_Fixture
	defer stage_read_fixture_destroy(t, &f)
	if !stage_read_fixture(t, &f) do return
	d := &f.workspace.directory
	trace: Stage_Read_Trace
	progress := read_progress_begin({&trace, stage_read_tick})
	io := Read_IO_Check{progress = &progress}

	creation, err := load_stage_metadata_impl(&f.workspace, f.pin, nil, &io, true, stage_read_close_fault)
	testing.expect(t, creation == {} && err == .None && trace.release_count == 1)
	testing.expect_value(t, read_io_failure(&io), Read_IO_Failure{cleanup = .IO})
	ticks := trace.ticks
	testing.expect_value(t, verify_stage_tree_checked(d.fd, dd.BUNDLE_NAME, d.id.device, &f.creation, &io), Read_IO_Failure{cleanup = .IO})
	testing.expect_value(t, trace.ticks, ticks)

	first_close_ticks := 0
	for primary in ([?]dd.Error{.None, .Identity, .Timeout}) {
		trace = {}
		changed := f.creation
		if primary == .Identity do changed.nodes[2].id.inode += 1 // Info.plist.
		if primary == .Timeout {
			trace.stop_at = first_close_ticks // Final tick before the first close.
			trace.stop_error = .Timeout
		}
		// This row is a separate operation from the failed load and from
		// every other row. The nested walk borrows this latch until unwind.
		tree_progress := read_progress_begin({&trace, stage_read_tick})
		tree_io := Read_IO_Check{progress = &tree_progress}
		err = verify_stage_tree_impl(d.fd, dd.BUNDLE_NAME, d.id.device, &changed, nil, &tree_io, true, stage_read_close_fault)
		testing.expect_value(t, err, primary)
		testing.expect_value(t, read_io_failure(&tree_io), Read_IO_Failure{primary, .IO})
		testing.expect_value(t, trace.release_count, 3)
		for id, i in trace.released[:3] {
			testing.expect_value(t, id, f.creation.nodes[2-i].id)
			testing.expect_value(t, trace.release_ticks[i], trace.ticks)
		}
		if primary == .None {
			first_close_ticks = trace.ticks
			testing.expect(t, first_close_ticks > 0)
		}
		if primary == .Identity do testing.expect(t, trace.ticks < first_close_ticks)
		if primary == .Timeout do testing.expect_value(t, trace.ticks, first_close_ticks)
	}
}

@(private = "file")
Stage_Read_Currency_Fault :: struct {
	io: ^Read_IO_Check,
	ticks, cut: int,
	primary, cleanup: dd.Error,
}

@(private = "file")
stage_read_currency_fault_tick :: proc(data: rawptr, _: u64, _: bool) -> dd.Error {
	fault := cast(^Stage_Read_Currency_Fault)data
	fault.ticks += 1
	if fault.ticks == fault.cut {
		read_io_cleanup(fault.io, true, fault.cleanup)
		return fault.primary
	}
	return .None
}

@(test)
stage_metadata_checked_preserves_currency_cleanup :: proc(t: ^testing.T) {
	f: Stage_Read_Fixture
	defer stage_read_fixture_destroy(t, &f)
	if !stage_read_fixture(t, &f) do return
	store := f.workspace.metadata_store
	legacy, legacy_error := load_stage_metadata(&f.workspace, f.pin, nil)
	if !testing.expect(t, legacy == f.creation && legacy_error == .None) do return

	trace: Stage_Read_Trace
	progress := read_progress_begin({&trace, stage_read_tick})
	io := Read_IO_Check{progress = &progress}
	current, currency_failure := directory_current_checked(store, &io)
	if !testing.expect(t, current && currency_failure == {} && trace.ticks > 2) do return
	currency_ticks := trace.ticks
	trace = {}
	progress = read_progress_begin({&trace, stage_read_tick})
	creation, failure := load_stage_metadata_checked(&f.workspace, f.pin, &io)
	if !testing.expect(t, creation == legacy && failure == {} && trace.ticks > 2 * currency_ticks + 2) do return

	// Each currency check ends with two held-stat ticks, and the load then
	// ends with two decode ticks. Inject the close and ACL-release error
	// values at the last component's named-stat completion, before the
	// final held stat. The actual descriptor releases still run.
	for cut in ([?]int{currency_ticks - 2, trace.ticks - 4}) {
		for cleanup in ([?]dd.Error{.None, .IO, .Recovery_Required}) {
			for primary in ([?]dd.Error{.Timeout, .None}) {
				if primary == .None && cleanup == .None do continue
				row_io: Read_IO_Check
				fault := Stage_Read_Currency_Fault{io = &row_io, cut = cut, primary = primary, cleanup = cleanup}
				row_progress := read_progress_begin({&fault, stage_read_currency_fault_tick})
				row_io.progress = &row_progress
				rejected, result := load_stage_metadata_checked(&f.workspace, f.pin, &row_io)
				expected := Read_IO_Failure{primary, cleanup}
				testing.expect_value(t, rejected, Stage_Creation{})
				testing.expect_value(t, result, expected)
				testing.expect_value(t, fault.ticks, cut)
				_, result = load_stage_metadata_checked(&f.workspace, f.pin, &row_io)
				testing.expect_value(t, result, expected)
				testing.expect_value(t, fault.ticks, cut)
			}
		}
	}
	testing.expect(t, directory_current(store))

	// A stale store still maps to Identity on the legacy path with nil cleanup.
	saved := store.id
	store.id.inode += 1
	legacy, legacy_error = load_stage_metadata(&f.workspace, f.pin, nil)
	store.id = saved
	testing.expect_value(t, legacy, Stage_Creation{})
	testing.expect_value(t, legacy_error, dd.Error.Identity)
}

@(private = "file")
Stage_Read_Name_Loss :: struct {
	parent: posix.FD,
	leaf: cstring,
	ticks, remove_at: int,
	removed: bool,
}

@(private = "file")
stage_read_remove_before_recheck :: proc(data: rawptr, _: u64, _: bool) -> dd.Error {
	loss := cast(^Stage_Read_Name_Loss)data
	loss.ticks += 1
	if loss.ticks == loss.remove_at {
		loss.removed = posix.unlinkat(loss.parent, loss.leaf, {}) == .OK
	}
	// If final name loss is ignored, the next tick exposes that error.
	return .Cancelled if loss.ticks > loss.remove_at else .None
}

@(test)
stage_metadata_checked_final_named_loss_precedes_veto :: proc(t: ^testing.T) {
	f: Stage_Read_Fixture
	defer stage_read_fixture_destroy(t, &f)
	if !stage_read_fixture(t, &f) do return
	d := &f.workspace.directory
	root := posix.openat(d.fd, dd.BUNDLE_NAME, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, root >= 0) do return
	defer testing.expect_value(t, posix.close(root), posix.result.OK)
	contents := posix.openat(root, "Contents", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, contents >= 0) do return
	defer testing.expect_value(t, posix.close(contents), posix.result.OK)

	member :: 1 // Info.plist, the first file reached by the recursive walk.
	part := install_layout[member]
	trace: Stage_Read_Trace
	progress := read_progress_begin({&trace, stage_read_tick})
	io := Read_IO_Check{progress = &progress}
	fd, node, opened := open_install_node_checked(contents, part.name, part.mode, d.id.device, &io)
	if !testing.expect(t, fd >= 0) do return
	closed := close_install_read_checked(fd, &io)
	if !testing.expect(t, opened == {} && closed == {} && stage_metadata_matches(node, f.creation.nodes[member+1])) do return

	// Let the open and pin comparison pass, then unlink at the first tick
	// of the final name check while the verifier still holds the file.
	loss := Stage_Read_Name_Loss{parent = contents, leaf = part.name, remove_at = trace.ticks + 1}
	loss_progress := read_progress_begin({&loss, stage_read_remove_before_recheck})
	loss_io := Read_IO_Check{progress = &loss_progress}
	failure := verify_stage_node_checked(contents, part.name, part.mode, d.id.device, &f.creation, member, &loss_io)
	testing.expect(t, loss.removed)
	testing.expect_value(t, failure, Read_IO_Failure{primary = .Identity})
	testing.expect_value(t, loss.ticks, loss.remove_at)
	testing.expect_value(t, verify_stage_tree_checked(d.fd, dd.BUNDLE_NAME, d.id.device, &f.creation, &loss_io), failure)
	testing.expect_value(t, loss.ticks, loss.remove_at)
}
