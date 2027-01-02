#+test

#+build darwin
package imagenative

import "core:slice"
import "core:sys/posix"
import "core:testing"
import dd "../../desktopdelivery"

@(private = "file")
Tree_Test_Pread :: struct {
	calls, interrupts, short: int,
	lengths: [24]int,
	offsets: [24]u64,
}

@(private = "file")
read_tree_test_short_pread :: proc(data: rawptr, fd: posix.FD, bytes: []u8, offset: u64) -> (int, posix.Errno) {
	s := (^Tree_Test_Pread)(data)
	at := s.calls
	s.calls += 1
	if at >= len(s.lengths) do return -1, .EIO
	s.lengths[at], s.offsets[at] = len(bytes), offset
	if at < s.interrupts do return -1, .EINTR
	if at == s.interrupts && s.short > 0 {
		return held_file_system_pread(nil, fd, bytes[:s.short], offset)
	}
	return held_file_system_pread(nil, fd, bytes, offset)
}

@(private = "file")
read_tree_test_impossible_pread :: proc(_: rawptr, _: posix.FD, bytes: []u8, _: u64) -> (int, posix.Errno) {
	return len(bytes) + 1, .NONE
}

@(test)
read_tree_native_match_bytes_short_retry_and_probe :: proc(t: ^testing.T) {
	f: Create_Test_Fixture
	opened := create_test_open(t, &f)
	defer create_test_close(t, &f)
	if !opened do return
	fd := posix.openat(f.parent, "payload", {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if !testing.expect(t, fd >= 0) do return
	defer testing.expect_value(t, posix.close(fd), .OK)

	block :: 16 * 1024
	expected: [block + 5]u8
	for &byte, i in expected do byte = u8(i % 251)
	if !testing.expect_value(t, posix.write(fd, raw_data(expected[:]), len(expected)), len(expected)) do return
	s: Create_Test_Script
	c: Read_Checks
	create_test_init(&f, &s, &c)
	script := Tree_Test_Pread{interrupts = 16, short = 7}
	// lifetime: the static test adapter logs to this script during the read.
	err := held_tree_match_bytes_impl(fd, expected[:], true, &c, read_tree_test_short_pread, &script)
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, s.polls, 1)
	testing.expect_value(t, script.calls, 19)
	testing.expect(t, slice.equal(script.lengths[15:19], []int{block, block, block - 2, 1}))
	testing.expect(t, slice.equal(script.offsets[15:19], []u64{0, 0, 7, block + 5}))
	testing.expect_value(t, posix.lseek(fd, 0, .CUR), posix.off_t(len(expected)))

	create_test_init(&f, &s, &c)
	s.poll_denial = true
	script = {interrupts = 16}
	testing.expect_value(t, held_tree_match_bytes_impl(fd, expected[:], true, &c, read_tree_test_short_pread, &script), dd.Error.Invalid)
	testing.expect_value(t, script.calls, 16)
	testing.expect_value(t, s.polls, 1)
	testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Authority, .None})

	create_test_init(&f, &s, &c)
	testing.expect_value(t, read_tree_match_bytes(&c, fd, expected[:]), dd.Error.None)
	testing.expect_value(t, c.units, u64(5))
	samples := s.samples
	for cut in 1..=samples {
		create_test_init(&f, &s, &c)
		s.stop_at = cut
		testing.expect_value(t, read_tree_match_bytes(&c, fd, expected[:]), dd.Error.Invalid)
		testing.expect_value(t, read_tree_match_bytes(&c, fd, expected[:]), dd.Error.Invalid)
		testing.expect_value(t, s.samples, cut)
		testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Authority, .None})
	}

	// Error results are classified before any return sample can veto them.
	create_test_init(&f, &s, &c)
	s.stop_at = 2
	testing.expect_value(t, read_tree_match_bytes(&c, -1, expected[:]), dd.Error.IO)
	testing.expect_value(t, s.samples, 1)
	testing.expect_value(t, s.latch, engine_ok())
	create_test_init(&f, &s, &c)
	s.stop_at = 4
	expected[0] ~= 1
	testing.expect_value(t, read_tree_match_bytes(&c, fd, expected[:]), dd.Error.Pin)
	testing.expect_value(t, s.samples, 3)
	expected[0] ~= 1
	create_test_init(&f, &s, &c)
	s.stop_at = 2
	testing.expect_value(t, held_tree_match_bytes_impl(fd, expected[:], true, &c, read_tree_test_impossible_pread), dd.Error.Bounds)
	testing.expect_value(t, s.samples, 1)
	for length in ([?]int{block, block + 6}) {
		create_test_init(&f, &s, &c)
		s.stop_at = 6 if length == block else 10
		extended: [block + 6]u8
		copy(extended[:], expected[:])
		testing.expect_value(t, read_tree_match_bytes(&c, fd, extended[:length]), dd.Error.Bounds)
		testing.expect_value(t, s.samples, s.stop_at - 1)
		testing.expect_value(t, s.latch, engine_ok())
	}
}

@(test)
read_tree_native_match_bytes_forces_continuing_pass :: proc(t: ^testing.T) {
	f: Create_Test_Fixture
	opened := create_test_open(t, &f)
	defer create_test_close(t, &f)
	if !opened do return
	fd := posix.openat(f.parent, "sparse", {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if !testing.expect(t, fd >= 0) do return
	defer testing.expect_value(t, posix.close(fd), .OK)
	length := int(READ_FILE_BYTE_LIMIT + 1)
	if !testing.expect_value(t, posix.ftruncate(fd, posix.off_t(length)), .OK) do return
	expected, allocated := make([]u8, length, context.allocator)
	if !testing.expect_value(t, allocated, nil) do return
	defer delete(expected, context.allocator)

	s: Create_Test_Script
	c: Read_Checks
	create_test_init(&f, &s, &c)
	s.poll_denial = true
	testing.expect_value(t, read_tree_match_bytes(&c, fd, expected), dd.Error.Invalid)
	testing.expect_value(t, s.polls, 1)
	testing.expect_value(t, c.units, u64(2 * READ_FILE_BYTE_LIMIT / (16 * 1024)))
	testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Authority, .None})
	create_test_init(&f, &s, &c)
	testing.expect_value(t, read_tree_match_bytes(&c, fd, expected), dd.Error.None)
	testing.expect_value(t, s.polls, 1)
	testing.expect_value(t, c.units, u64(3))
}

@(test)
read_tree_native_stat_open_and_mount_refusals :: proc(t: ^testing.T) {
	f: Create_Test_Fixture
	opened := create_test_open(t, &f)
	defer create_test_close(t, &f)
	if !opened do return
	s: Create_Test_Script
	c: Read_Checks
	owner := posix.geteuid()
	for cut in 0..=6 {
		create_test_init(&f, &s, &c)
		s.stop_at = cut
		node, result := read_tree_open_node(&c, f.root, "ancestor", true, 0o700, f.scope.root, owner, 0)
		testing.expect(t, !node.open)
		testing.expect_value(t, result.primary, dd.Error.Invalid if cut == 1 else dd.Error.Identity)
		testing.expect_value(t, s.samples, 1)

		st: posix.stat_t
		if !testing.expect_value(t, posix.fstat(f.ancestor, &st), .OK) do return
		create_test_init(&f, &s, &c)
		s.stop_at = cut
		node, result = read_tree_open_node(&c, f.root, "ancestor", true, 0o700, held_tree_identity(st).id, owner, 0)
		if node.open do testing.expect_value(t, posix.close(node.fd), .OK)
		testing.expect_value(t, node.open, cut == 0)
		testing.expect_value(t, result.primary, dd.Error.None if cut == 0 else dd.Error.Invalid)
		testing.expect_value(t, s.samples, 6 if cut == 0 else cut)
		testing.expect_value(t, c.stopped, cut != 0)
	}
	create_test_init(&f, &s, &c)
	s.stop_at = 2
	_, stat_err := read_tree_fd_stat(&c, -1)
	testing.expect_value(t, stat_err, dd.Error.IO)
	testing.expect_value(t, s.samples, 1)
	create_test_init(&f, &s, &c)
	s.stop_at = 2
	_, named_err := read_tree_named(&c, f.root, "missing")
	testing.expect_value(t, named_err, dd.Error.Membership)
	testing.expect_value(t, s.samples, 1)
	create_test_init(&f, &s, &c)
	s.stop_at = 2
	fd, failure := read_tree_open(&c, f.root, ".", true)
	if fd >= 0 do testing.expect_value(t, posix.close(fd), .OK)
	testing.expect_value(t, fd, posix.FD(-1))
	testing.expect_value(t, failure, Held_Tree_Failure{primary = .Invalid})
	create_test_init(&f, &s, &c)
	s.stop_at = 2
	testing.expect_value(t, read_tree_readonly(&c, f.root), dd.Error.Metadata)
	testing.expect_value(t, s.samples, 1)
	create_test_init(&f, &s, &c)
	testing.expect_value(t, read_tree_readonly(&c, -1), dd.Error.IO)
	testing.expect_value(t, s.samples, 1)
}

@(test)
read_tree_native_missing_and_stopped_checks_do_not_admit :: proc(t: ^testing.T) {
	f: Create_Test_Fixture
	opened := create_test_open(t, &f)
	defer create_test_close(t, &f)
	if !opened do return
	empty: Read_Checks
	fd, failure := read_tree_open(&empty, f.root, ".", true)
	if fd >= 0 do testing.expect_value(t, posix.close(fd), .OK)
	testing.expect_value(t, fd, posix.FD(-1))
	testing.expect_value(t, failure, Held_Tree_Failure{primary = .Invalid})
	testing.expect(t, empty.stopped)

	s: Create_Test_Script
	c: Read_Checks
	create_test_init(&f, &s, &c)
	named, err := read_tree_named(&c, f.root, "ancestor")
	testing.expect_value(t, err, dd.Error.None)
	held, stat := read_tree_fd_stat(&c, f.ancestor)
	testing.expect_value(t, stat, dd.Error.None)
	testing.expect(t, held_tree_stable(named, held))

	timeout := engine_refuse(.Timeout)
	s.latch = timeout
	samples := s.samples
	_, err = read_tree_named(&c, f.root, "ancestor")
	testing.expect_value(t, err, dd.Error.Invalid)
	testing.expect(t, c.stopped)
	testing.expect_value(t, s.latch, timeout)
	testing.expect_value(t, s.samples, samples)
	testing.expect_value(t, s.polls, 0)
}

@(private = "file")
read_tree_test_intr_statvfs :: proc "c"(_: posix.FD, _: ^posix.statvfs_t) -> posix.result {
	posix.set_errno(.EINTR)
	return .FAIL
}

@(private = "file")
read_tree_test_readonly_statvfs :: proc "c"(fd: posix.FD, out: ^posix.statvfs_t) -> posix.result {
	result := posix.fstatvfs(fd, out)
	if result == .OK do out.f_flag += {.RDONLY}
	return result
}

@(test)
read_tree_native_mount_flag_retry_and_stop :: proc(t: ^testing.T) {
	f: Create_Test_Fixture
	opened := create_test_open(t, &f)
	defer create_test_close(t, &f)
	if !opened do return
	s: Create_Test_Script
	c: Read_Checks
	for cut in 0..=2 {
		create_test_init(&f, &s, &c)
		s.stop_at = cut
		result := held_tree_readonly_impl(f.root, true, &c, read_tree_test_readonly_statvfs)
		testing.expect_value(t, result, dd.Error.None if cut == 0 else dd.Error.Invalid)
		testing.expect_value(t, s.samples, 2 if cut == 0 else cut)
	}
	create_test_init(&f, &s, &c)
	s.poll_denial = true
	testing.expect_value(t, held_tree_readonly_impl(f.root, true, &c, read_tree_test_intr_statvfs), dd.Error.Invalid)
	testing.expect_value(t, c.units, u64(16))
	testing.expect_value(t, s.polls, 1)
	testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Authority, .None})
}
