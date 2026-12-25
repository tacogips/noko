// supervisor.jsonl: one {"detail","event","name"} object per line, mode 0600,
// rotated to supervisor.jsonl.1 at MAX_LOG_BYTES. Everything is relative to the
// private directory descriptor. Names and codes are [a-z0-9_-] only, so no
// escaping and no user text.
package appservice

import "core:sync"
import "core:sys/posix"
import "core:time"

foreign import loglib "system:c"

@(default_calling_convention = "c")
foreign loglib {
	@(private, link_name = "flock")
	log_flock :: proc(fd: i32, operation: i32) -> i32 ---
	@(private, link_name = "renameat")
	log_renameat :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring) -> i32 ---
}

@(private)
LOCK_EX :: 2
@(private)
LOCK_NB :: 4
@(private)
LOCK_UN :: 8
@(private)
RETRY :: 5 * time.Millisecond
@(private)
LOG_NAME :: cstring("supervisor.jsonl")
@(private)
ROTATED_NAME :: cstring("supervisor.jsonl.1")
@(private)
LOCK_NAME :: cstring("supervisor.lock")
@(private)
LINE_BYTES :: 256

@(private)
log_event :: proc(s: ^Supervisor, name, event, detail: string, lock_ms: int) {
	if !append_event(s, name, event, detail, lock_ms) {
		sync.atomic_add(&s.failures, 1)
	}
}

@(private)
put :: proc "contextless" (line: []u8, at: ^int, text: string) {
	at^ += copy(line[at^:], text)
}

@(private)
format_line :: proc "contextless" (line: []u8, name, event, detail: string) -> int {
	at := 0
	put(line, &at, `{"detail":`)
	if detail == "" {
		put(line, &at, "null")
	} else {
		put(line, &at, `"`)
		put(line, &at, detail)
		put(line, &at, `"`)
	}
	put(line, &at, `,"event":"`)
	put(line, &at, event)
	put(line, &at, `","name":"`)
	put(line, &at, name)
	put(line, &at, "\"}\n")
	return at
}

@(private)
append_event :: proc(s: ^Supervisor, name, event, detail: string, lock_ms: int) -> bool {
	if s.logs < 0 || !valid_name(name) || !valid_name(event) || (detail != "" && !valid_name(detail)) {
		return false
	}
	line: [LINE_BYTES]u8
	size := format_line(line[:], name, event, detail)
	start := time.tick_now()
	limit := time.Duration(lock_ms) * time.Millisecond
	for !sync.mutex_try_lock(&s.log_mutex) {
		if time.tick_since(start) >= limit {return false}
		time.sleep(RETRY)
	}
	defer sync.mutex_unlock(&s.log_mutex)

	lock := posix.openat(s.logs, LOCK_NAME, {.CREAT, .RDWR, .NOFOLLOW, .NONBLOCK, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if lock < 0 {return false}
	defer posix.close(lock)
	for log_flock(i32(lock), LOCK_EX | LOCK_NB) != 0 {
		err := posix.errno()
		if err != .EAGAIN && err != .EINTR {return false}
		if time.tick_since(start) >= limit {return false}
		time.sleep(RETRY)
	}
	defer log_flock(i32(lock), LOCK_UN)
	return write_line(s.logs, line[:size])
}

// Opens the log for appending, making it when absent. rotate is true when the
// entry is a regular file that may not receive this line.
@(private)
open_log :: proc(logs: posix.FD, line: int) -> (fd: posix.FD, size: posix.off_t, rotate: bool, ok: bool) {
	mode := transmute(posix.mode_t)u16(0o600)
	fd = posix.openat(logs, LOG_NAME, {.CREAT, .EXCL, .WRONLY, .APPEND, .NOFOLLOW, .CLOEXEC}, mode)
	if fd >= 0 {
		// The umask may have narrowed the mode.
		if posix.fchmod(fd, mode) != .OK {
			posix.close(fd)
			return -1, 0, false, false
		}
	} else {
		if posix.errno() != .EEXIST {return -1, 0, false, false}
		fd = posix.openat(logs, LOG_NAME, {.WRONLY, .APPEND, .NOFOLLOW, .NONBLOCK, .CLOEXEC})
		if fd < 0 {
			// A symlink (ELOOP) stays untouched. A regular file that cannot be
			// opened for writing is moved aside.
			st: posix.stat_t
			if posix.fstatat(logs, LOG_NAME, &st, {.SYMLINK_NOFOLLOW}) == .OK && posix.S_ISREG(st.st_mode) {
				return -1, 0, true, true
			}
			return -1, 0, false, false
		}
	}
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || !posix.S_ISREG(st.st_mode) {
		posix.close(fd)
		return -1, 0, false, false
	}
	private := st.st_uid == posix.geteuid() && u32(transmute(posix._mode_t)st.st_mode) & 0o7777 == 0o600 && st.st_nlink == 1
	if !private || i64(st.st_size) + i64(line) > MAX_LOG_BYTES {
		posix.close(fd)
		return -1, 0, true, true
	}
	return fd, st.st_size, false, true
}

@(private)
write_line :: proc(logs: posix.FD, line: []u8) -> bool {
	fd, size, rotate, ok := open_log(logs, len(line))
	if !ok {return false}
	if rotate {
		if log_renameat(i32(logs), LOG_NAME, i32(logs), ROTATED_NAME) != 0 {return false}
		again: bool
		fd, size, again, ok = open_log(logs, len(line))
		if !ok || again {return false}
	}
	done := 0
	for done < len(line) {
		n := posix.write(fd, raw_data(line[done:]), uint(len(line[done:])))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {
			_ = posix.ftruncate(fd, size) // never leave a partial line
			posix.close(fd)
			return false
		}
		done += int(n)
	}
	return posix.close(fd) == .OK
}
