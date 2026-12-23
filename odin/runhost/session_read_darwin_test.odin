#+build darwin
#+test
package runhost

import "core:strings"
import "core:sys/posix"
import "core:testing"

// Open descriptors at or below this fixture's own root.
@(private = "file")
open_below :: proc(root: string) -> (n: int) {
	for fd in 0 ..< 4096 {
		path: [1024]u8
		if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(50), &path) != 0 {continue} // F_GETPATH
		if strings.has_prefix(string(cstring(rawptr(&path[0]))), root) {n += 1}
	}
	return
}

// A refusal holds nothing. A success hands exactly one descriptor to the caller.
@(test)
session_open_file_releases_every_refusal_and_transfers_success :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-open-XXXXXX")
	root_fd, device, _, rr := walk_root(root)
	if !testing.expect(t, rr == .None) {return}
	defer close_fd(root_fd)
	pin := pin_of(1)
	testing.expect(t, write_immutable(root_fd, INSTANCE_PIN_NAME, pin[:], device) == .None)
	held := open_below(root)
	testing.expect(t, held > 0)

	got: [32]u8
	short: [16]u8
	fd, reason := session_open_file(root_fd, INSTANCE_PIN_NAME, device, short[:])
	testing.expect(t, fd == -1 && reason == .Bad_Result)
	testing.expect_value(t, open_below(root), held)

	// Another device fails the binding check after the open.
	fd, reason = session_open_file(root_fd, INSTANCE_PIN_NAME, device + 1, got[:])
	testing.expect(t, fd == -1 && reason == .Policy)
	testing.expect_value(t, open_below(root), held)

	path := strings.clone_to_cstring(strings.concatenate({root, "/", INSTANCE_PIN_NAME}, context.temp_allocator), context.temp_allocator)
	testing.expect(t, posix.chmod(path, {.IRUSR, .IWUSR, .IRGRP}) == .OK)
	fd, reason = session_open_file(root_fd, INSTANCE_PIN_NAME, device, got[:])
	testing.expect(t, fd == -1 && reason == .Policy)
	testing.expect_value(t, open_below(root), held)
	testing.expect(t, posix.chmod(path, {.IRUSR, .IWUSR}) == .OK)

	fd, reason = session_open_file(root_fd, INSTANCE_PIN_NAME, device, got[:])
	if !testing.expect(t, fd >= 0 && reason == .None && got == pin) {return}
	testing.expect_value(t, open_below(root), held + 1)
	close_fd(fd)
	testing.expect_value(t, open_below(root), held)
}
