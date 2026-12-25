#+build darwin
// The production store: the run folders below the default root. Every step
// below runs/ is an openat without following a link, and every open is read
// only.
package timeline_screen

import "core:mem"
import "core:sys/posix"

import appmodel "../../appmodel"
import appservice "../../appservice"
import approot "../../approot"
import fr "../../flowrun"
import runhome "../../runhome"
import rs "../../runstate"
import runstore "../../runstore"

@(private)
FOLDER :: posix.O_Flags{.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}

@(private)
state_of_errno :: proc(e: posix.Errno) -> File_State {
	#partial switch e {
	case .ENOENT: return .Missing
	case .ELOOP, .ENOTDIR, .EACCES: return .Refused
	}
	return .Failed
}

// runs/<N>. The caller closes fd when state is Read.
@(private)
open_run :: proc(home: string, run: u64) -> (fd: posix.FD, state: File_State) {
	runs, status, _ := approot.open_explained(home, .Runs, false)
	switch status {
	case .Ready:
	case .Absent: return -1, .Missing
	case .Unsafe: return -1, .Refused
	case .No_Home, .IO: return -1, .Failed
	}
	defer posix.close(posix.FD(runs))
	digits: [runhome.MAX_NAME]u8
	text := runhome.number_text(run, &digits)
	name: [runhome.MAX_NAME + 1]u8
	copy(name[:runhome.MAX_NAME], text)
	fd = posix.openat(posix.FD(runs), cstring(&name[0]), FOLDER)
	if fd < 0 {return -1, state_of_errno(posix.errno())}
	return fd, .Read
}

// <prefix><16 hex digits of run> below parent.
@(private)
open_hex :: proc(parent: posix.FD, prefix: string, run: u64) -> (fd: posix.FD, state: File_State) {
	digits := "0123456789abcdef"
	name: [24]u8
	n := copy(name[:], prefix)
	for i in 0 ..< 16 {
		name[n + 15 - i] = digits[int((run >> uint(4 * i)) & 15)]
	}
	fd = posix.openat(parent, cstring(&name[0]), FOLDER)
	if fd < 0 {return -1, state_of_errno(posix.errno())}
	return fd, .Read
}

@(private)
native_stamp :: proc(user: rawptr, home: string, run: u64) -> (Stamp, File_State) {
	folder, state := open_run(home, run)
	if state != .Read {return {}, state}
	defer posix.close(folder)
	store, inner := open_hex(folder, "", run)
	if inner != .Read {return {}, inner}
	defer posix.close(store)
	st: posix.stat_t
	if posix.fstatat(store, "journal", &st, {.SYMLINK_NOFOLLOW}) != .OK {return {}, state_of_errno(posix.errno())}
	return {
		device      = u64(st.st_dev),
		inode       = u64(st.st_ino),
		size        = u64(st.st_size),
		seconds     = i64(st.st_mtim.tv_sec),
		nanoseconds = i64(st.st_mtim.tv_nsec),
	}, .Read
}

@(private)
native_journal :: proc(user: rawptr, home: string, run: u64, observe: runstore.Observer, ctx: rawptr) -> (rs.Header, runstore.Reason) {
	folder, state := open_run(home, run)
	switch state {
	case .Read:
	case .Missing: return {}, .Missing
	case .Refused: return {}, .Policy
	case .Failed: return {}, .IO
	}
	defer posix.close(folder)
	header, _, status := runstore.committed(i32(folder), run, observe = observe, observe_ctx = ctx)
	return header, status.reason
}

// A regular private file of this user with one link, on the device of its
// folder, no larger than buf.
@(private)
read_private :: proc(folder: posix.FD, name: cstring, buf: []u8) -> (int, File_State) {
	parent: posix.stat_t
	if posix.fstat(folder, &parent) != .OK {return 0, .Failed}
	fd := posix.openat(folder, name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return 0, state_of_errno(posix.errno())}
	defer posix.close(fd)
	before: posix.stat_t
	if posix.fstat(fd, &before) != .OK {return 0, .Failed}
	if !posix.S_ISREG(before.st_mode) || before.st_uid != posix.geteuid() ||
	   u32(transmute(posix._mode_t)before.st_mode) & 0o7777 != 0o600 || before.st_nlink != 1 ||
	   before.st_dev != parent.st_dev || before.st_size < 0 || i64(before.st_size) > i64(len(buf)) {
		return 0, .Refused
	}
	size := int(before.st_size)
	done := 0
	for done < size {
		n := posix.read(fd, raw_data(buf[done:]), uint(size - done))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n < 0 {return 0, .Failed}
		if n == 0 {break}
		done += int(n)
	}
	after: posix.stat_t
	if posix.fstat(fd, &after) != .OK {return 0, .Failed}
	if done != size || after.st_size != before.st_size || after.st_ino != before.st_ino {return 0, .Refused}
	return size, .Read
}

@(private)
native_file :: proc(user: rawptr, home: string, run: u64, name: string, buf: []u8) -> (int, File_State) {
	text: [80]u8
	if len(name) == 0 || len(name) >= len(text) {return 0, .Refused}
	for c in transmute([]u8)name {
		if c == '/' || c == 0 {return 0, .Refused}
	}
	copy(text[:], name)
	folder, state := open_run(home, run)
	if state != .Read {return 0, state}
	defer posix.close(folder)
	host, inner := open_hex(folder, "h-", run)
	if inner != .Read {return 0, inner}
	defer posix.close(host)
	return read_private(host, cstring(&text[0]), buf)
}

@(private)
native_now :: proc(user: rawptr) -> u64 {
	return fr.native_now_ms()
}

native_store :: proc() -> Store {
	return Store{stamp = native_stamp, journal = native_journal, file = native_file, now_ms = native_now}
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
source_act :: proc(state: rawptr, action: appmodel.Action, stop: ^appservice.Signal) -> u8 {
	return reader_act((^Reader)(state), action)
}

@(private)
source_close :: proc(state: rawptr) {
	reader_close((^Reader)(state))
}
