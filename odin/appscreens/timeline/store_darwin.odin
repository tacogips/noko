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

// The calls whose failure decides whether an observation counts. Store.user
// points to one in a check and is nil in the production store.
@(private)
Calls :: struct {
	user:  rawptr, // lifetime: the maker's, as long as the store
	close: proc(user: rawptr, fd: i32) -> bool, // the number is gone either way
	read:  proc(user: rawptr, fd: i32, buf: []u8) -> (n: int, error: posix.Errno),
}

@(private)
native_close :: proc(user: rawptr, fd: i32) -> bool {
	return posix.close(posix.FD(fd)) == .OK
}

// n is negative on an error, which error then names.
@(private)
native_read :: proc(user: rawptr, fd: i32, buf: []u8) -> (int, posix.Errno) {
	n := posix.read(posix.FD(fd), raw_data(buf), uint(len(buf)))
	if n < 0 {return -1, posix.errno()}
	return int(n), .NONE
}

@(private)
calls_of :: proc(user: rawptr) -> Calls {
	if user != nil {return (^Calls)(user)^}
	return {close = native_close, read = native_read}
}

// The state of an observation once a descriptor under it is closed, which is
// tried once. After a failed close neither what was read nor an absence counts;
// an earlier refusal or failure stays.
@(private)
released :: proc(calls: Calls, fd: posix.FD, state: File_State) -> File_State {
	if calls.close(calls.user, i32(fd)) || (state != .Read && state != .Missing) {return state}
	return .Failed
}

// runs/<N>. The caller closes fd when state is Read.
@(private)
open_run :: proc(calls: Calls, home: string, run: u64) -> (fd: posix.FD, state: File_State) {
	runs, status, _ := approot.open_explained(home, .Runs, false)
	switch status {
	case .Ready:
	case .Absent: return -1, .Missing
	case .Unsafe: return -1, .Refused
	case .No_Home, .IO: return -1, .Failed
	}
	digits: [runhome.MAX_NAME]u8
	text := runhome.number_text(run, &digits)
	name: [runhome.MAX_NAME + 1]u8
	copy(name[:runhome.MAX_NAME], text)
	fd = posix.openat(posix.FD(runs), cstring(&name[0]), FOLDER)
	// errno is read before the close can change it.
	state = .Read if fd >= 0 else state_of_errno(posix.errno())
	state = released(calls, posix.FD(runs), state)
	if state != .Read && fd >= 0 {
		_ = calls.close(calls.user, i32(fd)) // failed already
		fd = -1
	}
	return fd, state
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
stamp_below :: proc(calls: Calls, folder: posix.FD, run: u64) -> (stamp: Stamp, state: File_State) {
	store, inner := open_hex(folder, "", run)
	if inner != .Read {return {}, inner}
	st: posix.stat_t
	state = .Read
	if posix.fstatat(store, "journal", &st, {.SYMLINK_NOFOLLOW}) != .OK {state = state_of_errno(posix.errno())}
	state = released(calls, store, state)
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
native_stamp :: proc(user: rawptr, home: string, run: u64) -> (Stamp, File_State) {
	calls := calls_of(user)
	folder, state := open_run(calls, home, run)
	if state != .Read {return {}, state}
	stamp, below := stamp_below(calls, folder, run)
	below = released(calls, folder, below)
	if below != .Read {return {}, below}
	return stamp, .Read
}

// A header, and so the frames that observe saw, counts only with .None.
@(private)
native_journal :: proc(user: rawptr, home: string, run: u64, observe: runstore.Observer, ctx: rawptr) -> (rs.Header, runstore.Reason) {
	calls := calls_of(user)
	folder, state := open_run(calls, home, run)
	switch state {
	case .Read:
	case .Missing: return {}, .Missing
	case .Refused: return {}, .Policy
	case .Failed: return {}, .IO
	}
	header, _, status := runstore.committed(i32(folder), run, observe = observe, observe_ctx = ctx)
	if !calls.close(calls.user, i32(folder)) && (status.reason == .None || status.reason == .Missing) {
		return {}, .IO
	}
	return header, status.reason
}

// Interrupted reads in a row before a file is given up.
@(private)
MAX_INTERRUPTS :: 64

// The whole file of size bytes into buf, or fewer when it ends early.
@(private)
read_whole :: proc(calls: Calls, fd: posix.FD, buf: []u8, size: int) -> (done: int, ok: bool) {
	interrupted := 0
	for done < size {
		n, error := calls.read(calls.user, i32(fd), buf[done:size])
		if n < 0 {
			if error != .EINTR || interrupted >= MAX_INTERRUPTS {return 0, false}
			interrupted += 1
			continue
		}
		if n == 0 {break}
		interrupted = 0
		done += n
	}
	return done, true
}

@(private)
read_checked :: proc(calls: Calls, folder, fd: posix.FD, buf: []u8) -> (int, File_State) {
	parent, before, after: posix.stat_t
	if posix.fstat(folder, &parent) != .OK || posix.fstat(fd, &before) != .OK {return 0, .Failed}
	if !posix.S_ISREG(before.st_mode) || before.st_uid != posix.geteuid() ||
	   u32(transmute(posix._mode_t)before.st_mode) & 0o7777 != 0o600 || before.st_nlink != 1 ||
	   before.st_dev != parent.st_dev || before.st_size < 0 || i64(before.st_size) > i64(len(buf)) {
		return 0, .Refused
	}
	size := int(before.st_size)
	done, ok := read_whole(calls, fd, buf, size)
	if !ok || posix.fstat(fd, &after) != .OK {return 0, .Failed}
	if done != size || after.st_size != before.st_size || after.st_ino != before.st_ino {return 0, .Refused}
	return size, .Read
}

// A regular private file of this user with one link, on the device of its
// folder, no larger than buf.
@(private)
read_private :: proc(calls: Calls, folder: posix.FD, name: cstring, buf: []u8) -> (int, File_State) {
	fd := posix.openat(folder, name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return 0, state_of_errno(posix.errno())}
	n, state := read_checked(calls, folder, fd, buf)
	state = released(calls, fd, state)
	if state != .Read {return 0, state}
	return n, .Read
}

@(private)
native_file :: proc(user: rawptr, home: string, run: u64, name: string, buf: []u8) -> (int, File_State) {
	text: [80]u8
	if len(name) == 0 || len(name) >= len(text) {return 0, .Refused}
	for c in transmute([]u8)name {
		if c == '/' || c == 0 {return 0, .Refused}
	}
	copy(text[:], name)
	calls := calls_of(user)
	folder, state := open_run(calls, home, run)
	if state != .Read {return 0, state}
	n := 0
	host, inner := open_hex(folder, "h-", run)
	if inner == .Read {
		n, inner = read_private(calls, host, cstring(&text[0]), buf)
		inner = released(calls, host, inner)
	}
	inner = released(calls, folder, inner)
	if inner != .Read {return 0, inner}
	return n, .Read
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
	if ok {r.desktop, r.hub = env.desktop, env.desktop_hub}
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
