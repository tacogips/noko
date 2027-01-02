#+test

#+build darwin
package deliverylocal

import "core:sys/posix"
import "core:testing"
import dd ".."

@(private = "file")
Install_Read_Trace :: struct {
	ticks, units, deny_at, forced: int,
	deny_forced: bool,
}

@(private = "file")
install_read_test_tick :: proc(data: rawptr, units: u64, force: bool) -> dd.Error {
	trace := cast(^Install_Read_Trace)data
	trace.ticks += 1
	trace.units += int(units)
	if force do trace.forced += 1
	if trace.ticks == trace.deny_at || (force && trace.deny_forced) do return .Cancelled
	return .None
}

@(private = "file")
Install_Read_Probe :: enum { Short, EOF, Hard, Excess, Negative, Whole }

@(private = "file")
Install_Read_Script :: struct {
	t: ^testing.T,
	calls, initial_interrupts, later_interrupts, done: int,
	probe: Install_Read_Probe,
}

@(private = "file")
install_read_test_pread :: proc(data: rawptr, _: posix.FD, bytes: []u8, offset: u64) -> (int, posix.Errno) {
	script := cast(^Install_Read_Script)data
	script.calls += 1
	testing.expect_value(script.t, offset, 9 + u64(script.done))
	if script.calls <= script.initial_interrupts ||
	   (script.done == 1 && script.calls <= script.initial_interrupts + 1 + script.later_interrupts) {
		return -1, .EINTR
	}
	n := len(bytes)
	switch script.probe {
	case .Short: n = 1
	case .Whole:
		testing.expect(script.t, n <= READ_IO_BLOCK)
	case .EOF: return 0, .EINTR
	case .Hard: return -1, .EIO
	case .Excess: return n + 1, .NONE
	case .Negative: return -2, .EINTR
	}
	script.done += n
	return n, .NONE
}

@(test)
read_install_interrupt_budget_and_fault_cut :: proc(t: ^testing.T) {
	bytes: [2]u8
	for checked in ([2]bool{false, true}) {
		for initial in ([]int{0, 15, 16, 17}) {
			trace := Install_Read_Trace{}
			progress := read_progress_begin({&trace, install_read_test_tick})
			io := Read_IO_Check{progress = &progress}
			script := Install_Read_Script{t = t, initial_interrupts = initial, later_interrupts = 15}
			err: dd.Error
			if checked {
				err = read_install_impl(0, bytes[:], 9, &io, &script, true, install_read_test_pread)
			} else {
				err = read_install_impl(0, bytes[:], 9, nil, &script, false, install_read_test_pread)
			}
			if initial >= 16 {
				testing.expect_value(t, err, dd.Error.IO)
				testing.expect_value(t, script.calls, 16)
				if checked do testing.expect_value(t, trace.ticks, 31)
			} else {
				testing.expect_value(t, err, dd.Error.None)
				testing.expect_value(t, script.calls, initial + 17)
				if checked do testing.expect_value(t, trace.ticks, 2 * script.calls)
			}
		}
	}
	for cut in 1..=8 {
		trace := Install_Read_Trace{deny_at = cut}
		progress := read_progress_begin({&trace, install_read_test_tick})
		io := Read_IO_Check{progress = &progress}
		script := Install_Read_Script{t = t, initial_interrupts = 1, later_interrupts = 1}
		err := read_install_impl(0, bytes[:], 9, &io, &script, true, install_read_test_pread)
		testing.expect_value(t, err, dd.Error.Cancelled)
		testing.expect_value(t, trace.ticks, cut)
		testing.expect_value(t, script.calls, cut / 2)
	}
	for probe in ([]Install_Read_Probe{.EOF, .Hard, .Excess, .Negative}) {
		trace := Install_Read_Trace{deny_at = 2}
		progress := read_progress_begin({&trace, install_read_test_tick})
		io := Read_IO_Check{progress = &progress}
		script := Install_Read_Script{t = t, probe = probe}
		err := read_install_impl(0, bytes[:], 9, &io, &script, true, install_read_test_pread)
		testing.expect_value(t, err, dd.Error.IO)
		testing.expect_value(t, trace.ticks, 1)
		testing.expect_value(t, script.calls, 1)
	}
}

@(test)
read_install_large_pass_and_offset_bound :: proc(t: ^testing.T) {
	bytes, allocation := make([]u8, READ_IO_POLL_BYTES + 1)
	if !testing.expect(t, allocation == nil) do return
	defer delete(bytes)
	trace := Install_Read_Trace{deny_forced = true}
	progress := read_progress_begin({&trace, install_read_test_tick})
	io := Read_IO_Check{progress = &progress}
	script := Install_Read_Script{t = t, probe = .Whole}
	err := read_install_impl(0, bytes, 9, &io, &script, true, install_read_test_pread)
	testing.expect_value(t, err, dd.Error.Cancelled)
	testing.expect_value(t, script.done, READ_IO_POLL_BYTES)
	testing.expect_value(t, script.calls, READ_IO_POLL_BYTES / READ_IO_BLOCK)
	testing.expect_value(t, trace.forced, 1)
	trace = {}
	progress = read_progress_begin({&trace, install_read_test_tick})
	failure := read_install_checked(0, bytes, u64(max(i64)), &io)
	testing.expect_value(t, failure, Read_IO_Failure{primary = .Bounds})
	testing.expect_value(t, trace.ticks, 0)
}

@(private = "file")
Install_Name_Script :: struct {
	names: []string,
	why: posix.Errno,
	calls: int,
	entry: posix.dirent,
	malformed: bool,
}

@(private = "file")
install_read_test_next :: proc(data: rawptr, _: posix.DIR) -> (^posix.dirent, posix.Errno) {
	script := cast(^Install_Name_Script)data
	i := script.calls
	script.calls += 1
	if i == len(script.names) do return nil, script.why
	name := script.names[i]
	script.entry = {}
	copy(script.entry.d_name[:], transmute([]u8)name)
	script.entry.d_namelen = u16(len(name))
	script.entry.d_reclen = u16(int(offset_of(posix.dirent, d_name)) + len(name) + 1)
	if script.malformed do script.entry.d_reclen -= 1
	return &script.entry, .NONE
}

@(test)
read_install_listing_entries_and_terminal_faults :: proc(t: ^testing.T) {
	permitted := [4]cstring{"leaf", nil, "folder", nil}
	names := []string{"folder", ".", "leaf", ".."}
	for cut in 0..=10 {
		trace := Install_Read_Trace{deny_at = cut}
		progress := read_progress_begin({&trace, install_read_test_tick})
		io := Read_IO_Check{progress = &progress}
		script := Install_Name_Script{names = names}
		mask, err := collect_install_names(nil, permitted[:], &io, &script, true, install_read_test_next)
		if cut == 0 {
			testing.expect_value(t, err, dd.Error.None)
			testing.expect_value(t, mask, u16(5))
			testing.expect_value(t, trace.units, 5)
		} else {
			testing.expect_value(t, err, dd.Error.Cancelled)
			testing.expect_value(t, mask, u16(0))
			testing.expect_value(t, trace.ticks, cut)
			testing.expect_value(t, script.calls, cut / 2)
		}
	}
	cases := [?]struct {
		names: []string,
		why: posix.Errno,
		ticks: int,
		error: dd.Error,
		malformed: bool,
	}{
		{[]string{"leaf", "leaf"}, .NONE, 3, .Membership, false},
		{[]string{".", "."}, .NONE, 3, .Membership, false},
		{[]string{"other"}, .NONE, 1, .Membership, false},
		{[]string{"le/af"}, .NONE, 1, .Membership, false},
		{[]string{"leaf\x00tail"}, .NONE, 1, .Membership, false},
		{[]string{"leaf"}, .NONE, 1, .Membership, true},
		{[]string{"leaf"}, .EINTR, 3, .IO, false},
		{[]string{"leaf"}, .EIO, 3, .IO, false},
	}
	for test in cases {
		trace := Install_Read_Trace{deny_at = test.ticks + 1}
		progress := read_progress_begin({&trace, install_read_test_tick})
		io := Read_IO_Check{progress = &progress}
		script := Install_Name_Script{names = test.names, why = test.why, malformed = test.malformed}
		_, err := collect_install_names(nil, permitted[:], &io, &script, true, install_read_test_next)
		testing.expect_value(t, err, test.error)
		testing.expect_value(t, trace.ticks, test.ticks)
	}
	trace := Install_Read_Trace{}
	progress := read_progress_begin({&trace, install_read_test_tick})
	io := Read_IO_Check{progress = &progress}
	too_many: [17]cstring
	oversize_mask, failure := list_install_checked(0, too_many[:], &io)
	testing.expect_value(t, oversize_mask, u16(0))
	testing.expect_value(t, failure, Read_IO_Failure{primary = .Bounds})
	testing.expect_value(t, trace.ticks, 0)
	legacy := Install_Name_Script{names = []string{".", ".", "folder"}, why = .EINTR}
	mask, err := collect_install_names(nil, permitted[:], nil, &legacy, false, install_read_test_next)
	testing.expect_value(t, mask, u16(4))
	testing.expect_value(t, err, dd.Error.IO)
	testing.expect_value(t, legacy.calls, 4)
}

@(private = "file")
Install_Metadata_Script :: struct {
	calls, fail_at: int,
	present, drift: bool,
}

@(private = "file")
install_read_test_xlist :: proc(data: rawptr, _: posix.FD, bytes: []u8) -> int {
	script := cast(^Install_Metadata_Script)data
	script.calls += 1
	if script.calls == script.fail_at do return -1
	if !script.present do return 0
	if len(bytes) != 0 do copy(bytes, transmute([]u8)string(PROVENANCE_NAME))
	return len(PROVENANCE_NAME)
}

@(private = "file")
install_read_test_xget :: proc(data: rawptr, _: posix.FD, bytes: []u8) -> (int, i32) {
	script := cast(^Install_Metadata_Script)data
	script.calls += 1
	if script.calls == script.fail_at do return -1, 0
	if !script.present do return -1, DARWIN_ENOATTR
	if len(bytes) != 0 do bytes[0] = 2 if script.drift && script.calls > 5 else 1
	return 1, 0
}

@(test)
read_install_metadata_preserves_stamp_and_first_fault :: proc(t: ^testing.T) {
	for present in ([2]bool{false, true}) {
		calls := 10 if present else 6
		script := Install_Metadata_Script{present = present}
		reader := Metadata_Reader{&script, install_read_test_xlist, install_read_test_xget}
		legacy := observe_provenance(reader, 0, true)
		if !testing.expect(t, legacy != {}) do return
		for cut in 0..=2*calls {
			script = {present = present}
			trace := Install_Read_Trace{deny_at = cut}
			progress := read_progress_begin({&trace, install_read_test_tick})
			io := Read_IO_Check{progress = &progress}
			stamp := observe_install_provenance_checked(reader, 0, &io)
			if cut == 0 {
				testing.expect_value(t, stamp, legacy)
				testing.expect_value(t, script.calls, calls)
				testing.expect_value(t, trace.ticks, 2*calls)
			} else {
				testing.expect_value(t, stamp, Metadata_Stamp{})
				testing.expect_value(t, read_io_failure(&io), Read_IO_Failure{primary = .Cancelled})
				testing.expect_value(t, script.calls, cut / 2)
				testing.expect_value(t, trace.ticks, cut)
			}
		}
		for fail_at in 1..=calls {
			script = {present = present, fail_at = fail_at}
			trace := Install_Read_Trace{deny_at = 2*fail_at}
			progress := read_progress_begin({&trace, install_read_test_tick})
			io := Read_IO_Check{progress = &progress}
			stamp := observe_install_provenance_checked(reader, 0, &io)
			testing.expect_value(t, stamp, Metadata_Stamp{})
			testing.expect_value(t, read_io_failure(&io), Read_IO_Failure{primary = .Identity})
			testing.expect_value(t, script.calls, fail_at)
			testing.expect_value(t, trace.ticks, 2*fail_at-1)
		}
	}
	script := Install_Metadata_Script{present = true, drift = true}
	trace := Install_Read_Trace{deny_at = 20}
	progress := read_progress_begin({&trace, install_read_test_tick})
	io := Read_IO_Check{progress = &progress}
	stamp := observe_install_provenance_checked({&script, install_read_test_xlist, install_read_test_xget}, 0, &io)
	testing.expect_value(t, stamp, Metadata_Stamp{})
	testing.expect_value(t, read_io_failure(&io), Read_IO_Failure{primary = .Identity})
	testing.expect_value(t, trace.ticks, 19)
}

@(test)
read_install_native_independent_listing_open_verify_and_close :: proc(t: ^testing.T) {
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil, "Use the coordinator's private TMPDIR") do return
	base := string(tmp)
	path: [1024]u8
	suffix :: "/noko install read.XXXXXXXX"
	if !testing.expect(t, len(base) + len(suffix) < len(path)) do return
	copy(path[:], base)
	copy(path[len(base):], suffix)
	dir_path := posix.mkdtemp(raw_data(path[:]))
	if !testing.expect(t, dir_path != nil) do return
	defer testing.expect_value(t, posix.rmdir(dir_path), posix.result.OK)
	dir := posix.open(dir_path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, dir >= 0) do return
	defer testing.expect_value(t, posix.close(dir), posix.result.OK)
	fd := posix.openat(dir, "leaf", {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, file_mode(0o600))
	if !testing.expect(t, fd >= 0) do return
	defer testing.expect_value(t, posix.unlinkat(dir, "leaf", {}), posix.result.OK)
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)
	if !testing.expect_value(t, posix.fchmod(fd, file_mode(0o600)), posix.result.OK) do return
	content := [3]u8{4, 7, 9}
	if !testing.expect_value(t, posix.pwrite(fd, raw_data(content[:]), 3, 0), 3) do return
	if !testing.expect_value(t, posix.lseek(fd, 1, .SET), 1) do return
	st, found, named_err := named_install(dir, "leaf")
	if !testing.expect(t, found && named_err == .None) do return
	device := identity(st).device
	mode :: FILE_MODE | 0o600
	permitted := [2]cstring{nil, "leaf"}
	cleanup: dd.Error
	mask, listed := list_install(dir, permitted[:], &cleanup)
	testing.expect(t, mask == 2 && listed == .None && cleanup == .None)
	listing_cuts := 0
	for cut := 0; cut <= listing_cuts; cut += 1 {
		trace := Install_Read_Trace{deny_at = cut}
		progress := read_progress_begin({&trace, install_read_test_tick})
		io := Read_IO_Check{progress = &progress}
		checked_mask, failure := list_install_checked(dir, permitted[:], &io)
		if cut == 0 {
			testing.expect_value(t, failure, Read_IO_Failure{})
			testing.expect_value(t, checked_mask, mask)
			listing_cuts = trace.ticks
			if !testing.expect(t, listing_cuts >= 10) do return
		} else {
			testing.expect_value(t, failure, Read_IO_Failure{primary = .Cancelled})
			testing.expect_value(t, checked_mask, u16(0))
			testing.expect_value(t, trace.ticks, cut)
		}
	}
	legacy, valid := verify_install_node(dir, "leaf", fd, mode, device)
	if !testing.expect(t, valid) do return
	cuts := 0
	for cut := 0; cut <= cuts; cut += 1 {
		trace := Install_Read_Trace{deny_at = cut}
		progress := read_progress_begin({&trace, install_read_test_tick})
		io := Read_IO_Check{progress = &progress}
		held, node, failure := open_install_node_checked(dir, "leaf", mode, device, &io)
		if cut == 0 {
			if held < 0 {
				testing.expect(t, false, "Checked open of the legacy fixture failed")
				return
			}
			cuts = trace.ticks
			testing.expect_value(t, failure, Read_IO_Failure{})
			testing.expect(t, same_node(legacy, node))
			last, verified := verify_install_node_checked(dir, "leaf", held, mode, device, &io)
			testing.expect_value(t, verified, Read_IO_Failure{})
			testing.expect(t, same_node(last, node))
		} else {
			testing.expect_value(t, failure, Read_IO_Failure{primary = .Cancelled})
			testing.expect_value(t, held, posix.FD(-1))
			testing.expect_value(t, trace.ticks, cut)
		}
		testing.expect_value(t, close_install_read_checked(held, &io), failure)
	}
	trace := Install_Read_Trace{}
	progress := read_progress_begin({&trace, install_read_test_tick})
	io := Read_IO_Check{progress = &progress}
	_, present, failure := named_install_checked(dir, "missing", &io)
	testing.expect(t, !present)
	testing.expect_value(t, failure, Read_IO_Failure{})
	want: [3]u8
	got: [3]u8
	testing.expect(t, read_install(fd, want[:], 0))
	testing.expect_value(t, read_install_checked(fd, got[:], 0, &io), Read_IO_Failure{})
	testing.expect(t, got == want && got == content)
	testing.expect_value(t, posix.lseek(fd, 0, .CUR), 1)
}

@(test)
read_install_close_latches_independent_failure :: proc(t: ^testing.T) {
	testing.expect_value(t, close_install_read_checked(posix.FD(max(i32)), nil), Read_IO_Failure{.Invalid, .IO})
	for primary in ([]dd.Error{.None, .Cancelled}) {
		// A descriptor at the maximum c_int value cannot be allocated on Darwin.
		trace := Install_Read_Trace{}
		progress := read_progress_begin({&trace, install_read_test_tick})
		progress.primary = primary
		io := Read_IO_Check{progress = &progress}
		failure := close_install_read_checked(posix.FD(max(i32)), &io)
		testing.expect_value(t, failure, Read_IO_Failure{primary, .IO})
		_, found, after := named_install_checked(0, "leaf", &io)
		testing.expect(t, !found)
		testing.expect_value(t, after, failure)
		testing.expect_value(t, trace.ticks, 0)
	}
}
