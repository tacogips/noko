#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:mem"
import "core:sys/posix"
import "core:testing"
import dd "../../../odin/desktopdelivery"

@(private = "file")
Measure_Read_Test_Fixture :: struct {
	path: [1024]u8,
	dir, writer, reader: posix.FD,
	made_dir, made_file, made_link: bool,
}

@(private = "file")
measure_read_test_open :: proc(t: ^testing.T, f: ^Measure_Read_Test_Fixture, contents: string) -> bool {
	f.dir, f.writer, f.reader = -1, -1, -1
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil, "Use a private TMPDIR") {
		return false
	}
	base := string(tmp)
	suffix :: "/noko-measure-read.XXXXXXXX"
	if !testing.expect(t, len(base) > 0 && len(base) < len(f.path) - len(suffix)) {
		return false
	}
	copy(f.path[:], base)
	copy(f.path[len(base):], suffix)
	path := posix.mkdtemp(raw_data(f.path[:]))
	if !testing.expect(t, path != nil) {
		return false
	}
	f.made_dir = true
	f.dir = posix.open(path, {.DIRECTORY, .NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if !testing.expect(t, f.dir >= 0) {
		return false
	}
	f.writer = posix.openat(f.dir, "original", {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if !testing.expect(t, f.writer >= 0) {
		return false
	}
	f.made_file = true
	if !testing.expect_value(t, posix.fchmod(f.writer, {.IRUSR, .IWUSR}), posix.result.OK) {
		return false
	}
	for at := 0; at < len(contents); {
		count: int
		remaining := len(contents) - at
		for _ in 0 ..< 8 {
			count = int(posix.pwrite(f.writer, raw_data(contents[at:]), uint(remaining), posix.off_t(at)))
			if count >= 0 || posix.errno() != .EINTR {
				break
			}
		}
		if !testing.expect(t, count > 0 && count <= len(contents) - at) {
			return false
		}
		at += count
	}
	f.reader = posix.openat(f.dir, "original", {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if !testing.expect(t, f.reader >= 0) {
		return false
	}
	return testing.expect_value(t, posix.lseek(f.reader, 2, .SET), posix.off_t(2))
}

@(private = "file")
measure_read_test_close :: proc(t: ^testing.T, f: ^Measure_Read_Test_Fixture) {
	if f.reader >= 0 {
		testing.expect_value(t, posix.close(f.reader), posix.result.OK)
	}
	if f.writer >= 0 {
		testing.expect_value(t, posix.close(f.writer), posix.result.OK)
	}
	if f.made_link {
		testing.expect_value(t, posix.unlinkat(f.dir, "alias", {}), posix.result.OK)
	}
	if f.made_file {
		testing.expect_value(t, posix.unlinkat(f.dir, "original", {}), posix.result.OK)
	}
	if f.dir >= 0 {
		testing.expect_value(t, posix.close(f.dir), posix.result.OK)
	}
	if f.made_dir {
		testing.expect_value(t, posix.rmdir(cstring(raw_data(f.path[:]))), posix.result.OK)
	}
}

@(private = "file")
Measure_Read_Test_Fault :: enum { None, Error, Empty, Short, Long, Owned_Error, Alias, Shrink, Grow, Mode }

@(private = "file")
Measure_Read_Test_Allocator :: struct {
	backing: mem.Allocator,
	fault: Measure_Read_Test_Fault,
	writer: posix.FD,
	borrowed: []u8, // lifetime: expected bytes retained by the test.
	block: []u8,
	calls, frees, requested, freed: int,
	mutation: posix.result,
	fail_free, wrong_free: bool,
}

@(private = "file")
measure_read_test_allocate :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old: rawptr, old_size: int, loc := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	state := (^Measure_Read_Test_Allocator)(data)
	#partial switch mode {
	case .Alloc_Non_Zeroed:
		state.calls += 1
		state.requested = size
		actual := size
		#partial switch state.fault {
		case .Error: return nil, .Out_Of_Memory
		case .Empty: return nil, nil
		case .Short: actual -= 1
		case .Long: actual += 1
		case .Alias: return state.borrowed, nil
		case .Shrink: state.mutation = posix.ftruncate(state.writer, 1)
		case .Grow: state.mutation = posix.ftruncate(state.writer, 4)
		case .Mode: state.mutation = posix.fchmod(state.writer, {.IRUSR})
		}
		block, err := state.backing.procedure(state.backing.data, mode, actual, alignment, nil, 0, loc)
		state.block = block
		if err == nil && state.fault == .Owned_Error {
			return block, .Out_Of_Memory
		}
		return block, err
	case .Free:
		state.frees += 1
		state.freed = old_size
		if old != raw_data(state.block) || old == nil {
			state.wrong_free = true
			return nil, .Invalid_Pointer
		}
		state.wrong_free = old_size != len(state.block)
		_, err := state.backing.procedure(state.backing.data, mode, size, alignment, old, len(state.block), loc)
		state.block = nil
		if err == nil && state.fail_free {
			return nil, .Invalid_Pointer
		}
		return nil, err
	case:
		return nil, .Mode_Not_Implemented
	}
}

@(private = "file")
MEASURE_READ_TEST_ABC :: dd.Digest{
	0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea, 0x41, 0x41, 0x40, 0xde, 0x5d, 0xae, 0x22, 0x23,
	0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17, 0x7a, 0x9c, 0xb4, 0x10, 0xff, 0x61, 0xf2, 0x00, 0x15, 0xad,
}

@(test)
work_measure_fixture_read_exact_owned :: proc(t: ^testing.T) {
	f: Measure_Read_Test_Fixture
	opened := measure_read_test_open(t, &f, "abc")
	defer { measure_read_test_close(t, &f) }
	if !opened {
		return
	}

	state := Measure_Read_Test_Allocator{backing = context.allocator}
	// lifetime: both results are released before the allocator state ends.
	allocator := mem.Allocator{measure_read_test_allocate, &state}
	first, second: FValue
	status: FStatus
	expected := [3]u8{'a', 'b', 'c'}
	testing.expect_value(t, measure_fixture_read(f.reader, transmute(string)expected[:], 3, allocator, &first, &status), dd.Error.None)
	defer { testing.expect_value(t, measure_fixture_read_release(&first, allocator, &status), dd.Error.None) }
	testing.expect_value(t, status, FStatus{})
	testing.expect(t, first.present && first.bytes == "abc" && raw_data(first.bytes) != raw_data(expected[:]))
	testing.expect_value(t, first.digest, MEASURE_READ_TEST_ABC)
	stamp, stat_error := retained_stat(f.reader)
	testing.expect_value(t, stat_error, dd.Error.None)
	testing.expect_value(t, first.stat, stamp)
	testing.expect(t, first.path == (Measure_Root_Path{}) && first.meta == (FMeta{}) && first.names == (FNames{}))
	testing.expect_value(t, state.calls, 1)
	testing.expect_value(t, state.requested, 3)

	testing.expect_value(t, measure_fixture_read(f.reader, first.bytes, 3, context.allocator, &second, &status), dd.Error.None)
	defer { testing.expect_value(t, measure_fixture_read_release(&second, context.allocator, &status), dd.Error.None) }
	testing.expect(t, second.present && second.bytes == "abc" && raw_data(second.bytes) != raw_data(first.bytes))
	expected[0] = 'x'
	testing.expect_value(t, measure_fixture_read_release(&first, allocator, &status), dd.Error.None)
	testing.expect_value(t, measure_fixture_read_release(&first, allocator, &status), dd.Error.None)
	testing.expect_value(t, first, FValue{})
	testing.expect_value(t, second.bytes, "abc")
	testing.expect(t, state.frees == 1 && state.freed == 3 && !state.wrong_free && state.block == nil)
	testing.expect_value(t, posix.lseek(f.reader, 0, .CUR), posix.off_t(2))
}

@(test)
work_measure_fixture_read_across_chunk_boundary :: proc(t: ^testing.T) {
	bytes, err := mem.alloc_bytes(256 * 1024 + 1, align_of(u8), context.allocator)
	defer { testing.expect(t, mem.free_bytes(bytes, context.allocator) == nil) }
	if !testing.expect(t, err == nil && len(bytes) == 256 * 1024 + 1) {
		return
	}
	bytes[0], bytes[len(bytes) - 2], bytes[len(bytes) - 1] = 0xff, 0x4b, 0xe9
	expected := transmute(string)bytes
	f: Measure_Read_Test_Fixture
	opened := measure_read_test_open(t, &f, expected)
	defer { measure_read_test_close(t, &f) }
	if !opened {
		return
	}
	out: FValue
	status: FStatus
	testing.expect_value(t, measure_fixture_read(f.reader, expected, len(expected), context.allocator, &out, &status), dd.Error.None)
	defer { testing.expect_value(t, measure_fixture_read_release(&out, context.allocator, &status), dd.Error.None) }
	testing.expect_value(t, status, FStatus{})
	testing.expect(t, out.present && out.bytes == expected && raw_data(out.bytes) != raw_data(expected))
	testing.expect_value(t, posix.lseek(f.reader, 0, .CUR), posix.off_t(2))
}

@(test)
work_measure_fixture_read_guards_and_first_sites :: proc(t: ^testing.T) {
	f: Measure_Read_Test_Fixture
	opened := measure_read_test_open(t, &f, "abc")
	defer { measure_read_test_close(t, &f) }
	if !opened {
		return
	}
	out: FValue
	status: FStatus
	state := Measure_Read_Test_Allocator{backing = context.allocator}
	// lifetime: any allocation is released within this test.
	allocator := mem.Allocator{measure_read_test_allocate, &state}
	testing.expect_value(t, measure_fixture_read(f.reader, "abc", 3, allocator, nil, &status), dd.Error.Invalid)
	testing.expect_value(t, status.first, FIssue{.Inputs, -1, .Invalid, {}})
	testing.expect_value(t, measure_fixture_read(f.reader, "abc", 3, allocator, &out, nil), dd.Error.Invalid)
	testing.expect_value(t, measure_fixture_read(f.reader, "abc", 3, allocator, &out, &status), dd.Error.Invalid)
	testing.expect_value(t, state.calls, 0)

	status = {}
	out.present = true
	testing.expect_value(t, measure_fixture_read(f.reader, "abc", 3, allocator, &out, &status), dd.Error.Invalid)
	testing.expect_value(t, status.first, FIssue{.Inputs, -1, .Invalid, {}})
	testing.expect_value(t, out, FValue{present = true})

	status = {}
	out = {}
	expected_in_out := transmute(string)out.names.names[0][:3]
	testing.expect_value(t, measure_fixture_read(f.reader, expected_in_out, 3, allocator, &out, &status), dd.Error.Invalid)
	testing.expect_value(t, status.first, FIssue{.Inputs, -1, .Invalid, {}})
	status = {}
	status_bytes := ([^]u8)(&status)
	testing.expect_value(t, measure_fixture_read(f.reader, transmute(string)status_bytes[:3], 3, allocator, &out, &status), dd.Error.Invalid)
	testing.expect_value(t, status, FStatus{})

	rows := [?]struct{ fd: posix.FD, expected: string, cap: int, issue: FIssue }{
		{-1, "abc", 3, {.Inputs, -1, .Invalid, {}}},
		{f.reader, "", 3, {.Inputs, -1, .Bounds, {}}},
		{f.reader, "abc", -1, {.Inputs, -1, .Bounds, {}}},
		{f.reader, "abc", 2, {.Inputs, -1, .Bounds, {}}},
		{f.reader, "abc", max(int), {.Inputs, -1, .Bounds, {}}},
		{f.dir, "abc", 3, {.Hold, 0, .Identity, {}}},
		{posix.FD(1 << 30), "abc", 3, {.Hold, 0, .IO, .EBADF}},
		{f.reader, "ab", 2, {.Hold, 0, .Bounds, {}}},
		{f.reader, "abcd", 4, {.Hold, 0, .Membership, {}}},
	}
	for row in rows {
		status = {}
		testing.expect_value(t, measure_fixture_read(row.fd, row.expected, row.cap, allocator, &out, &status), row.issue.error)
		testing.expect_value(t, status, FStatus{first = row.issue})
		testing.expect_value(t, out, FValue{})
	}
	status = {}
	testing.expect_value(t, measure_fixture_read(f.reader, "abc", 3, {}, &out, &status), dd.Error.Allocation)
	testing.expect_value(t, status.first, FIssue{.Inputs, -1, .Allocation, {}})
	status = {}
	linked := posix.linkat(f.dir, "original", f.dir, "alias", {}) == .OK
	f.made_link = linked
	if testing.expect(t, linked) {
		testing.expect_value(t, measure_fixture_read(f.reader, "abc", 3, allocator, &out, &status), dd.Error.Identity)
		testing.expect_value(t, status, FStatus{first = {.Hold, 0, .Identity, {}}})
	}
	testing.expect_value(t, state.calls, 0)
	testing.expect_value(t, out, FValue{})
	testing.expect_value(t, posix.lseek(f.reader, 0, .CUR), posix.off_t(2))
}

@(test)
work_measure_fixture_read_real_io_faults :: proc(t: ^testing.T) {
	rows := [?]struct{ fault: Measure_Read_Test_Fault, issue, recheck, cleanup: FIssue }{
		{.None, {.Hold, 2, .IO, .EBADF}, {}, {}}, // Read through a write-only description.
		{.Shrink, {.Hold, 2, .Membership, {}}, {.Hold, 4, .Identity, {}}, {}},
		{.Grow, {.Hold, 3, .Membership, {}}, {.Hold, 4, .Identity, {}}, {.Free, -1, .IO, {}}},
		{.Mode, {}, {.Hold, 4, .Identity, {}}, {}},
	}
	for row in rows {
		f: Measure_Read_Test_Fixture
		opened := measure_read_test_open(t, &f, "abc")
		defer { measure_read_test_close(t, &f) }
		if !opened {
			continue
		}
		state := Measure_Read_Test_Allocator{
			backing = context.allocator, fault = row.fault, writer = f.writer, fail_free = row.cleanup.error != .None,
		}
		// lifetime: the reader and release finish within this loop iteration.
		allocator := mem.Allocator{measure_read_test_allocate, &state}
		out: FValue
		status: FStatus
		use := f.writer if row.fault == .None else f.reader
		err := row.issue.error if row.issue.error != .None else row.recheck.error
		testing.expect_value(t, measure_fixture_read(use, "abc", 3, allocator, &out, &status), err)
		testing.expect_value(t, state.mutation, posix.result.OK)
		testing.expect_value(t, status, FStatus{first = row.issue, recheck = row.recheck, cleanup = row.cleanup})
		testing.expect_value(t, out, FValue{})
		testing.expect(t, state.calls == 1 && state.frees == 1 && state.freed == 3 && !state.wrong_free && state.block == nil)
		testing.expect_value(t, posix.lseek(f.reader, 0, .CUR), posix.off_t(2))
		testing.expect_value(t, posix.lseek(f.writer, 0, .CUR), posix.off_t(0))
	}
}

@(test)
work_measure_fixture_read_allocator_and_cleanup :: proc(t: ^testing.T) {
	f: Measure_Read_Test_Fixture
	opened := measure_read_test_open(t, &f, "abc")
	defer { measure_read_test_close(t, &f) }
	if !opened {
		return
	}
	for fault in ([6]Measure_Read_Test_Fault{.Error, .Empty, .Short, .Long, .Owned_Error, .Alias}) {
		expected := [3]u8{'a', 'b', 'c'}
		state := Measure_Read_Test_Allocator{backing = context.allocator, fault = fault, borrowed = expected[:]}
		// lifetime: all allocation attempts unwind within this iteration.
		allocator := mem.Allocator{measure_read_test_allocate, &state}
		out: FValue
		status: FStatus
		testing.expect_value(t, measure_fixture_read(f.reader, transmute(string)expected[:], 3, allocator, &out, &status), dd.Error.Allocation)
		testing.expect_value(t, status, FStatus{first = {.Hold, 1, .Allocation, {}}})
		testing.expect_value(t, out, FValue{})
		testing.expect_value(t, expected, [3]u8{'a', 'b', 'c'})
		testing.expect(t, state.calls == 1 && state.requested == 3 && !state.wrong_free && state.block == nil)
		#partial switch fault {
		case .Short: testing.expect(t, state.frees == 1 && state.freed == 2)
		case .Long: testing.expect(t, state.frees == 1 && state.freed == 4)
		case .Owned_Error: testing.expect(t, state.frees == 1 && state.freed == 3)
		case: testing.expect_value(t, state.frees, 0)
		}
	}

	state := Measure_Read_Test_Allocator{backing = context.allocator, fail_free = true}
	// lifetime: this test releases its result before allocator state goes away.
	allocator := mem.Allocator{measure_read_test_allocate, &state}
	out: FValue
	status: FStatus
	testing.expect_value(t, measure_fixture_read(f.reader, "abd", 3, allocator, &out, &status), dd.Error.Pin)
	first := FIssue{.Compare, -1, .Pin, {}}
	cleanup := FIssue{.Free, -1, .IO, {}}
	testing.expect_value(t, status, FStatus{first = first, cleanup = cleanup})
	testing.expect_value(t, out, FValue{})
	testing.expect(t, state.calls == 1 && state.frees == 1 && state.freed == 3 && !state.wrong_free)

	status = {}
	testing.expect_value(t, measure_fixture_read(f.reader, "abc", 3, allocator, &out, &status), dd.Error.None)
	testing.expect_value(t, measure_fixture_read_release(&out, allocator, &status), dd.Error.IO)
	testing.expect_value(t, measure_fixture_read_release(&out, allocator, &status), dd.Error.None)
	testing.expect_value(t, status, FStatus{cleanup = cleanup})
	testing.expect_value(t, out, FValue{})
	testing.expect(t, state.calls == 2 && state.frees == 2 && state.freed == 3 && !state.wrong_free && state.block == nil)
	testing.expect_value(t, posix.lseek(f.reader, 0, .CUR), posix.off_t(2))
}
