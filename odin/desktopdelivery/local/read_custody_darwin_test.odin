#+test

#+build darwin
package deliverylocal

import "core:os"
import "core:sys/posix"
import "core:testing"
import dd ".."

@(private = "file")
Custody_Test_Slot :: enum { Workspace, Owner, Source, Toolchain, Install }

@(private = "file")
CUSTODY_TEST_LEAF :: [Custody_Test_Slot]cstring{
	.Workspace = "workspace", .Owner = "owner", .Source = "source tree",
	.Toolchain = "toolchain", .Install = "install",
}

@(private = "file")
Custody_Test_Fixture :: struct {
	path: string,
	parent: posix.FD,
	created: [Custody_Test_Slot]bool,
	roots: [Custody_Test_Slot]Workspace,
	install: Root,
	expected: Release_Source_Expected,
}

@(private = "file")
custody_test_open_root :: proc(t: ^testing.T, f: ^Custody_Test_Fixture, slot: Custody_Test_Slot) -> bool {
	leaves := CUSTODY_TEST_LEAF
	leaf := leaves[slot]
	if !testing.expect_value(t, posix.mkdirat(f.parent, leaf, file_mode(0o700)), posix.result.OK) do return false
	f.created[slot] = true
	fd := posix.openat(f.parent, leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, fd >= 0) do return false
	defer testing.expect_value(t, close_fd(fd), dd.Error.None)
	s: posix.stat_t
	if !testing.expect_value(t, posix.fchmod(fd, file_mode(0o700)), posix.result.OK) ||
	   !testing.expect_value(t, posix.fstat(fd, &s), posix.result.OK) {
		return false
	}
	err: dd.Error
	if slot == .Install {
		f.install, err = root_open(fd, identity(s), &f.roots[.Workspace])
	} else {
		f.roots[slot], err = workspace_open(fd, identity(s))
	}
	return testing.expect_value(t, err, dd.Error.None)
}

@(private = "file")
custody_test_root :: proc(f: ^Custody_Test_Fixture, slot: Custody_Test_Slot) -> Release_Source_Root {
	d := &f.roots[slot].directory
	return {d.id, string(d.path[:d.length])}
}

@(private = "file")
custody_test_open :: proc(t: ^testing.T, f: ^Custody_Test_Fixture) -> bool {
	f.parent = -1
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil, "Use the coordinator's private TMPDIR") do return false
	path, made := os.make_directory_temp(string(tmp), "noko read custody-", context.allocator)
	if !testing.expect_value(t, made, nil) do return false
	f.path = path
	file, opened := os.open(path)
	if !testing.expect_value(t, opened, nil) do return false
	f.parent = posix.FD(posix.fcntl(posix.FD(os.fd(file)), .DUPFD_CLOEXEC, i32(6)))
	if !testing.expect_value(t, os.close(file), nil) || !testing.expect(t, f.parent >= 0) do return false
	for slot in Custody_Test_Slot {
		if !custody_test_open_root(t, f, slot) do return false
	}
	f.expected.workspace = custody_test_root(f, .Workspace)
	f.expected.metadata_owner = custody_test_root(f, .Owner)
	f.expected.source = custody_test_root(f, .Source)
	f.expected.toolchain = custody_test_root(f, .Toolchain)
	return testing.expect_value(t, workspace_bind_stage_metadata(&f.roots[.Workspace], &f.roots[.Owner]), dd.Error.None)
}

@(private = "file")
custody_test_destroy :: proc(t: ^testing.T, f: ^Custody_Test_Fixture) {
	testing.expect_value(t, root_close(&f.install), dd.Error.None)
	for &workspace in f.roots do testing.expect_value(t, workspace_close(&workspace), dd.Error.None)
	leaves := CUSTODY_TEST_LEAF
	for made, slot in f.created {
		if made do testing.expect_value(t, posix.unlinkat(f.parent, leaves[slot], {.REMOVEDIR}), posix.result.OK)
	}
	testing.expect_value(t, close_fd(f.parent), dd.Error.None)
	if f.path != "" {
		testing.expect_value(t, os.remove(f.path), nil)
		delete(f.path)
	}
}

@(private = "file")
Custody_Test_Trace :: struct {
	calls, units, forced, stop_at: int,
	last_units: u64,
	flock_attempts, last_forced_attempt: int,
	stop_forced: bool,
}

@(private = "file")
custody_test_tick :: proc(data: rawptr, units: u64, force: bool) -> dd.Error {
	trace := cast(^Custody_Test_Trace)data
	trace.calls += 1
	trace.units += int(units)
	trace.last_units = units
	if force {
		trace.forced += 1
		trace.last_forced_attempt = trace.flock_attempts
	}
	if trace.calls == trace.stop_at || (force && trace.stop_forced) do return .Timeout
	return .None
}

@(private = "file")
custody_test_bind :: proc(trace: ^Custody_Test_Trace, progress: ^Read_Progress_Check) -> Read_IO_Check {
	// lifetime: trace and progress belong to the calling test through unwind.
	progress^ = read_progress_begin({trace, custody_test_tick})
	return {progress = progress}
}

@(test)
read_custody_descriptors_and_every_workspace_cut :: proc(t: ^testing.T) {
	f: Custody_Test_Fixture
	defer custody_test_destroy(t, &f)
	if !custody_test_open(t, &f) do return
	w := &f.roots[.Workspace]
	trace: Custody_Test_Trace
	progress: Read_Progress_Check
	io := custody_test_bind(&trace, &progress)
	legacy_fd, legacy_id, legacy_err := workspace_descriptor(w)
	fd, id, failure := workspace_descriptor_checked(w, &io)
	if !testing.expect(t, failure == {} && legacy_err == .None && fd == legacy_fd && id == legacy_id) do return
	cuts := trace.calls
	testing.expect(t, cuts > 10 && trace.units*2 == cuts && trace.forced == 0)
	rfd, rid, rerr := root_descriptor(&f.install)
	held, root_id, root_failure := root_descriptor_checked(&f.install, &io)
	testing.expect(t, root_failure == {} && rerr == .None && held == rfd && root_id == rid)
	current, dir_failure := directory_current_checked(&w.directory, &io)
	testing.expect(t, current && dir_failure == {})
	path, length, path_failure := fd_path_checked(fd, &io)
	testing.expect(t, path_failure == {} && string(path[:length]) == f.expected.workspace.path)

	for cut in 1..=cuts {
		trace = {stop_at = cut}
		io = custody_test_bind(&trace, &progress)
		borrow, denied_id, denied := workspace_descriptor_checked(w, &io)
		testing.expect(t, borrow == -1 && denied_id == {} && denied == {.Timeout, .None})
		testing.expect_value(t, trace.calls, cut)
		// The latch is shared with subsequent primitives and the borrow stays live.
		_, _, stopped := root_descriptor_checked(&f.install, &io)
		testing.expect_value(t, stopped, denied)
		testing.expect_value(t, trace.calls, cut)
		testing.expect(t, posix.fcntl(fd, .GETFD) >= 0)
	}
}

@(test)
read_custody_paths_reject_independent_identity_spelling_and_mode_failures :: proc(t: ^testing.T) {
	f: Custody_Test_Fixture
	defer custody_test_destroy(t, &f)
	if !custody_test_open(t, &f) do return
	trace: Custody_Test_Trace
	progress: Read_Progress_Check
	io := custody_test_bind(&trace, &progress)
	source := f.expected.source
	ok, failure := pin_named_path_checked(source.path, source.id, &io)
	if !testing.expect(t, ok && failure == {}) do return
	good := trace.calls

	trace = {stop_at = good}
	io = custody_test_bind(&trace, &progress)
	ok, failure = pin_named_path_checked(source.path, f.expected.toolchain.id, &io)
	testing.expect(t, !ok && failure == {.Identity, .None})
	testing.expect_value(t, trace.calls, good-1)

	trace = {stop_at = 2}
	io = custody_test_bind(&trace, &progress)
	path, n, bad_fd := fd_path_checked(-1, &io)
	testing.expect(t, path == {} && n == 0 && bad_fd == {.Identity, .None})
	testing.expect_value(t, trace.calls, 1)

	// Replace an ancestor of a real held directory with an alias to it.
	source_fd := f.roots[.Source].directory.fd
	if !testing.expect_value(t, posix.mkdirat(source_fd, "nested", file_mode(0o700)), posix.result.OK) do return
	defer testing.expect_value(t, posix.unlinkat(source_fd, "nested", {.REMOVEDIR}), posix.result.OK)
	nested := posix.openat(source_fd, "nested", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	defer testing.expect_value(t, close_fd(nested), dd.Error.None)
	if !testing.expect(t, nested >= 0) do return
	nested_path: [PATH_CAP]u8
	nested_length := fd_path(nested, &nested_path)
	nested_stat: posix.stat_t
	if !testing.expect(t, nested_length > 0 && posix.fstat(nested, &nested_stat) == .OK) do return
	leaf := CUSTODY_TEST_LEAF[.Source]
	if !testing.expect_value(t, posix.renameat(f.parent, leaf, f.parent, "parked source"), posix.result.OK) do return
	defer testing.expect_value(t, posix.renameat(f.parent, "parked source", f.parent, leaf), posix.result.OK)
	if !testing.expect_value(t, posix.symlinkat("parked source", f.parent, leaf), posix.result.OK) do return
	defer testing.expect_value(t, posix.unlinkat(f.parent, leaf, {}), posix.result.OK)
	trace = {}
	io = custody_test_bind(&trace, &progress)
	ok, failure = pin_named_path_checked(string(nested_path[:nested_length]), identity(nested_stat), &io)
	testing.expect(t, !ok && failure == {.Identity, .None} && trace.last_units == 1)
	alias_cut := trace.calls
	_, _, stopped := workspace_descriptor_checked(&f.roots[.Workspace], &io)
	testing.expect_value(t, stopped, failure)
	testing.expect_value(t, trace.calls, alias_cut)

	w := &f.roots[.Workspace]
	{
		original := w.directory.path[1]
		w.directory.path[1] = 0
		defer w.directory.path[1] = original
		trace = {}
		io = custody_test_bind(&trace, &progress)
		fd, id, spelling := workspace_descriptor_checked(w, &io)
		testing.expect(t, fd == -1 && id == {} && spelling == {.Identity, .None})
		testing.expect_value(t, trace.last_units, u64(1))
	}
	if !testing.expect_value(t, posix.fchmod(w.directory.fd, file_mode(0o755)), posix.result.OK) do return
	defer testing.expect_value(t, posix.fchmod(w.directory.fd, file_mode(0o700)), posix.result.OK)
	trace = {stop_at = 2}
	io = custody_test_bind(&trace, &progress)
	fd, id, mode_failure := workspace_descriptor_checked(w, &io)
	testing.expect(t, fd == -1 && id == {} && mode_failure == {.Identity, .None})
	testing.expect_value(t, trace.calls, 1)
}

@(test)
read_custody_work_lock_native_busy_and_every_cut :: proc(t: ^testing.T) {
	f: Custody_Test_Fixture
	defer custody_test_destroy(t, &f)
	if !custody_test_open(t, &f) do return
	w := &f.roots[.Workspace]
	trace: Custody_Test_Trace
	progress: Read_Progress_Check
	io := custody_test_bind(&trace, &progress)
	lock, acquired := work_lock_checked(w, &io)
	if !testing.expect(t, acquired == {} && lock >= 0 && lock != w.directory.fd) {
		testing.expect_value(t, close_fd(lock), dd.Error.None)
		return
	}
	cuts := trace.calls
	{
		defer testing.expect_value(t, close_fd(lock), dd.Error.None)
		trace = {stop_at = cuts}
		io = custody_test_bind(&trace, &progress)
		busy_fd, busy := work_lock_checked(w, &io)
		testing.expect(t, busy_fd == -1 && busy == {.Busy, .None})
		testing.expect_value(t, close_fd(busy_fd), dd.Error.None)
		testing.expect_value(t, trace.calls, cuts-1)
	}
	for cut in 1..=cuts {
		trace = {stop_at = cut}
		io = custody_test_bind(&trace, &progress)
		refused, failure := work_lock_checked(w, &io)
		testing.expect(t, refused == -1 && failure == {.Timeout, .None})
		testing.expect_value(t, close_fd(refused), dd.Error.None)
		testing.expect_value(t, trace.calls, cut)
		// A veto after successful flock must release the acquired lock too.
		reopened, err := work_lock(w)
		testing.expect(t, reopened >= 0 && err == .None)
		testing.expect_value(t, close_fd(reopened), dd.Error.None)
	}
}

@(test)
read_custody_native_owner_probe_and_every_cut :: proc(t: ^testing.T) {
	f: Custody_Test_Fixture
	defer custody_test_destroy(t, &f)
	if !custody_test_open(t, &f) do return
	w, owner := &f.roots[.Workspace], &f.roots[.Owner]
	lock, locked := work_lock(w)
	defer testing.expect_value(t, close_fd(lock), dd.Error.None)
	if !testing.expect_value(t, locked, dd.Error.None) do return
	store := &owner.directory
	trace: Custody_Test_Trace
	progress: Read_Progress_Check
	io := custody_test_bind(&trace, &progress)
	unowned := release_custody_checked(w, store, &f.expected, &io)
	testing.expect_value(t, unowned, Read_IO_Failure{.Authority, .None})
	before_return := trace.calls
	testing.expect_value(t, trace.last_units, u64(1))

	lease, leased := work_lock(owner)
	defer testing.expect_value(t, close_fd(lease), dd.Error.None)
	if !testing.expect_value(t, leased, dd.Error.None) do return
	trace = {}
	io = custody_test_bind(&trace, &progress)
	testing.expect_value(t, release_custody_checked(w, store, &f.expected, &io), Read_IO_Failure{})
	cuts := trace.calls
	testing.expect_value(t, cuts, before_return+1)
	for cut in 1..=cuts {
		trace = {stop_at = cut}
		io = custody_test_bind(&trace, &progress)
		testing.expect_value(t, release_custody_checked(w, store, &f.expected, &io), Read_IO_Failure{.Timeout, .None})
		testing.expect_value(t, trace.calls, cut)
	}
	// Both inherited pins remain borrowed and the owner lease still excludes a
	// new open. A dup-based probe or an explicit unlock could lose that lease.
	busy, busy_err := work_lock(owner)
	testing.expect(t, busy == -1 && busy_err == .Busy)
	testing.expect_value(t, close_fd(busy), dd.Error.None)
	trace = {}
	io = custody_test_bind(&trace, &progress)
	testing.expect_value(t, release_custody_checked(w, store, &f.expected, &io), Read_IO_Failure{})

	trace = {}
	io = custody_test_bind(&trace, &progress)
	wrong := f.expected
	wrong.toolchain.id = wrong.source.id
	testing.expect_value(t, release_custody_checked(w, store, &wrong, &io), Read_IO_Failure{.Identity, .None})
	testing.expect(t, trace.calls < before_return && trace.last_units == 1)
}

@(private = "file")
Custody_Test_Flock :: struct {
	trace: ^Custody_Test_Trace,
	interrupt: int,
	end_error: posix.Errno,
}

@(private = "file")
custody_test_flock :: proc(data: rawptr, fd: posix.FD) -> (bool, posix.Errno) {
	script := cast(^Custody_Test_Flock)data
	script.trace.flock_attempts += 1
	if script.trace.flock_attempts <= script.interrupt do return false, .EINTR
	if script.end_error != .NONE do return false, script.end_error
	return custody_flock_attempt(nil, fd)
}

@(private = "file")
custody_test_work_close_fault :: proc(fd: posix.FD) -> dd.Error {
	// Release the real fixture descriptor once and report a teardown fault.
	return first_error(close_fd(fd), .Recovery_Required)
}

@(private = "file")
custody_test_probe_close_fault :: proc(fd: posix.FD) -> dd.Error {
	return first_error(custody_probe_close(fd), .IO)
}

@(test)
read_custody_both_flock_contexts_force_retry_and_keep_primary :: proc(t: ^testing.T) {
	f: Custody_Test_Fixture
	defer custody_test_destroy(t, &f)
	if !custody_test_open(t, &f) do return
	w, owner := &f.roots[.Workspace], &f.roots[.Owner]
	lease, leased := work_lock(owner)
	defer testing.expect_value(t, close_fd(lease), dd.Error.None)
	if !testing.expect_value(t, leased, dd.Error.None) do return
	store := &owner.directory
	trace: Custody_Test_Trace
	progress: Read_Progress_Check
	for probe in ([?]bool{false, true}) {
		probe_work_lock := posix.FD(-1)
		defer testing.expect_value(t, close_fd(probe_work_lock), dd.Error.None)
		if probe {
			err: dd.Error
			probe_work_lock, err = work_lock(w)
			if !testing.expect_value(t, err, dd.Error.None) do return
		}
		for deny in ([?]bool{false, true}) {
			trace = {stop_forced = deny}
			io := custody_test_bind(&trace, &progress)
			script := Custody_Test_Flock{trace = &trace, interrupt = 32}
			if probe {
				release_custody_impl(w, store, &f.expected, nil, &io, &script, true, custody_test_flock, custody_probe_close)
			} else {
				lock, _ := work_lock_impl(w, &io, &script, true, custody_test_flock, close_fd)
				testing.expect(t, (lock < 0) == deny)
				testing.expect_value(t, close_fd(lock), dd.Error.None)
			}
			testing.expect_value(t, trace.forced, 1 if deny else 2)
			testing.expect_value(t, trace.flock_attempts, 16 if deny else 33)
			testing.expect_value(t, trace.last_forced_attempt, 16 if deny else 32)
			testing.expect_value(t, read_io_failure(&io), Read_IO_Failure{.Timeout if deny else .None, .None})
		}
		trace = {}
		io := custody_test_bind(&trace, &progress)
		script := Custody_Test_Flock{trace = &trace, end_error = .EIO}
		expected_cleanup: dd.Error
		if probe {
			release_custody_impl(w, store, &f.expected, nil, &io, &script, true, custody_test_flock, custody_test_probe_close_fault)
			expected_cleanup = .IO
		} else {
			lock, _ := work_lock_impl(w, &io, &script, true, custody_test_flock, custody_test_work_close_fault)
			testing.expect_value(t, lock, posix.FD(-1))
			expected_cleanup = .Recovery_Required
		}
		testing.expect_value(t, read_io_failure(&io), Read_IO_Failure{.IO, expected_cleanup})
		testing.expect_value(t, trace.flock_attempts, 1)
		testing.expect_value(t, trace.last_units, u64(1))

		// The failed attempt's pre-tick count also identifies the successful
		// native attempt's return tick. Refusal there precedes the close fault.
		return_tick := trace.calls + 1
		trace = {stop_at = return_tick}
		io = custody_test_bind(&trace, &progress)
		if probe {
			release_custody_impl(w, store, &f.expected, nil, &io, nil, true,
			                     custody_flock_attempt, custody_test_probe_close_fault)
		} else {
			lock, _ := work_lock_impl(w, &io, nil, true, custody_flock_attempt, custody_test_work_close_fault)
			testing.expect_value(t, lock, posix.FD(-1))
			testing.expect_value(t, close_fd(lock), dd.Error.None)
		}
		testing.expect_value(t, read_io_failure(&io), Read_IO_Failure{.Timeout, expected_cleanup})
		testing.expect_value(t, trace.calls, return_tick)
		if probe {
			trace = {}
			io = custody_test_bind(&trace, &progress)
			release_custody_impl(w, store, &f.expected, nil, &io, nil, true,
			                     custody_flock_attempt, custody_test_probe_close_fault)
			testing.expect_value(t, read_io_failure(&io), Read_IO_Failure{.None, .IO})
			testing.expect_value(t, trace.calls, return_tick)
			testing.expect_value(t, release_custody_checked(w, store, &f.expected, &io), Read_IO_Failure{.None, .IO})
			testing.expect_value(t, trace.calls, return_tick)
		}
	}

	// A cleanup-only failure blocks any new observations and stays separate.
	trace = {}
	io := custody_test_bind(&trace, &progress)
	io.cleanup = .IO
	fd, blocked := work_lock_checked(w, &io)
	testing.expect(t, fd == -1 && blocked == {.None, .IO})
	testing.expect_value(t, release_custody_checked(w, store, &f.expected, &io), blocked)
	testing.expect_value(t, trace.calls, 0)
	_, _, missing := workspace_descriptor_checked(w, nil)
	testing.expect_value(t, missing, Read_IO_Failure{.Invalid, .None})
}
