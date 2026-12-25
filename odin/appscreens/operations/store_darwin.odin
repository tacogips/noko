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
	defer posix.close(posix.FD(app))
	fd = posix.openat(posix.FD(app), "logs", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return -1, state_of_errno(posix.errno())}
	return fd, .Read
}

// A regular private file of this user with one link, on the device of its
// folder. The caller closes fd when state is Read.
@(private)
open_private :: proc(home: string, which: Which) -> (fd: posix.FD, st: posix.stat_t, state: File_State) {
	folder, found := open_logs(home)
	if found != .Read {return -1, {}, found}
	defer posix.close(folder)
	parent: posix.stat_t
	if posix.fstat(folder, &parent) != .OK {return -1, {}, .Failed}
	fd = posix.openat(folder, file_name(which), {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return -1, {}, state_of_errno(posix.errno())}
	if posix.fstat(fd, &st) != .OK {
		posix.close(fd)
		return -1, {}, .Failed
	}
	if !posix.S_ISREG(st.st_mode) || st.st_uid != posix.geteuid() ||
	   u32(transmute(posix._mode_t)st.st_mode) & 0o7777 != 0o600 || st.st_nlink != 1 ||
	   st.st_dev != parent.st_dev || st.st_size < 0 {
		posix.close(fd)
		return -1, {}, .Refused
	}
	return fd, st, .Read
}

@(private)
native_stamp :: proc(user: rawptr, home: string, which: Which) -> (Stamp, File_State) {
	fd, st, state := open_private(home, which)
	if state != .Read {return {}, state}
	posix.close(fd)
	return {
		device      = u64(st.st_dev),
		inode       = u64(st.st_ino),
		size        = u64(st.st_size),
		seconds     = i64(st.st_mtim.tv_sec),
		nanoseconds = i64(st.st_mtim.tv_nsec),
	}, .Read
}

// The log may grow while it is read; a torn last line is left to the reader.
@(private)
native_tail :: proc(user: rawptr, home: string, which: Which, buf: []u8) -> (n: int, whole: bool, state: File_State) {
	fd, st, found := open_private(home, which)
	if found != .Read {return 0, false, found}
	defer posix.close(fd)
	size := i64(st.st_size)
	want := int(min(size, i64(len(buf))))
	offset := size - i64(want)
	for n < want {
		got := posix.pread(fd, raw_data(buf[n:]), uint(want - n), posix.off_t(offset + i64(n)))
		if got < 0 && posix.errno() == .EINTR {continue}
		if got < 0 {return 0, false, .Failed}
		if got == 0 {break}
		n += int(got)
	}
	return n, offset == 0, .Read
}

native_store :: proc() -> Store {
	return Store{stamp = native_stamp, tail = native_tail}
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
