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
Source_State :: struct {
	reader: ^Reader,
	local: ^Local,
	overview: Overview_Cache,
	allocator: mem.Allocator,
}

@(private)
source_open :: proc(env: appmodel.Env, a: mem.Allocator) -> (rawptr, bool) {
	s, err := new(Source_State, a)
	if err != nil {return nil, false}
	s.allocator = a
	ok: bool
	s.reader, ok = reader_open(native_store(), env.home, a)
	if !ok {free(s, a); return nil, false}
	s.local, ok = local_open(env.home, a)
	if !ok {reader_close(s.reader); free(s, a); return nil, false}
	return s, true
}

@(private)
Overview_Cache :: struct {
	entries: [MAX_ENTRIES]Entry,
	services: [MAX_SERVICES]Service,
	count, service_count, skipped: int,
	cut, absent: bool,
}

@(private)
save_overview :: proc(cache: ^Overview_Cache, data: ^Data) {
	cache.count = copy(cache.entries[:], data.entries)
	cache.service_count = copy(cache.services[:], data.services)
	cache.skipped, cache.cut, cache.absent = data.skipped, data.cut, data.absent
}

@(private)
load_overview :: proc(cache: ^Overview_Cache, draft: ^appmodel.Draft) -> (^Data, bool) {
	data, ok := appmodel.draft_new(draft, Data)
	if !ok {return nil, false}
	entries, entry_err := make([]Entry, cache.count, draft.allocator)
	services, service_err := make([]Service, cache.service_count, draft.allocator)
	if entry_err != nil || service_err != nil {return nil, false}
	copy(entries, cache.entries[:cache.count])
	copy(services, cache.services[:cache.service_count])
	data^ = {entries = entries, services = services, skipped = cache.skipped, cut = cache.cut, absent = cache.absent}
	return data, true
}

@(private)
source_read :: proc(state: rawptr, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	s := (^Source_State)(state)
	local_poll(s.local)
	if full {s.local.prompt = {}}
	status := reader_read(s.reader, full, stop, draft, problem)
	if status == .Published {save_overview(&s.overview, (^Data)(draft.data))}
	if !s.local.enabled {return status}
	if stop != nil && appservice.signal_stopped(stop) {return .Unchanged}
	data: ^Data
	ok := true
	if status == .Published {
		data = (^Data)(draft.data)
	} else {
		data, ok = load_overview(&s.overview, draft)
	}
	if ok {
		if status == .Failed || status == .Damaged {data.overview_problem = problem^}
		ok = local_publish(s.local, data, draft.allocator)
	}
	if !ok {
		s.local.valid = false
		clear_selection(s.local)
		appmodel.problem_set(problem, "Local Operations could not publish a fresh view.")
		return .Failed
	}
	return .Published
}

@(private)
source_act :: proc(state: rawptr, action: appmodel.Action, stop: ^appservice.Signal) -> u8 {
	if action.verb < u8(Local_Verb.Connect) || action.verb > u8(Local_Verb.Seek) {return appmodel.CODE_UNSUPPORTED}
	return u8(local_action((^Source_State)(state).local, action, stop))
}

@(private)
source_close :: proc(state: rawptr) {
	s := (^Source_State)(state)
	local_close(s.local)
	reader_close(s.reader)
	free(s, s.allocator)
}
