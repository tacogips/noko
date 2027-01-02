#+build darwin
// Closes what a forked child must not inherit. The kernel is asked what is open,
// so a descriptor of any number is found and none is closed by guessing.
// Shared by the plugin launcher and the container engine probe.
// Gekko gap: a close-by-default child launch belongs in Gekko.
package childfds

import "core:sys/darwin"
import "core:sys/posix"

// struct proc_fdinfo of <sys/proc_info.h>.
@(private)
Fd_Info :: struct {
	number: i32,
	kind:   u32,
}

// One listing. A table that does not fit is closed over several passes.
@(private)
BATCH :: 256

// How one descriptor is closed. A test supplies its own to refuse one; nil
// closes. It runs in the forked child, so it may not allocate or lock.
Close :: #type proc "contextless" (data: rawptr, fd: posix.FD) -> bool

// Close every descriptor above standard error. Only for the child between fork
// and exec: it has one thread, and nothing here allocates or locks. False when
// the table could not be listed or emptied or one close failed, and the child
// must then not exec. A failed close is not repeated: what it left is unknown.
close_inherited :: proc "contextless" (close: Close = nil, data: rawptr = nil) -> bool {
	entries: [BATCH]Fd_Info = ---
	self := posix.getpid()
	for {
		got := int(darwin.proc_pidinfo(self, .LISTFDS, 0, raw_data(entries[:]), size_of(entries)))
		if got <= 0 || got > size_of(entries) || got % size_of(Fd_Info) != 0 {return false}
		closed := 0
		for i in 0 ..< got / size_of(Fd_Info) {
			fd := posix.FD(entries[i].number)
			if fd <= 2 {continue}
			done := close(data, fd) if close != nil else posix.close(fd) == .OK
			if !done {return false}
			closed += 1
		}
		// A full listing may have been cut, so the table is listed again.
		if got < size_of(entries) {return true}
		if closed == 0 {return false}
	}
}
