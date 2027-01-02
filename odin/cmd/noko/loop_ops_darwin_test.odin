#+test
#+build darwin
package main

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
loop_ops_fixture_release_read :: proc(data: []u8) {
	if data == nil { return }
	// loop_ops_read_open allocates one extra byte to detect file growth.
	delete(([^]u8)(raw_data(data))[:len(data) + 1], context.allocator)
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

	data, ok := loop_ops_read_file(string(cfile), context.allocator)
	testing.expect(t, ok && string(data) == "{}")
	loop_ops_fixture_release_read(data)

	// The first read returns zero and the result is an accepted empty input.
	empty_fd := posix.open(cempty, {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
	if !testing.expect(t, empty_fd >= 0) { return }
	if !testing.expect(t, posix.close(empty_fd) == .OK) { return }
	none, empty_ok := loop_ops_read_file(string(cempty), context.allocator)
	testing.expect(t, empty_ok && len(none) == 0)
	loop_ops_fixture_release_read(none)

	for refused in ([]string{string(clink), string(cfifo), dir, "/nonexistent/loop-ops"}) {
		refused_data, read := loop_ops_read_file(refused, context.allocator)
		testing.expectf(t, !read, "%s was read", refused)
		loop_ops_fixture_release_read(refused_data)
	}
}
