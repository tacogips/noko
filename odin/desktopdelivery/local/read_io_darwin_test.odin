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
Read_IO_Test_Fixture :: struct {
	path: [1024]u8,
	created: bool,
	dir, fd: posix.FD,
}

@(private = "file")
read_io_test_fixture :: proc(t: ^testing.T, f: ^Read_IO_Test_Fixture, payload: []u8) -> bool {
	f.dir, f.fd = -1, -1
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil, "Use the coordinator's private TMPDIR") do return false
	base := string(tmp)
	suffix :: "/noko delivery read.XXXXXXXX"
	if !testing.expect(t, len(base) + len(suffix) < len(f.path)) do return false
	copy(f.path[:], base)
	copy(f.path[len(base):], suffix)
	path := posix.mkdtemp(raw_data(f.path[:]))
	if !testing.expect(t, path != nil) do return false
	f.created = true
	f.dir = posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, f.dir >= 0) do return false
	f.fd = posix.openat(f.dir, "z-data", {.CREAT, .EXCL, .RDWR, .CLOEXEC, .NOFOLLOW}, file_mode(0o600))
	if !testing.expect(t, f.fd >= 0) do return false
	for at := 0; at < len(payload); {
		remaining := len(payload) - at
		n := posix.pwrite(f.fd, raw_data(payload[at:]), uint(remaining), posix.off_t(at))
		if n < 0 && posix.errno() == .EINTR do continue
		if !testing.expect(t, n > 0 && n <= len(payload)-at) do return false
		at += n
	}
	return testing.expect_value(t, posix.fchmod(f.fd, file_mode(0o600)), posix.result.OK)
}

@(private = "file")
read_io_test_destroy :: proc(t: ^testing.T, f: ^Read_IO_Test_Fixture) {
	if f.fd >= 0 do testing.expect_value(t, posix.close(f.fd), posix.result.OK)
	if f.dir >= 0 {
		for leaf in ([?]cstring{"z-data", "a-link", "M-dir"}) {
			flags := posix.AT_Flags{.REMOVEDIR} if string(leaf) == "M-dir" else {}
			status := posix.unlinkat(f.dir, leaf, flags)
			testing.expect(t, status == .OK || posix.errno() == .ENOENT)
		}
		testing.expect_value(t, posix.close(f.dir), posix.result.OK)
	}
	if f.created do testing.expect_value(t, posix.rmdir(cstring(raw_data(f.path[:]))), posix.result.OK)
}

@(private = "file")
Read_IO_Test_Event :: struct {
	units: u64,
	force: bool,
}

@(private = "file")
Read_IO_Test_Trace :: struct {
	events: [1024]Read_IO_Test_Event,
	count, deny_at: int,
	deny_forced: bool,
}

@(private = "file")
read_io_test_tick :: proc(data: rawptr, units: u64, force: bool) -> dd.Error {
	trace := cast(^Read_IO_Test_Trace)data
	if trace.count < len(trace.events) do trace.events[trace.count] = {units, force}
	trace.count += 1
	if trace.count == trace.deny_at || (trace.deny_forced && force) do return .Timeout
	return .None
}

@(private = "file")
read_io_test_bind :: proc(trace: ^Read_IO_Test_Trace, progress: ^Read_Progress_Check) -> Read_IO_Check {
	// lifetime: the caller keeps both the trace and latch alive until the
	// last synchronous check through the returned borrow.
	progress^ = read_progress_begin({trace, read_io_test_tick})
	return {progress = progress}
}

@(test)
read_io_leaf_native_parity_and_every_nested_cut :: proc(t: ^testing.T) {
	payload: [READ_IO_BLOCK+7]u8
	for &b, i in payload do b = u8(i)
	fixture: Read_IO_Test_Fixture
	defer read_io_test_destroy(t, &fixture)
	if !read_io_test_fixture(t, &fixture, payload[:]) do return
	raw: posix.stat_t
	if !testing.expect_value(t, posix.fstat(fixture.fd, &raw), posix.result.OK) do return
	testing.expect_value(t, posix.lseek(fixture.fd, 3, .SET), 3)

	trace: Read_IO_Test_Trace
	progress: Read_Progress_Check
	io := read_io_test_bind(&trace, &progress)
	st, stat_failure := named_stat_checked(fixture.dir, "z-data", &io)
	testing.expect_value(t, stat_failure, Read_IO_Failure{})
	testing.expect(t, stable(st, raw))
	testing.expect_value(t, trace.count, 2)
	node, open_failure := open_node_checked(fixture.dir, "z-data", FILE_MODE, 0o600, &io)
	if !testing.expect_value(t, open_failure, Read_IO_Failure{}) do return
	ok, named_failure := node_still_named_checked(fixture.dir, "z-data", node, true, &io)
	testing.expect(t, ok && named_failure == {})
	testing.expect_value(t, finish_node_checked(fixture.dir, "z-data", node, true, .None, &io), Read_IO_Failure{})
	testing.expect(t, posix.fstat(node.fd, &raw) != .OK && posix.errno() == .EBADF)

	trace = {}
	bytes, failure := read_leaf_checked(fixture.dir, "z-data", 0o600, len(payload), context.allocator, &io)
	defer delete(bytes)
	legacy, err := read_leaf(fixture.dir, "z-data", 0o600, len(payload), context.allocator)
	defer delete(legacy)
	testing.expect(t, failure == {} && err == .None && slice.equal(bytes, payload[:]) && slice.equal(bytes, legacy))
	testing.expect_value(t, posix.lseek(fixture.fd, 0, .CUR), 3)
	if !testing.expect(t, trace.count > 18 && trace.count < len(trace.events)) do return
	baseline := trace
	for cut in 1..=baseline.count {
		trace = {deny_at = cut}
		io = read_io_test_bind(&trace, &progress)
		stopped, stopped_failure := read_leaf_checked(fixture.dir, "z-data", 0o600, len(payload), context.allocator, &io)
		testing.expect(t, stopped == nil && stopped_failure == {primary = .Timeout})
		if stopped != nil do delete(stopped)
		testing.expect_value(t, trace.count, cut)
		testing.expect(t, slice.equal(trace.events[:cut], baseline.events[:cut]))
		_, after := named_stat_checked(fixture.dir, "z-data", &io)
		testing.expect_value(t, after, stopped_failure)
		testing.expect_value(t, trace.count, cut)
	}
	output: [READ_IO_BLOCK+7]u8
	output[len(output)-1] = 0x81
	trace = {deny_at = 3}
	io = read_io_test_bind(&trace, &progress)
	testing.expect_value(t, read_exact_checked(fixture.fd, output[:], 0, &io), Read_IO_Failure{primary = .Timeout})
	testing.expect(t, trace.count == 3 && slice.equal(output[:READ_IO_BLOCK], payload[:READ_IO_BLOCK]) &&
		output[len(output)-1] == 0x81)
	testing.expect_value(t, posix.lseek(fixture.fd, 0, .CUR), 3)
}

@(test)
read_io_revalidation_detects_drift_and_finish_only_closes :: proc(t: ^testing.T) {
	fixture: Read_IO_Test_Fixture
	defer read_io_test_destroy(t, &fixture)
	if !read_io_test_fixture(t, &fixture, nil) do return
	trace: Read_IO_Test_Trace
	progress: Read_Progress_Check
	io := read_io_test_bind(&trace, &progress)
	node, opened := open_node_checked(fixture.dir, "z-data", FILE_MODE, 0o600, &io)
	if !testing.expect_value(t, opened, Read_IO_Failure{}) do return
	defer {
		if node.fd >= 0 do testing.expect_value(t, posix.close(node.fd), posix.result.OK)
	}
	if !testing.expect_value(t, posix.fchmod(fixture.fd, file_mode(0o400)), posix.result.OK) do return

	ok, failure := node_still_named_checked(fixture.dir, "z-data", node, false, &io)
	testing.expect(t, ok && failure == {})
	ok, failure = node_still_named_checked(fixture.dir, "z-data", node, true, &io)
	testing.expect(t, !ok && failure == {primary = .Identity})
	events := trace.count
	closed := node.fd
	testing.expect_value(t, finish_node_checked(fixture.dir, "z-data", node, true, .None, &io), failure)
	node.fd = -1
	testing.expect_value(t, trace.count, events)
	st: posix.stat_t
	testing.expect(t, posix.fstat(closed, &st) != .OK && posix.errno() == .EBADF)
}

@(test)
read_io_listing_native_parity_and_every_cut :: proc(t: ^testing.T) {
	fixture: Read_IO_Test_Fixture
	defer read_io_test_destroy(t, &fixture)
	if !read_io_test_fixture(t, &fixture, nil) do return
	if !testing.expect_value(t, posix.mkdirat(fixture.dir, "M-dir", file_mode(0o700)), posix.result.OK) do return
	if !testing.expect_value(t, posix.symlinkat("z-data", fixture.dir, "a-link"), posix.result.OK) do return

	expected := []string{"M-dir", "a-link", "z-data"}
	legacy, listed := list_names(fixture.dir, len(expected), context.allocator)
	defer free_names(&legacy)
	testing.expect(t, listed == .None && slice.equal(legacy[:], expected))
	trace: Read_IO_Test_Trace
	progress: Read_Progress_Check
	io := read_io_test_bind(&trace, &progress)
	names, failure := list_names_checked(fixture.dir, len(expected), context.allocator, &io)
	defer free_names(&names)
	testing.expect(t, failure == {} && slice.equal(names[:], expected))
	baseline := trace
	// Open dot, fdopendir, every readdir including the two dot entries and
	// EOF, growth, three copies, then the checked sort.
	if !testing.expect(t, baseline.count > 24 && baseline.count < len(trace.events)) do return
	for cut in 1..=baseline.count {
		trace = {deny_at = cut}
		io = read_io_test_bind(&trace, &progress)
		stopped, stopped_failure := list_names_checked(fixture.dir, len(expected), context.allocator, &io)
		testing.expect(t, cap(stopped) == 0 && stopped_failure == {primary = .Timeout})
		free_names(&stopped)
		testing.expect_value(t, trace.count, cut)
		testing.expect(t, slice.equal(trace.events[:cut], baseline.events[:cut]))
	}

	trace = {}
	io = read_io_test_bind(&trace, &progress)
	testing.expect_value(t, exact_names_checked(fixture.dir, expected, &io), Read_IO_Failure{})
	testing.expect_value(t, exact_names(fixture.dir, expected), dd.Error.None)
	trace = {deny_at = trace.count}
	io = read_io_test_bind(&trace, &progress)
	testing.expect_value(t, exact_names_checked(fixture.dir, expected, &io), Read_IO_Failure{primary = .Timeout})
	testing.expect_value(t, trace.count, trace.deny_at)

	trace = {}
	io = read_io_test_bind(&trace, &progress)
	empty, too_many := list_names_checked(fixture.dir, 2, context.allocator, &io)
	testing.expect(t, cap(empty) == 0 && too_many == {primary = .Membership})
	free_names(&empty)
	testing.expect_value(t, trace.events[trace.count-1], Read_IO_Test_Event{units = 1})
}

@(test)
read_io_invalid_local_error_and_cleanup_precedence :: proc(t: ^testing.T) {
	trace: Read_IO_Test_Trace
	progress: Read_Progress_Check
	io := read_io_test_bind(&trace, &progress)
	scratch := [1]u8{0x5a}
	testing.expect_value(t, read_exact_checked(0, scratch[:], max(int), &io), Read_IO_Failure{primary = .Bounds})
	testing.expect_value(t, read_exact_checked(-1, scratch[:], 0, &io), Read_IO_Failure{primary = .Bounds})
	testing.expect(t, trace.count == 0 && scratch[0] == 0x5a)
	bad_progress := read_progress_begin({data = &trace})
	bad_io := Read_IO_Check{progress = &bad_progress}
	_, missing := open_node_checked(0, "anything", FILE_MODE, 0, &bad_io)
	testing.expect_value(t, missing, Read_IO_Failure{primary = .Invalid})
	testing.expect_value(t, trace.count, 0)

	fixture: Read_IO_Test_Fixture
	defer read_io_test_destroy(t, &fixture)
	if !read_io_test_fixture(t, &fixture, nil) do return
	trace = {deny_at = 2}
	io = read_io_test_bind(&trace, &progress)
	testing.expect_value(t, read_exact_checked(fixture.fd, scratch[:], 0, &io), Read_IO_Failure{primary = .IO})
	testing.expect(t, trace.count == 1 && scratch[0] == 0x5a)
	// Use a positive descriptor above Darwin's descriptor limit to get
	// EBADF without risking the reuse of another test's closed fd.
	closed := posix.FD(max(i32))
	testing.expect_value(t, finish_node_checked(fixture.dir, "z-data", {fd = closed}, true, .Timeout, &io),
		Read_IO_Failure{primary = .IO, cleanup = .Recovery_Required})
	testing.expect_value(t, trace.count, 1)

	trace = {deny_at = 1}
	io = read_io_test_bind(&trace, &progress)
	_, veto := named_stat_checked(fixture.dir, "z-data", &io)
	testing.expect_value(t, veto, Read_IO_Failure{primary = .Timeout})
	testing.expect_value(t, finish_node_checked(fixture.dir, "z-data", {fd = closed}, true, .IO, &io),
		Read_IO_Failure{primary = .Timeout, cleanup = .Recovery_Required})
	testing.expect_value(t, trace.count, 1)
}

@(private = "file")
Read_IO_Test_Read :: struct {
	calls, interrupt, short, bad_count: int,
	offsets, requests: [270]int,
}

@(private = "file")
read_io_scripted_pread :: proc(data: rawptr, _: posix.FD, bytes: []u8, offset: int) -> (int, posix.Errno) {
	s := cast(^Read_IO_Test_Read)data
	i := s.calls
	s.calls += 1
	if i >= len(s.offsets) do return -1, .EIO
	s.offsets[i], s.requests[i] = offset, len(bytes)
	if i < s.interrupt do return -1, .EINTR
	if s.bad_count != 0 do return s.bad_count, .NONE
	count := len(bytes)
	if i == s.interrupt && s.short > 0 do count = min(count, s.short)
	for &b, j in bytes[:count] do b = u8(offset+j)
	return count, .NONE
}

@(test)
read_io_pread_attempts_short_progress_and_interruption_cut :: proc(t: ^testing.T) {
	data: [READ_IO_BLOCK+2]u8
	script := Read_IO_Test_Read{interrupt = 16, short = 3}
	trace := Read_IO_Test_Trace{deny_forced = true}
	progress: Read_Progress_Check
	io := read_io_test_bind(&trace, &progress)
	pass: Read_IO_Pass
	err := read_exact_pass(0, data[:], 9, &pass, &io, &script, true, read_io_scripted_pread)
	testing.expect(t, err == .Timeout && script.calls == 16 && trace.count == 32 && data[0] == 0)
	testing.expect_value(t, trace.events[31], Read_IO_Test_Event{force = true})
	for i in 0..<16 do testing.expect(t, script.offsets[i] == 9 && script.requests[i] == READ_IO_BLOCK)

	trace, script, pass = {}, {interrupt = 16, short = 3}, {}
	io = read_io_test_bind(&trace, &progress)
	err = read_exact_pass(0, data[:], 9, &pass, &io, &script, true, read_io_scripted_pread)
	testing.expect(t, err == .None && trace.count == 36 && script.calls == 18)
	testing.expect(t, script.offsets[16] == 9 && script.offsets[17] == 12)
	testing.expect(t, script.requests[16] == READ_IO_BLOCK && script.requests[17] == READ_IO_BLOCK-1)
	for b, i in data {
		if !testing.expect_value(t, b, u8(9+i)) do return
	}

	trace, script, pass = {deny_at = 2}, {bad_count = READ_IO_BLOCK+1}, {}
	io = read_io_test_bind(&trace, &progress)
	err = read_exact_pass(0, data[:], 0, &pass, &io, &script, true, read_io_scripted_pread)
	testing.expect(t, err == .IO && script.calls == 1 && trace.count == 1)
}

@(test)
read_io_byte_boundary_hash_readback_and_positional_reads :: proc(t: ^testing.T) {
	data, alloc := make([]u8, READ_IO_POLL_BYTES+1)
	if !testing.expect_value(t, alloc, mem.Allocator_Error.None) do return
	defer delete(data)
	for &b, i in data do b = u8(i)
	trace: Read_IO_Test_Trace
	progress: Read_Progress_Check
	for size in ([?]int{READ_IO_POLL_BYTES-1, READ_IO_POLL_BYTES, READ_IO_POLL_BYTES+1}) {
		trace = {deny_forced = true}
		io := read_io_test_bind(&trace, &progress)
		digest, failure := hash_bytes_checked(data[:size], &io)
		if size < READ_IO_POLL_BYTES {
			testing.expect(t, digest == hash_bytes(data[:size]) && failure == {} && trace.count == 34)
		} else {
			testing.expect(t, digest == {} && failure == {primary = .Timeout} && trace.count == 32)
			testing.expect_value(t, trace.events[31], Read_IO_Test_Event{force = true})
		}
	}
	trace = {}
	io := read_io_test_bind(&trace, &progress)
	digest, failure := hash_bytes_checked(data, &io)
	testing.expect(t, digest == hash_bytes(data) && failure == {} && trace.count == 36)
	trace = {}
	io = read_io_test_bind(&trace, &progress)
	abc := [3]u8{'a','b','c'}
	abc_digest, abc_failure := hash_bytes_checked(abc[:], &io)
	testing.expect(t, abc_failure == {} && abc_digest == dd.Digest{
		0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea, 0x41, 0x41, 0x40, 0xde, 0x5d, 0xae, 0x22, 0x23,
		0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17, 0x7a, 0x9c, 0xb4, 0x10, 0xff, 0x61, 0xf2, 0x00, 0x15, 0xad,
	})

	fixture: Read_IO_Test_Fixture
	defer read_io_test_destroy(t, &fixture)
	if !read_io_test_fixture(t, &fixture, data) do return
	trace = {deny_forced = true}
	io = read_io_test_bind(&trace, &progress)
	testing.expect_value(t, readback_checked(fixture.fd, data, &io), Read_IO_Failure{primary = .Timeout})
	testing.expect_value(t, trace.count, 4*(READ_IO_POLL_BYTES/READ_IO_BLOCK-1)+2)
	testing.expect_value(t, trace.events[trace.count-1], Read_IO_Test_Event{force = true})
	trace = {}
	io = read_io_test_bind(&trace, &progress)
	// Pinned length alone defines these helpers' read range, even with a trailing byte.
	testing.expect_value(t, readback_checked(fixture.fd, data[:READ_IO_POLL_BYTES], &io), Read_IO_Failure{})
	testing.expect_value(t, readback(fixture.fd, data[:READ_IO_POLL_BYTES]), dd.Error.None)
	trace = {deny_at = 4}
	io = read_io_test_bind(&trace, &progress)
	wrong := [1]u8{0x81}
	testing.expect_value(t, readback_checked(fixture.fd, wrong[:], &io), Read_IO_Failure{primary = .Identity})
	testing.expect_value(t, trace.count, 3)

	stream_script := Read_IO_Test_Read{}
	trace = {deny_forced = true}
	io = read_io_test_bind(&trace, &progress)
	pass: Read_IO_Pass
	data[len(data)-1] = 0x85
	err := read_exact_pass(fixture.fd, data, 0, &pass, &io, &stream_script, true, read_io_scripted_pread)
	testing.expect(t, err == .Timeout && data[len(data)-1] == 0x85)
	testing.expect_value(t, stream_script.calls, READ_IO_POLL_BYTES/READ_IO_BLOCK)
	testing.expect_value(t, trace.count, 2*stream_script.calls)
}

@(private = "file")
Read_IO_Test_Allocator :: struct {
	base: mem.Allocator,
	allocations, fail_at, frees: int,
	report_free_failure: bool,
}

@(private = "file")
read_io_test_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                              old_memory: rawptr, old_size: int, loc: runtime.Source_Code_Location) -> ([]u8, mem.Allocator_Error) {
	a := cast(^Read_IO_Test_Allocator)data
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		a.allocations += 1
		if a.allocations == a.fail_at do return nil, .Out_Of_Memory
	}
	result, err := a.base.procedure(a.base.data, mode, size, alignment, old_memory, old_size, loc)
	if mode == .Free {
		a.frees += 1
		// Release through the real allocator and script a reported free
		// failure without leaking or requiring an ambiguous second free.
		if err == nil && a.report_free_failure do return nil, .Invalid_Pointer
	}
	return result, err
}

@(test)
read_io_owned_buffers_preserve_allocation_and_release_faults :: proc(t: ^testing.T) {
	fixture: Read_IO_Test_Fixture
	defer read_io_test_destroy(t, &fixture)
	payload := [2]u8{0x81, 0xa5}
	if !read_io_test_fixture(t, &fixture, payload[:]) do return
	st: posix.stat_t
	if !testing.expect_value(t, posix.fstat(fixture.fd, &st), posix.result.OK) do return

	trace: Read_IO_Test_Trace
	progress: Read_Progress_Check
	state := Read_IO_Test_Allocator{base = context.allocator, fail_at = 1}
	// lifetime: the allocator state lives through all allocations and frees
	// in this test. The fixtures use the original test allocator.
	allocator := mem.Allocator{read_io_test_allocate, &state}
	io := read_io_test_bind(&trace, &progress)
	bytes, failure := read_node_checked({fixture.fd, st}, len(payload), allocator, &io)
	testing.expect(t, bytes == nil && failure == {primary = .Allocation})
	if bytes != nil do delete(bytes, allocator)
	testing.expect(t, state.allocations == 1 && state.frees == 0 && trace.count == 1)

	trace = {deny_at = 2}
	io = read_io_test_bind(&trace, &progress)
	state = {base = state.base, report_free_failure = true}
	bytes, failure = read_node_checked({fixture.fd, st}, len(payload), allocator, &io)
	testing.expect(t, bytes == nil && failure == {primary = .Timeout, cleanup = .Recovery_Required})
	if bytes != nil do delete(bytes, allocator)
	testing.expect(t, state.allocations == 1 && state.frees == 1 && trace.count == 2)

	trace = {deny_at = 6}
	io = read_io_test_bind(&trace, &progress)
	state = {base = state.base, report_free_failure = true}
	st.st_size += 1
	bytes, failure = read_node_checked({fixture.fd, st}, int(st.st_size), allocator, &io)
	testing.expect(t, bytes == nil && failure == {primary = .IO, cleanup = .Recovery_Required})
	if bytes != nil do delete(bytes, allocator)
	testing.expect(t, state.allocations == 1 && state.frees == 1 && trace.count == 5)

	trace = {}
	io = read_io_test_bind(&trace, &progress)
	state = {base = state.base}
	names, listing := list_names_checked(fixture.dir, 1, allocator, &io)
	if !testing.expect_value(t, listing, Read_IO_Failure{}) {
		free_names(&names)
		return
	}
	state.report_free_failure = true
	events := trace.count
	testing.expect_value(t, free_names_checked(&names, &io), Read_IO_Failure{cleanup = .Recovery_Required})
	testing.expect(t, state.frees == 2 && cap(names) == 0 && trace.count == events)
	_, failure = named_stat_checked(fixture.dir, "z-data", &io)
	testing.expect_value(t, failure, Read_IO_Failure{cleanup = .Recovery_Required})
	testing.expect_value(t, trace.count, events)
}

@(private = "file")
read_io_test_numbered_leaf :: proc(n: int, leaf: ^[4]u8) -> cstring {
	leaf^ = {'n', '0'+u8(n/10), '0'+u8(n%10), 0}
	return cstring(raw_data(leaf[:]))
}

@(test)
read_io_listing_growth_allocation_and_copy_cut :: proc(t: ^testing.T) {
	fixture: Read_IO_Test_Fixture
	defer read_io_test_destroy(t, &fixture)
	if !read_io_test_fixture(t, &fixture, nil) do return
	added := 0
	defer {
		for i in 0..<added {
			leaf: [4]u8
			testing.expect_value(t, posix.unlinkat(fixture.dir, read_io_test_numbered_leaf(i, &leaf), {}), posix.result.OK)
		}
	}
	for i in 0..<18 {
		leaf: [4]u8
		fd := posix.openat(fixture.dir, read_io_test_numbered_leaf(i, &leaf), {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, file_mode(0o600))
		if !testing.expect(t, fd >= 0) do return
		added += 1
		if !testing.expect_value(t, posix.close(fd), posix.result.OK) do return
	}

	trace: Read_IO_Test_Trace
	progress: Read_Progress_Check
	io := read_io_test_bind(&trace, &progress)
	state := Read_IO_Test_Allocator{base = context.allocator}
	// lifetime: this allocator is used and released before its stack
	// state leaves the test.
	allocator := mem.Allocator{read_io_test_allocate, &state}
	names, failure := list_names_checked(fixture.dir, 19, allocator, &io)
	if !testing.expect(t, failure == {} && len(names) == 19) {
		free_names(&names)
		return
	}
	for i in 0..<added {
		leaf: [4]u8
		testing.expect_value(t, names[i], string(read_io_test_numbered_leaf(i, &leaf)))
	}
	testing.expect_value(t, names[18], "z-data")
	free_names(&names)
	if !testing.expect(t, state.allocations == 21 && state.frees == state.allocations) do return
	for alloc in 1..=21 {
		trace = {}
		io = read_io_test_bind(&trace, &progress)
		state = {base = state.base, fail_at = alloc}
		names, failure = list_names_checked(fixture.dir, 19, allocator, &io)
		testing.expect(t, cap(names) == 0 && failure == {primary = .Allocation})
		free_names(&names)
		testing.expect(t, state.allocations == alloc && state.frees == alloc-1)
		testing.expect_value(t, trace.events[trace.count-1], Read_IO_Test_Event{units = 1})
	}

	// Four ticks for open/fdopendir, four for the dot entries, six
	// for the first name, and four per next name up to the first capacity.
	// Then the next readdir and allocation succeed before the copy begins.
	copy_return :: 4 + 4 + 6 + 15*4 + 2 + 2 + 2
	trace = {deny_at = copy_return}
	io = read_io_test_bind(&trace, &progress)
	state = {base = state.base}
	names, failure = list_names_checked(fixture.dir, 19, allocator, &io)
	testing.expect(t, cap(names) == 0 && failure == {primary = .Timeout})
	free_names(&names)
	testing.expect(t, state.allocations == 18 && state.frees == 18 && trace.count == copy_return)
}
