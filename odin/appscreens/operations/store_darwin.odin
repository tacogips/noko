#+build darwin
// The production store: logs/supervisor.jsonl and its rotated file below the
// application root, read only.
package operations_screen

import "core:mem"
import "core:sys/posix"

import appmodel "../../appmodel"
import appservice "../../appservice"
import approot "../../approot"

@(private)
state_of_errno :: proc(e: posix.Errno) -> File_State {
	#partial switch e {
	case .ENOENT: return .Missing
	case .ELOOP, .ENOTDIR, .EACCES: return .Refused
	}
	return .Failed
}

@(private)
file_name :: proc(which: Which) -> cstring {
	switch which {
	case .Current: return "supervisor.jsonl"
	case .Rotated: return "supervisor.jsonl.1"
	}
	return "supervisor.jsonl"
}

// The state after a close on the way out: a failed one is not told apart from
// an unreadable log, whatever was found before.
@(private)
closed_state :: proc "contextless" (closed: bool, state: File_State) -> File_State {
	return state if closed else .Failed
}

// The logs folder. The caller closes fd when state is Read.
@(private)
open_logs :: proc(home: string) -> (fd: posix.FD, state: File_State) {
	app, status, _ := approot.open_explained(home, .App, false)
	switch status {
	case .Ready:
	case .Absent: return -1, .Missing
	case .Unsafe: return -1, .Refused
	case .No_Home, .IO: return -1, .Failed
	}
	fd = posix.openat(posix.FD(app), "logs", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	// errno is read before the close can change it.
	state = .Read if fd >= 0 else state_of_errno(posix.errno())
	state = closed_state(posix.close(posix.FD(app)) == .OK, state)
	if state != .Read && fd >= 0 {
		posix.close(fd) // Failed already
		fd = -1
	}
	return fd, state
}

// A regular private file of this user with one link, on the device of its
// folder. One without a link was replaced after it was opened.
@(private)
log_state :: proc(st: ^posix.stat_t, device: u64, user: posix.uid_t) -> File_State {
	if !posix.S_ISREG(st.st_mode) || st.st_uid != user ||
	   u32(transmute(posix._mode_t)st.st_mode) & 0o7777 != 0o600 ||
	   u64(st.st_dev) != device || st.st_size < 0 {
		return .Refused
	}
	switch st.st_nlink {
	case 0: return .Replaced
	case 1: return .Read
	}
	return .Refused
}

@(private)
inspect_log :: proc(fd: posix.FD, device: u64) -> (Stamp, File_State) {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {return {}, .Failed}
	state := log_state(&st, device, posix.geteuid())
	if state != .Read {return {}, state}
	return {
		device      = u64(st.st_dev),
		inode       = u64(st.st_ino),
		size        = u64(st.st_size),
		seconds     = i64(st.st_mtim.tv_sec),
		nanoseconds = i64(st.st_mtim.tv_nsec),
	}, .Read
}

@(private)
native_folder :: proc(user: rawptr, home: string) -> (Log_Folder, File_State) {
	fd, state := open_logs(home)
	if state != .Read {return {}, state}
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		posix.close(fd) // Failed already
		return {}, .Failed
	}
	return {fd = i32(fd), device = u64(st.st_dev)}, .Read
}

@(private)
native_open :: proc(user: rawptr, folder: Log_Folder, which: Which) -> (i32, Stamp, File_State) {
	fd := posix.openat(posix.FD(folder.fd), file_name(which), {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return -1, {}, state_of_errno(posix.errno())}
	stamp, state := inspect_log(fd, folder.device)
	if state != .Read {
		return -1, {}, closed_state(native_close(nil, i32(fd)), state)
	}
	return i32(fd), stamp, .Read
}

// Interrupted reads in a row before the read is given up.
@(private)
MAX_INTERRUPTS :: 64

// The log may grow while it is read; a torn last line is left to the reader.
@(private)
native_tail :: proc(user: rawptr, fd: i32, size: u64, buf: []u8) -> (n: int, whole: bool, state: File_State) {
	want := int(min(size, u64(len(buf))))
	offset := i64(size) - i64(want)
	interrupted := 0
	for n < want {
		got := posix.pread(posix.FD(fd), raw_data(buf[n:]), uint(want - n), posix.off_t(offset + i64(n)))
		if got < 0 && posix.errno() == .EINTR && interrupted < MAX_INTERRUPTS {
			interrupted += 1
			continue
		}
		if got < 0 {return 0, false, .Failed}
		if got == 0 {break}
		interrupted = 0
		n += int(got)
	}
	return n, offset == 0, .Read
}

@(private)
native_close :: proc(user: rawptr, fd: i32) -> bool {
	return posix.close(posix.FD(fd)) == .OK
}

native_store :: proc() -> Store {
	return Store{folder = native_folder, open = native_open, tail = native_tail, close = native_close}
}

@(private)
source_open :: proc(env: appmodel.Env, a: mem.Allocator) -> (rawptr, bool) {
	r, ok := reader_open(native_store(), env.home, a)
	return r, ok
}

@(private)
source_read :: proc(state: rawptr, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	return reader_read((^Reader)(state), full, stop, draft, problem)
}

@(private)
source_close :: proc(state: rawptr) {
	reader_close((^Reader)(state))
}
