#+test
#+build darwin
package main

import "core:strings"
import "core:sys/posix"
import "core:testing"

@(test)
loop_ops_reads_only_bounded_regular_files :: proc(t: ^testing.T) {
	// A private directory of this test below the ignored build material.
	template := [?]u8{'.', 'r', 'a', 'v', 'e', 'n', '/', 'l', 'o', 'o', 'p', '-', 'X', 'X', 'X', 'X', 'X', 'X', 0}
	_ = posix.mkdir(".raven", {.IRUSR, .IWUSR, .IXUSR})
	if posix.mkdtemp(raw_data(template[:])) == nil { testing.fail_now(t, "cannot create fixture") }
	dir := string(template[:len(template) - 1])
	file := strings.concatenate({dir, "/workflow.json"})
	link := strings.concatenate({dir, "/link.json"})
	fifo := strings.concatenate({dir, "/fifo"})
	cdir := strings.clone_to_cstring(dir)
	cfile := strings.clone_to_cstring(file)
	clink := strings.clone_to_cstring(link)
	cfifo := strings.clone_to_cstring(fifo)
	empty := strings.concatenate({dir, "/empty.json"})
	cempty := strings.clone_to_cstring(empty)
	defer {
		_ = posix.unlink(cempty)
		delete(cempty)
		delete(empty)
		_ = posix.unlink(clink)
		_ = posix.unlink(cfifo)
		_ = posix.unlink(cfile)
		_ = posix.rmdir(cdir)
		delete(cdir)
		delete(cfile)
		delete(clink)
		delete(cfifo)
		delete(file)
		delete(link)
		delete(fifo)
	}
	fd := posix.open(cfile, {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
	testing.expect(t, fd >= 0)
	text := "{}"
	testing.expect(t, posix.write(fd, raw_data(text), uint(len(text))) == len(text))
	testing.expect(t, posix.close(fd) == .OK)
	testing.expect(t, posix.symlink(cfile, clink) == .OK)
	testing.expect(t, posix.mkfifo(cfifo, {.IRUSR, .IWUSR}) == .OK)

	data, ok := loop_ops_read_file(file, context.allocator)
	testing.expect(t, ok && string(data) == "{}")
	delete(data)

	// The first read returns zero and the result is an accepted empty input.
	empty_fd := posix.open(cempty, {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
	testing.expect(t, empty_fd >= 0)
	testing.expect(t, posix.close(empty_fd) == .OK)
	none, empty_ok := loop_ops_read_file(empty, context.allocator)
	testing.expect(t, empty_ok && len(none) == 0)
	delete(none)

	for refused in ([]string{link, fifo, dir, "/nonexistent/loop-ops"}) {
		_, read := loop_ops_read_file(refused, context.allocator)
		testing.expectf(t, !read, "%s was read", refused)
	}
}
