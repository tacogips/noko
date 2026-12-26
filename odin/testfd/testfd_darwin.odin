#+build darwin
// Package testfd reads what a test may compare of a borrowed descriptor.
package testfd

import "core:c"
import "core:sys/posix"

// The access mode, and the status flags that F_SETFL can change on Darwin:
// O_NONBLOCK, O_APPEND, O_ASYNC, O_SYNC and O_DSYNC.
@(private)
ACCESS_MODE :: c.int(0x3)
@(private)
SETTABLE :: c.int(0x4 | 0x8 | 0x40 | 0x80 | 0x400000)

// The status flags of fd that its owner chose. XNU also reports bits of its own
// there, such as 0x10000 once the descriptor carried bytes. No caller can set or
// clear those, so they say nothing about a restore. -1 when the read fails, which
// equals no descriptor's flags.
status_flags :: proc(fd: posix.FD) -> c.int {
	flags := posix.fcntl(fd, .GETFL)
	if flags < 0 {return -1}
	return flags & (ACCESS_MODE | SETTABLE)
}
