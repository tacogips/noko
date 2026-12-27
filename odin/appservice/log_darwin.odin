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

// Shared by log writers in this process, including independent supervisors.
// The counter only wakes waiters; flock still grants exclusive access.
@(private)
file_released: sync.Futex

@(private)
log_event :: proc(s: ^Supervisor, name, event, detail: string, lock_ms: int, files := LOG_FILES) {
	if !append_event(s, name, event, detail, lock_ms, files) {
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
append_event :: proc(s: ^Supervisor, name, event, detail: string, lock_ms: int, files := LOG_FILES) -> bool {
	if s.logs < 0 || !valid_name(name) || !valid_name(event) || (detail != "" && !valid_name(detail)) {
		return false
	}
	line: [LINE_BYTES]u8
	size := format_line(line[:], name, event, detail)
	start := time.tick_now()
	limit := time.Duration(lock_ms) * time.Millisecond
	for {
		sample := sync.atomic_load_explicit(&s.log_released, .Acquire)
		if sync.mutex_try_lock(&s.log_mutex) {break}
		if !wait_for_log_release(files, &s.log_released, sample, start, limit) {return false}
	}
	defer release_log_mutex(s, files)

	lock: posix.FD = -1
	flags: posix.O_Flags = {.CREAT, .RDWR, .NOFOLLOW, .NONBLOCK, .CLOEXEC}
	for _ in 0 ..< EINTR_LIMIT {
		lock = files.open(files.user, s.logs, LOCK_NAME, flags, transmute(posix.mode_t)u16(0o600))
		if lock >= 0 {break}
		err := posix.errno()
		if err == .EINTR {continue}
		if err != .ENOENT || !(.CREAT in flags) {break}
		// A concurrent first open on Darwin can leave the lock already present.
		flags -= {.CREAT}
	}
	if lock < 0 {return false}
	released := files.file_released
	if released == nil {released = &file_released}
	for {
		sample := sync.atomic_load_explicit(released, .Acquire)
		if log_flock(i32(lock), LOCK_EX | LOCK_NB) == 0 {break}
		err := posix.errno()
		if (err != .EAGAIN && err != .EINTR) || !wait_for_log_release(files, released, sample, start, limit) {
			_ = files.close(files.user, lock) // failed already; no lock to release
			return false
		}
	}
	written := write_line(s.logs, line[:size], files)
	released_ok := release_log_file(lock, released, files)
	return written && released_ok
}

@(private)
wait_for_log_release :: proc(files: Log_Files, released: ^sync.Futex, sample: sync.Futex, start: time.Tick, limit: time.Duration) -> bool {
	elapsed := time.Duration(0)
	if files.elapsed != nil {
		elapsed = files.elapsed(files.user)
	} else {
		elapsed = time.tick_since(start)
	}
	remaining := limit - elapsed
	if remaining <= 0 {return false}
	duration := min(RETRY, remaining)
	// A release since the pre-try sample makes an expected-value wait return
	// immediately. The bounded timeout also covers writers in other processes.
	if files.wait != nil {
		files.wait(files.user, released, u32(sample), duration)
	} else {
		_ = sync.futex_wait_with_timeout(released, u32(sample), duration)
	}
	return true
}

@(private)
notify_log_release :: proc(released: ^sync.Futex, files: Log_Files) {
	sync.atomic_add_explicit(released, sync.Futex(1), .Release)
	sync.futex_broadcast(released)
	if files.notified != nil {files.notified(files.user, released)}
}

@(private)
release_log_mutex :: proc(s: ^Supervisor, files: Log_Files) {
	sync.mutex_unlock(&s.log_mutex)
	notify_log_release(&s.log_released, files)
}

@(private)
release_log_file :: proc(lock: posix.FD, released: ^sync.Futex, files: Log_Files) -> bool {
	// Each release is tried once, the close also after a refused unlock. A
	// refused one fails the event although its line is written.
	unlocked := files.unlock(files.user, lock)
	closed := files.close(files.user, lock)
	notify_log_release(released, files)
	return unlocked && closed
}

// The calls whose failure or timing decides what happens to a log. Checks
// replace them.
@(private)
Log_Files :: struct {
	user:   rawptr,
	open:   proc(user: rawptr, dir: posix.FD, name: cstring, flags: posix.O_Flags, mode: posix.mode_t) -> posix.FD,
	status: proc(user: rawptr, dir: posix.FD, name: cstring, out: ^posix.stat_t) -> posix.result, // never follows a link
	// The releases whose failure is part of the result: the data file and the
	// lock of the writers. A descriptor is closed once, also when this fails.
	unlock: proc(user: rawptr, fd: posix.FD) -> bool,
	close:  proc(user: rawptr, fd: posix.FD) -> bool,
	// Optional synchronous test hooks. Their storage is borrowed for the call.
	file_released: ^sync.Futex,
	elapsed: proc(user: rawptr) -> time.Duration,
	wait: proc(user: rawptr, released: ^sync.Futex, sample: u32, duration: time.Duration),
	notified: proc(user: rawptr, released: ^sync.Futex),
}

@(private)
native_open :: proc(user: rawptr, dir: posix.FD, name: cstring, flags: posix.O_Flags, mode: posix.mode_t) -> posix.FD {
	return posix.openat(dir, name, flags, mode)
}

@(private)
native_status :: proc(user: rawptr, dir: posix.FD, name: cstring, out: ^posix.stat_t) -> posix.result {
	return posix.fstatat(dir, name, out, {.SYMLINK_NOFOLLOW})
}

@(private)
native_unlock :: proc(user: rawptr, fd: posix.FD) -> bool {
	return log_flock(i32(fd), LOCK_UN) == 0
}

@(private)
native_close :: proc(user: rawptr, fd: posix.FD) -> bool {
	return posix.close(fd) == .OK
}

@(private)
LOG_FILES :: Log_Files{open = native_open, status = native_status, unlock = native_unlock, close = native_close}

// Attempts of a call that a signal keeps interrupting.
@(private)
EINTR_LIMIT :: 8

// error is meaningful only when fd is negative.
@(private)
open_retry :: proc(files: Log_Files, dir: posix.FD, flags: posix.O_Flags, mode: posix.mode_t) -> (fd: posix.FD, error: posix.Errno) {
	for _ in 0 ..< EINTR_LIMIT {
		fd = files.open(files.user, dir, LOG_NAME, flags, mode)
		if fd >= 0 {return}
		error = posix.errno()
		if error != .EINTR {break}
	}
	return -1, error
}

// A regular file with a name that may not receive a line of this length: it is
// not private to this user, or it has no room. Anything else is never renamed.
@(private)
rotatable :: proc(st: ^posix.stat_t, line: int) -> bool {
	if !posix.S_ISREG(st.st_mode) || st.st_nlink < 1 {return false}
	private := st.st_uid == posix.geteuid() && u32(transmute(posix._mode_t)st.st_mode) & 0o7777 == 0o600 && st.st_nlink == 1
	return !private || i64(st.st_size) > MAX_LOG_BYTES - i64(line)
}

@(private)
Opened :: struct {
	state: enum u8 {
		Failed,
		Ready, // fd is open for appending at size
		Rotate, // the file of dev and ino must be moved aside
	},
	fd:    posix.FD,
	size:  posix.off_t,
	dev:   posix.dev_t,
	ino:   posix.ino_t,
}

// Opens the log for appending, making it when absent. Every error that does not
// prove the file bad leaves it where it is.
@(private)
open_log :: proc(files: Log_Files, logs: posix.FD, line: int) -> Opened {
	mode := transmute(posix.mode_t)u16(0o600)
	st: posix.stat_t
	fd, error := open_retry(files, logs, {.CREAT, .EXCL, .WRONLY, .APPEND, .NOFOLLOW, .CLOEXEC}, mode)
	if fd >= 0 {
		// The umask may have narrowed the mode.
		if posix.fchmod(fd, mode) != .OK {
			posix.close(fd)
			return {}
		}
	} else {
		if error != .EEXIST {return {}}
		fd, error = open_retry(files, logs, {.WRONLY, .APPEND, .NOFOLLOW, .NONBLOCK, .CLOEXEC}, mode)
		if fd < 0 {
			// Only a file whose own mode or owner refuses the write is moved
			// aside; a symlink or a lack of descriptors says nothing about it.
			if error == .EACCES && files.status(files.user, logs, LOG_NAME, &st) == .OK && rotatable(&st, line) {
				return {state = .Rotate, dev = st.st_dev, ino = st.st_ino}
			}
			return {}
		}
	}
	// An unlinked file would take the line with it, and its name is another's.
	if posix.fstat(fd, &st) != .OK || !posix.S_ISREG(st.st_mode) || st.st_nlink == 0 {
		posix.close(fd)
		return {}
	}
	if rotatable(&st, line) {
		// Nothing is renamed after a close that failed.
		if !files.close(files.user, fd) {return {}}
		return {state = .Rotate, dev = st.st_dev, ino = st.st_ino}
	}
	return {state = .Ready, fd = fd, size = st.st_size}
}

// The caller holds the lock of the writers.
@(private)
write_line :: proc(logs: posix.FD, line: []u8, files := LOG_FILES) -> bool {
	log := open_log(files, logs, len(line))
	if log.state == .Rotate {
		// The name must still be the file that was judged, and still be bad.
		st: posix.stat_t
		if files.status(files.user, logs, LOG_NAME, &st) != .OK {return false}
		if st.st_dev != log.dev || st.st_ino != log.ino || !rotatable(&st, len(line)) {return false}
		if log_renameat(i32(logs), LOG_NAME, i32(logs), ROTATED_NAME) != 0 {return false}
		log = open_log(files, logs, len(line))
	}
	if log.state != .Ready {return false}
	done, interrupted := 0, 0
	for done < len(line) {
		n := posix.write(log.fd, raw_data(line[done:]), uint(len(line[done:])))
		if n < 0 && posix.errno() == .EINTR && interrupted < EINTR_LIMIT {
			interrupted += 1
			continue
		}
		if n <= 0 {
			_ = posix.ftruncate(log.fd, log.size) // never leave a partial line
			_ = files.close(files.user, log.fd) // failed already
			return false
		}
		done += int(n)
	}
	return files.close(files.user, log.fd)
}
