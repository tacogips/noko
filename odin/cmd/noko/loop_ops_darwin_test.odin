#+test
#+build darwin
package main

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// The caller owns the full string, including the C terminator.
@(private = "file")
loop_ops_fixture_path :: proc(t: ^testing.T, dir, leaf: string) -> (string, bool) {
	if !testing.expect(t, len(dir) + len(leaf) < posix.PATH_MAX, "loop ops fixture path is too long") {
		return "", false
	}
	path, err := strings.concatenate({dir, leaf, "\x00"}, context.allocator)
	if !testing.expect(t, err == nil, "cannot allocate loop ops fixture path") { return "", false }
	return path, true
}

@(private = "file")
Loop_Ops_Allocation :: struct {
	base:      rawptr,
	requested: int,
	old_size:  int,
	frees:     int,
}

@(private = "file")
Loop_Ops_Size_Recorder :: struct {
	backing:     mem.Allocator,
	fail_at:     int,
	attempts:    int,
	allocations: int,
	live:        int,
	invalid:     bool,
	records:     [2]Loop_Ops_Allocation, // Path first, then file. Keep both records through release.
}

@(private = "file")
loop_ops_record_size :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int,
	loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	recorder := (^Loop_Ops_Size_Recorder)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		recorder.attempts += 1
		if recorder.attempts == recorder.fail_at { return nil, .Out_Of_Memory }
		if recorder.allocations == len(recorder.records) {
			recorder.invalid = true
			return nil, .Out_Of_Memory
		}
		block, err := recorder.backing.procedure(recorder.backing.data, mode, size, alignment, old, old_size, loc)
		if err == nil {
			recorder.records[recorder.allocations] = {raw_data(block), size, -1, 0}
			recorder.allocations += 1
			recorder.live += 1
		}
		return block, err
	case .Free:
		if old == nil { return nil, nil }
		for &record in recorder.records[:recorder.allocations] {
			if record.base != old || record.frees != 0 { continue }
			record.old_size = old_size
			if old_size != record.requested { recorder.invalid = true }
			// Release known storage safely even when the reader supplied the wrong size.
			result, free_error := recorder.backing.procedure(
				recorder.backing.data, mode, size, alignment, old, record.requested, loc,
			)
			record.frees += 1
			if free_error == nil {
				recorder.live -= 1
			} else {
				recorder.invalid = true
			}
			return result, free_error
		}
		recorder.invalid = true
		return nil, .Mode_Not_Implemented
	case .Resize, .Resize_Non_Zeroed, .Free_All:
		recorder.invalid = true
		return nil, .Mode_Not_Implemented
	}
	return recorder.backing.procedure(recorder.backing.data, mode, size, alignment, old, old_size, loc)
}

@(private = "file")
loop_ops_expect_release :: proc(t: ^testing.T, path, label: string, record: Loop_Ops_Allocation, expected: int) {
	testing.expectf(t, record.requested == expected && record.old_size == expected && record.frees == 1,
	                "%s %s allocation: expected %d bytes, requested %d, freed with old_size %d in %d calls (-1 means no free)",
	                path, label, expected, record.requested, record.old_size, record.frees)
}

@(private = "file")
loop_ops_file_cleared :: proc(file: ^Loop_Ops_File) -> bool {
	return file.storage == nil && file.n == 0 && file.allocator.procedure == nil && file.allocator.data == nil
}

@(private = "file")
loop_ops_expect_read :: proc(t: ^testing.T, path, expected: string, storage_size: int) {
	recorder := Loop_Ops_Size_Recorder{backing = context.allocator}
	allocator := mem.Allocator{loop_ops_record_size, &recorder}
	file: Loop_Ops_File
	ok := loop_ops_read_file(path, allocator, &file)
	bytes := loop_ops_file_bytes(&file)
	matches := len(bytes) == len(expected) && string(bytes) == expected
	base := rawptr(raw_data(file.storage))
	path_freed_at_return := recorder.records[0].frees == 1
	file_live_at_return := recorder.live == 1 && recorder.records[1].frees == 0 &&
	                       base != nil && recorder.records[1].base == base
	loop_ops_file_destroy(&file)
	testing.expectf(t, ok && matches, "%s did not yield the expected file bytes", path)
	testing.expectf(t, path_freed_at_return && file_live_at_return, "%s did not leave exactly the file allocation live", path)
	loop_ops_expect_release(t, path, "path", recorder.records[0], len(path) + 1)
	loop_ops_expect_release(t, path, "file", recorder.records[1], storage_size)
	testing.expectf(t, recorder.attempts == 2 && recorder.allocations == 2 && recorder.live == 0 && !recorder.invalid,
	                "%s did not release exactly two allocations", path)
	testing.expectf(t, loop_ops_file_cleared(&file), "%s left a file owner after destroy", path)
}

@(private = "file")
loop_ops_expect_refusal :: proc(t: ^testing.T, path: string, fail_at, attempts, allocations: int) {
	recorder := Loop_Ops_Size_Recorder{backing = context.allocator, fail_at = fail_at}
	allocator := mem.Allocator{loop_ops_record_size, &recorder}
	refused_file: Loop_Ops_File
	read := loop_ops_read_file(path, allocator, &refused_file)
	cleared := loop_ops_file_cleared(&refused_file)
	loop_ops_file_destroy(&refused_file)
	testing.expectf(t, !read && cleared, "%s was read or published storage (fail_at %d)", path, fail_at)
	if allocations == 1 {
		loop_ops_expect_release(t, path, "path", recorder.records[0], len(path) + 1)
	}
	testing.expectf(t, recorder.attempts == attempts && recorder.allocations == allocations &&
	                   recorder.live == 0 && !recorder.invalid,
	                "%s did not balance allocations on refusal (fail_at %d)", path, fail_at)
}

@(test)
loop_ops_reads_only_bounded_regular_files :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	identity: Web_Identity
	dir, created := web_fixture_create(t, buf[:], "/loop-XXXXXX", &identity)
	if !created { return }
	defer web_fixture_remove(t, cstring(&buf[0]), identity, populated = true)

	file, file_ok := loop_ops_fixture_path(t, dir, "/workflow.json")
	if !file_ok { return }
	defer delete(file, context.allocator)
	cfile := cstring(raw_data(file))
	link, link_ok := loop_ops_fixture_path(t, dir, "/link.json")
	if !link_ok { return }
	defer delete(link, context.allocator)
	clink := cstring(raw_data(link))
	fifo, fifo_ok := loop_ops_fixture_path(t, dir, "/fifo")
	if !fifo_ok { return }
	defer delete(fifo, context.allocator)
	cfifo := cstring(raw_data(fifo))
	empty, empty_path_ok := loop_ops_fixture_path(t, dir, "/empty.json")
	if !empty_path_ok { return }
	defer delete(empty, context.allocator)
	cempty := cstring(raw_data(empty))

	fd := posix.open(cfile, {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
	if !testing.expect(t, fd >= 0) { return }
	text := "{}"
	written := testing.expect(t, posix.write(fd, raw_data(text), uint(len(text))) == len(text))
	closed := testing.expect(t, posix.close(fd) == .OK)
	if !written || !closed { return }
	if !testing.expect(t, posix.symlink(cfile, clink) == .OK) { return }
	if !testing.expect(t, posix.mkfifo(cfifo, {.IRUSR, .IWUSR}) == .OK) { return }

	loop_ops_expect_read(t, string(cfile), "{}", 3)

	// The first read returns zero and the result is an accepted empty input.
	empty_fd := posix.open(cempty, {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
	if !testing.expect(t, empty_fd >= 0) { return }
	if !testing.expect(t, posix.close(empty_fd) == .OK) { return }
	loop_ops_expect_read(t, string(cempty), "", 1)

	for refused in ([]string{string(clink), string(cfifo), dir, "/nonexistent/loop-ops"}) {
		loop_ops_expect_refusal(t, refused, 0, 1, 1)
	}
	loop_ops_expect_refusal(t, string(cfile), 1, 1, 0)
	loop_ops_expect_refusal(t, string(cfile), 2, 2, 1)
}
