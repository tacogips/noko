#+build darwin
#+test
package testfd

import "core:c"
import "core:sys/posix"
import "core:testing"

@(test)
a_write_changes_nothing_and_each_settable_flag_shows :: proc(t: ^testing.T) {
	ends: [2]posix.FD
	if !testing.expect(t, posix.pipe(&ends) == .OK, "pipe") {return}
	defer posix.close(ends[0])
	defer posix.close(ends[1])
	// A read end is O_RDONLY 0 and a write end O_WRONLY 1.
	testing.expect_value(t, status_flags(ends[0]), 0)
	testing.expect_value(t, status_flags(ends[1]), 1)
	raw := posix.fcntl(ends[1], .GETFL)
	if !testing.expect(t, raw >= 0 && (raw & 0x10000) == 0, "unmarked raw status flags") {return}
	one := [1]u8{'x'}
	testing.expect_value(t, posix.write(ends[1], raw_data(one[:]), 1), 1)
	// The kernel's own mark is there, or this test proves nothing.
	testing.expect_value(t, posix.fcntl(ends[1], .GETFL), raw | 0x10000)
	testing.expect_value(t, status_flags(ends[1]), 1)
	// O_NONBLOCK, O_APPEND, both, and none again.
	for flag in ([?]c.int{0x4, 0x8, 0xc, 0}) {
		testing.expect(t, posix.fcntl(ends[1], .SETFL, 1 | flag) >= 0, "set")
		testing.expect_value(t, status_flags(ends[1]), 1 | flag)
	}
}

@(test)
a_closed_descriptor_has_no_flags :: proc(t: ^testing.T) {
	testing.expect_value(t, status_flags(-1), -1)
}
