#+build darwin
package runhost

import "core:sys/posix"
import "core:time"

// Deterministic process barrier for the race fixtures. It is active only when
// the binary is built with -define:SESSION_DIFF_BARRIER=true. The shipped
// command never reads the environment variable and has no pause. A barrier
// build writes reached-POINT in the directory named by NOKO_DIFF_BARRIER and
// then waits, for a bounded time, for release-POINT in that directory.
SESSION_DIFF_BARRIER :: #config(SESSION_DIFF_BARRIER, false)

@(private = "file")
DIFF_BARRIER_PATH_MAX :: 1024
@(private = "file")
DIFF_BARRIER_POLLS :: 2000
@(private = "file")
DIFF_BARRIER_POLL_WAIT :: 10 * time.Millisecond

@(private)
diff_barrier :: proc(point: string) {
	when SESSION_DIFF_BARRIER {
		diff_barrier_wait(point)
	}
}

// Writes dir + prefix + point and a NUL byte into buf. It returns false when
// the path does not fit.
@(private = "file")
diff_barrier_path :: proc(buf: []u8, dir: string, prefix: string, point: string) -> bool {
	if len(dir) + len(prefix) + len(point) + 1 > len(buf) {return false}
	n := copy(buf, dir)
	n += copy(buf[n:], prefix)
	n += copy(buf[n:], point)
	buf[n] = 0
	return true
}

@(private = "file")
diff_barrier_wait :: proc(point: string) {
	env := posix.getenv("NOKO_DIFF_BARRIER")
	if env == nil {return}
	dir := string(env)
	buf: [DIFF_BARRIER_PATH_MAX]u8
	if !diff_barrier_path(buf[:], dir, "/reached-", point) {return}
	fd := posix.open(cstring(&buf[0]), {.CREAT, .WRONLY, .EXCL}, transmute(posix.mode_t)u16(0o600))
	if fd >= 0 {_ = posix.close(fd)}
	if !diff_barrier_path(buf[:], dir, "/release-", point) {return}
	for _ in 0 ..< DIFF_BARRIER_POLLS {
		s: posix.stat_t
		if posix.stat(cstring(&buf[0]), &s) == .OK {return}
		time.sleep(DIFF_BARRIER_POLL_WAIT)
	}
}
