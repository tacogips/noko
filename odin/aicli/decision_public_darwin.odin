#+build darwin
package aicli

import "core:c"
import "core:sys/posix"

foreign import libproc "system:proc"

@(private)
PROC_PIDFDPIPEINFO :: 6
@(private)
DARWIN_O_ACCMODE :: 3

// Darwin's <sys/proc_info.h> pipe_fdinfo. The records preceding the
// handles are proc_fileinfo (24 bytes) and vinfo_stat (136 bytes).
@(private)
Pipe_Fd_Info :: struct {
 file: [24]u8,
 stat: [136]u8,
 handle, peer: u64,
 status, reserved: i32,
}

#assert(offset_of(Pipe_Fd_Info, handle) == 160)
#assert(size_of(Pipe_Fd_Info) == 184)

@(default_calling_convention = "c")
foreign libproc {
 @(private)
 proc_pidfdinfo :: proc(pid, fd, flavor: c.int, buf: rawptr, size: c.int) -> c.int ---
}

// PROC_PIDFDPIPEINFO applies to anonymous kernel pipes. Named FIFOs are
// vnode descriptors and do not pass this query. Both endpoints are needed to
// detect a pipe connected to one of stdio's write ends as well as duplicates.
@(private)
darwin_decision_pipe :: proc(fd: i32) -> (Decision_Pipe, bool) {
 info: Pipe_Fd_Info
 size := c.int(size_of(info))
 if proc_pidfdinfo(c.int(posix.getpid()), c.int(fd), PROC_PIDFDPIPEINFO, &info, size) != size ||
    info.handle == 0 { return {}, false }
 flags := posix.fcntl(posix.FD(fd), .GETFL)
 if flags < 0 { return {}, false }
 return {info.handle, info.peer, flags & DARWIN_O_ACCMODE == 0}, true
}

@(private)
darwin_secure_decision_pipe :: proc(fd: i32, credential: bool) -> bool {
 descriptor := posix.FD(fd)
 if posix.fcntl(descriptor, .SETFD, c.int(posix.FD_CLOEXEC)) < 0 { return false }
 if credential {
  flags := posix.fcntl(descriptor, .GETFL)
  return flags >= 0 && posix.fcntl(descriptor, .SETFL, flags | O_NONBLOCK) >= 0
 }
 return true
}

@(private)
darwin_read_decision_stdin :: proc(ctx: rawptr, buf: []u8, expiry: u64) -> (int, Read_Status) {
 live := (^Decision_Live)(ctx)
 return read_stdin_with_poll(live.host.ctx, 0, buf, expiry, c_poll, live)
}
