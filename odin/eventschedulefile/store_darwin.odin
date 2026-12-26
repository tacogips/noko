#+build darwin
package eventschedulefile

// Descriptor relative access to ROOT/events.json. Every component is opened
// without following links. ROOT and the file must be owned by the caller and
// private. Writers hold an exclusive advisory lock on the ROOT descriptor,
// which stays valid across replacement of the file. Replacement is a synced
// same directory temporary file, a final snapshot comparison, an atomic rename
// and a directory sync. Reads take no lock and create nothing. A reader that
// opened a file which was replaced before it was examined opens the new one.

import "core:mem"
import "core:sys/posix"
import "core:time"
import es "../eventschedules"

foreign import esf_libc "system:c"

@(default_calling_convention = "c")
foreign esf_libc {
	@(private, link_name = "__error")
	esf_errno :: proc() -> ^i32 ---
	@(private, link_name = "openat")
	esf_openat :: proc(dir: i32, path: cstring, flags: i32, #c_vararg args: ..any) -> i32 ---
	@(private, link_name = "read")
	esf_read :: proc(fd: i32, buf: rawptr, n: int) -> int ---
	@(private, link_name = "write")
	esf_write :: proc(fd: i32, buf: rawptr, n: int) -> int ---
	@(private, link_name = "fsync")
	esf_fsync :: proc(fd: i32) -> i32 ---
	@(private, link_name = "fcntl")
	esf_fcntl :: proc(fd: i32, cmd: i32, #c_vararg args: ..any) -> i32 ---
	@(private, link_name = "flock")
	esf_flock :: proc(fd: i32, op: i32) -> i32 ---
	@(private, link_name = "renameat")
	esf_renameat :: proc(from_dir: i32, from: cstring, to_dir: i32, to: cstring) -> i32 ---
	@(private, link_name = "unlinkat")
	esf_unlinkat :: proc(dir: i32, path: cstring, flags: i32) -> i32 ---
	@(private, link_name = "fchmod")
	esf_fchmod :: proc(fd: i32, mode: u16) -> i32 ---
	@(private, link_name = "close")
	esf_close :: proc(fd: i32) -> i32 ---
}

@(private)
O_RDONLY :: 0x0
@(private)
O_WRONLY :: 0x1
@(private)
O_NONBLOCK :: 0x4
@(private)
O_NOFOLLOW :: 0x100
@(private)
O_CREAT :: 0x200
@(private)
O_EXCL :: 0x800
@(private)
O_DIRECTORY :: 0x100000
@(private)
O_CLOEXEC :: 0x1000000
@(private)
LOCK_EX_NB :: 2 | 4
@(private)
F_FULLFSYNC :: 51
@(private)
EINTR :: 4
@(private)
EWOULDBLOCK :: 35
@(private)
LOCK_POLLS :: 200
@(private)
LOCK_WAIT :: 25 * time.Millisecond
@(private)
PATH_LIMIT :: 1000
@(private)
NAME_LIMIT :: 255
@(private)
DIAGNOSTIC_LIMIT :: 16 * 1024
@(private)
CONFIG_NAME :: cstring("events.json")

Status :: enum u8 {
	Ok,
	Unreadable,
	Invalid,
	Rejected,
	Not_Found,
	Time_Range,
	Busy,
	Lock_Unsupported,
	Stale,
	Write_Failed,
	Durability_Unknown, // the change is visible, its durability is unconfirmed
	Out_Of_Memory,
}

// Rows and the failure text are owned by the result until result_destroy.
Result :: struct {
	rows:      []es.Row,
	message:   string,
	strings:   []u8,
	owned:     []u8,
	allocator: mem.Allocator,
}

result_destroy :: proc(r: ^Result) {
	if r.allocator.procedure != nil {
		delete(r.rows, r.allocator)
		delete(r.strings, r.allocator)
		delete(r.owned, r.allocator)
	}
	r^ = {}
}

// Fault points for the package tests. Production passes the zero value.
@(private)
Step :: enum u8 {
	Temp_Create,
	Short_Write,
	File_Sync,
	Close,
	Rename,
	Dir_Sync,
}

@(private)
Hooks :: struct {
	after_open:    proc(data: rawptr), // events.json is open and not yet examined
	faults:        bit_set[Step],
	before_rename: proc(data: rawptr),
	data:          rawptr,
}

@(private)
Identity :: struct {
	dev, ino: u64,
}

@(private)
path_ok :: proc(path: string) -> bool {
	if len(path) < 2 || len(path) > PATH_LIMIT || path[0] != '/' || path[len(path) - 1] == '/' {
		return false
	}
	start := 1
	for i in 1 ..= len(path) {
		if i != len(path) && path[i] != '/' {
			if path[i] == 0 {
				return false
			}
			continue
		}
		part := path[start:i]
		start = i + 1
		if len(part) == 0 || len(part) > NAME_LIMIT || part == "." || part == ".." {
			return false
		}
	}
	return true
}

@(private)
meta_of :: proc(fd: i32) -> (meta: es.File_Meta, id: Identity, size: i64, ok: bool) {
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK {
		return {}, {}, 0, false
	}
	meta = es.File_Meta {
		is_dir     = posix.S_ISDIR(s.st_mode),
		is_regular = posix.S_ISREG(s.st_mode),
		owner      = u32(s.st_uid),
		caller     = u32(posix.geteuid()),
		mode       = u32(transmute(u16)s.st_mode) & 0o7777,
		links      = u64(s.st_nlink),
	}
	return meta, Identity{u64(s.st_dev), u64(s.st_ino)}, i64(s.st_size), true
}

@(private)
open_root :: proc(path: string) -> (fd: i32, id: Identity, ok: bool) {
	if !path_ok(path) {
		return -1, {}, false
	}
	cur := esf_openat(-2, "/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
	if cur < 0 {
		return -1, {}, false
	}
	start := 1
	for i in 1 ..= len(path) {
		if i != len(path) && path[i] != '/' {
			continue
		}
		name: [NAME_LIMIT + 1]u8
		copy(name[:], path[start:i])
		start = i + 1
		following := esf_openat(cur, cstring(&name[0]), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
		esf_close(cur)
		if following < 0 {
			return -1, {}, false
		}
		cur = following
	}
	meta, identity, _, stat_ok := meta_of(cur)
	if !stat_ok || !es.root_admitted(meta) {
		esf_close(cur)
		return -1, {}, false
	}
	return cur, identity, true
}

@(private)
read_exact :: proc(fd: i32, buf: []u8) -> bool {
	done, interrupted := 0, 0
	for {
		probe: [1]u8
		full := done == len(buf)
		into: rawptr = &probe[0]
		want := 1
		if !full {
			into, want = raw_data(buf[done:]), len(buf) - done
		}
		n := esf_read(fd, into, want)
		if n < 0 {
			if esf_errno()^ != EINTR || interrupted >= 64 {
				return false
			}
			interrupted += 1
			continue
		}
		if full {
			return n == 0
		}
		if n == 0 {
			return false
		}
		done += n
	}
}

@(private)
Snapshot_Error :: enum u8 {
	None,
	Missing,
	Unsafe,
	Too_Large,
	Read,
	Memory,
	Replaced, // a reader saw only files that a replacement had unlinked
}

// Opens of a reader that finds its file already replaced.
@(private)
SNAPSHOT_ATTEMPTS :: 4

// One complete private snapshot of events.json below the pinned root.
@(private)
snapshot :: proc(root: i32, allocator: mem.Allocator, reader := false, hooks := Hooks{}) -> (data: []u8, id: Identity, mode: u32, err: Snapshot_Error) {
	for _ in 0 ..< SNAPSHOT_ATTEMPTS {
		fd := esf_openat(root, CONFIG_NAME, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
		if fd < 0 {
			return nil, {}, 0, .Missing if esf_errno()^ == 2 else .Unsafe
		}
		// Runs at the end of each attempt.
		defer esf_close(fd)
		if hooks.after_open != nil {
			hooks.after_open(hooks.data)
		}
		meta, identity, size, ok := meta_of(fd)
		if !ok {
			return nil, {}, 0, .Unsafe
		}
		if !es.file_admitted(meta) {
			// No name left, and admitted in every other respect: a rename
			// replaced the file after the open. Its bytes are never accepted.
			linked := meta
			linked.links = 1
			if !reader || meta.links != 0 || !es.file_admitted(linked) {
				return nil, {}, 0, .Unsafe
			}
			continue
		}
		if size < 0 || size > MAX_DOCUMENT {
			return nil, {}, 0, .Too_Large
		}
		bytes, alloc_err := make([]u8, int(size), allocator)
		if alloc_err != nil {
			return nil, {}, 0, .Memory
		}
		if !read_exact(fd, bytes) {
			delete(bytes, allocator)
			return nil, {}, 0, .Read
		}
		return bytes, identity, meta.mode, .None
	}
	return nil, {}, 0, .Replaced
}

@(private)
say :: proc(r: ^Result, prefix, detail: string, status: Status) -> Status {
	total := len(prefix) + len(detail)
	buf, err := make([]u8, total, r.allocator)
	if err != nil {
		r.message = "out of memory"
		return .Out_Of_Memory
	}
	n := copy(buf, prefix)
	copy(buf[n:], detail)
	r.owned = buf
	r.message = string(buf)
	return status
}

// Reads, decodes and validates the whole file.
@(private)
load :: proc(r: ^Result, root: i32, path: string, l: ^Loaded, reader: bool, hooks: Hooks) -> (id: Identity, mode: u32, status: Status) {
	data, identity, file_mode, err := snapshot(root, r.allocator, reader, hooks)
	switch err {
	case .Missing:
		return {}, 0, say(r, "cannot read event configuration", ": no events.json", .Unreadable)
	case .Unsafe:
		return {}, 0, say(r, "cannot read event configuration", ": events.json is not a private regular file", .Unreadable)
	case .Read:
		return {}, 0, say(r, "cannot read event configuration", ": read failed", .Unreadable)
	case .Too_Large:
		return {}, 0, say(r, "invalid event configuration", ": exceeded resource bounds", .Invalid)
	case .Memory:
		return {}, 0, say(r, "out of memory", "", .Out_Of_Memory)
	case .Replaced:
		return {}, 0, say(r, "event configuration changed during read", "", .Stale)
	case .None:
	}
	switch load_bytes(l, data, r.allocator) {
	case .Invalid:
		return {}, 0, say(r, "invalid event configuration: ", l.parser.reason, .Invalid)
	case .Out_Of_Memory:
		return {}, 0, say(r, "out of memory", "", .Out_Of_Memory)
	case .Ok:
	}
	diagnostics: [DIAGNOSTIC_LIMIT]u8
	report := es.Report{buf = diagnostics[:]}
	if !es.validate(&l.config, path, &report) {
		return {}, 0, say(r, es.report_text(&report), "", .Rejected)
	}
	return identity, file_mode, .Ok
}

// Copies the selected rows into storage owned by the result.
@(private)
collect :: proc(r: ^Result, sources: []es.Source, id: string, has_id: bool, now: i64) -> Status {
	count, bytes := 0, 0
	for source in sources {
		if es.selected(source, id, has_id) {
			count += 1
			bytes += len(source.id) + len(source.schedule)
		}
	}
	if has_id && count == 0 {
		return say(r, "schedule not found", "", .Not_Found)
	}
	err: mem.Allocator_Error
	r.rows, err = make([]es.Row, count, r.allocator)
	if err != nil {
		return say(r, "out of memory", "", .Out_Of_Memory)
	}
	r.strings, err = make([]u8, bytes, r.allocator)
	if err != nil {
		return say(r, "out of memory", "", .Out_Of_Memory)
	}
	at, used := 0, 0
	for source in sources {
		if !es.selected(source, id, has_id) {
			continue
		}
		row, ok := es.row_of(source, now)
		if !ok {
			return say(r, "schedule time is not representable", "", .Time_Range)
		}
		start := used
		used += copy(r.strings[used:], source.id)
		row.id = string(r.strings[start:used])
		start = used
		used += copy(r.strings[used:], source.schedule)
		row.schedule = string(r.strings[start:used])
		r.rows[at] = row
		at += 1
	}
	return .Ok
}

// Lists every cron source, or the one with id when has_id.
read :: proc(path: string, id: string, has_id: bool, now: i64, allocator := context.allocator) -> (Result, Status) {
	return read_with(path, id, has_id, now, {}, allocator)
}

@(private)
read_with :: proc(path: string, id: string, has_id: bool, now: i64, hooks: Hooks, allocator: mem.Allocator) -> (result: Result, status: Status) {
	result.allocator = allocator
	root, _, ok := open_root(path)
	if !ok {
		status = say(&result, "cannot read event configuration", ": event root is missing or not a private directory", .Unreadable)
		return
	}
	defer esf_close(root)
	l: Loaded
	defer loaded_destroy(&l)
	_, _, status = load(&result, root, path, &l, true, hooks)
	if status != .Ok {
		return
	}
	status = collect(&result, l.config.sources, id, has_id, now)
	return
}

@(private)
sync_fd :: proc(fd: i32) -> bool {
	return esf_fcntl(fd, F_FULLFSYNC) == 0 || esf_fsync(fd) == 0
}

@(private)
write_exact :: proc(fd: i32, data: []u8) -> bool {
	done, interrupted := 0, 0
	for done < len(data) {
		n := esf_write(fd, raw_data(data[done:]), len(data) - done)
		if n < 0 {
			if esf_errno()^ != EINTR || interrupted >= 64 {
				return false
			}
			interrupted += 1
			continue
		}
		if n == 0 {
			return false
		}
		done += n
	}
	return true
}

// The original bytes with only the target's paused token changed or inserted.
@(private)
patch :: proc(l: ^Loaded, target: int, allocator: mem.Allocator) -> (out: []u8, ok: bool) {
	p := &l.parser
	object := l.nodes_of[target]
	from, to: int
	text: string
	if i, found := member(p, object, "paused"); found {
		from, to, text = p.nodes[i].start, p.nodes[i].end, "true"
	} else {
		last := p.nodes[object].first
		for p.nodes[last].sibling != 0 {
			last = p.nodes[last].sibling
		}
		from, to, text = p.nodes[last].end, p.nodes[last].end, `,"paused":true`
	}
	buf, err := make([]u8, from + len(text) + len(p.data) - to, allocator)
	if err != nil {
		return nil, false
	}
	n := copy(buf, p.data[:from])
	n += copy(buf[n:], text)
	copy(buf[n:], p.data[to:])
	return buf, true
}

@(private)
temp_name :: proc(buf: []u8) -> cstring {
	n := copy(buf, ".events.json.tmp.")
	v := u64(posix.getpid()) ~ u64(time.to_unix_nanoseconds(time.now())) << 16
	for _ in 0 ..< 16 {
		digit := "0123456789abcdef"
		buf[n] = digit[v & 15]
		v >>= 4
		n += 1
	}
	buf[n] = 0
	return cstring(raw_data(buf))
}

// Replaces events.json if the snapshot is still current.
@(private)
replace :: proc(r: ^Result, root: i32, root_id: Identity, path: string, old: []u8, file_id: Identity, mode: u32, updated: []u8, hooks: Hooks) -> Status {
	name_buf: [64]u8
	name := temp_name(name_buf[:])
	fd := i32(-1)
	if .Temp_Create not_in hooks.faults {
		fd = esf_openat(root, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, i32(0o600))
	}
	if fd < 0 {
		return say(r, "cannot update event configuration", ": temporary file creation failed", .Write_Failed)
	}
	// Only the entry created above is ever removed.
	renamed := false
	defer if !renamed {
		esf_unlinkat(root, name, 0)
	}
	written := esf_fchmod(fd, u16(mode & 0o600)) == 0
	if .Short_Write in hooks.faults {
		_ = write_exact(fd, updated[:len(updated) / 2])
		written = false
	} else {
		written = written && write_exact(fd, updated)
	}
	synced := written && .File_Sync not_in hooks.faults && sync_fd(fd)
	closed := esf_close(fd) == 0 && .Close not_in hooks.faults
	if !written || !synced || !closed {
		return say(r, "cannot update event configuration", ": write failed", .Write_Failed)
	}
	if hooks.before_rename != nil {
		hooks.before_rename(hooks.data)
	}
	again, again_id, ok := open_root(path)
	if ok {
		esf_close(again)
	}
	current, current_id, _, err := snapshot(root, r.allocator)
	defer delete(current, r.allocator)
	if err == .Memory {
		return say(r, "out of memory", "", .Out_Of_Memory)
	}
	if !es.snapshot_current(ok && again_id == root_id, current_id == file_id, err == .None, string(current) == string(old)) {
		return say(r, "event configuration changed during cancel", "", .Stale)
	}
	renamed = .Rename not_in hooks.faults && esf_renameat(root, name, root, CONFIG_NAME) == 0
	directory_synced := renamed && .Dir_Sync not_in hooks.faults && sync_fd(root)
	switch es.commit_outcome(renamed, directory_synced) {
	case .Refused:
		return say(r, "cannot update event configuration", ": rename failed", .Write_Failed)
	case .Durability_Unknown:
		return say(r, "schedule cancel committed but durability is unknown", "", .Durability_Unknown)
	case .Durable:
	}
	return .Ok
}

@(private)
lock_root :: proc(fd: i32) -> Status {
	for _ in 0 ..< LOCK_POLLS {
		if esf_flock(fd, LOCK_EX_NB) == 0 {
			return .Ok
		}
		switch esf_errno()^ {
		case EINTR:
		case EWOULDBLOCK:
			time.sleep(LOCK_WAIT)
		case:
			return .Lock_Unsupported
		}
	}
	return .Busy
}

@(private)
cancel_with :: proc(path: string, id: string, now: i64, hooks: Hooks, allocator: mem.Allocator) -> (result: Result, status: Status) {
	result.allocator = allocator
	root, root_id, ok := open_root(path)
	if !ok {
		status = say(&result, "cannot read event configuration", ": event root is missing or not a private directory", .Unreadable)
		return
	}
	// Closing the descriptor releases the lock on every path.
	defer esf_close(root)
	#partial switch lock_root(root) {
	case .Ok:
	case .Busy:
		status = say(&result, "event configuration is busy", "", .Busy)
		return
	case:
		status = say(&result, "cannot lock event configuration", "", .Lock_Unsupported)
		return
	}
	l: Loaded
	defer loaded_destroy(&l)
	file_id, mode, loaded := load(&result, root, path, &l, false, hooks)
	if loaded != .Ok {
		status = loaded
		return
	}
	decision, target := es.cancel_decide(l.config.sources, id)
	switch decision {
	case .Not_Found:
		status = say(&result, "schedule not found", "", .Not_Found)
		return
	case .Already_Paused:
		status = collect(&result, l.config.sources, id, true, now)
		if status != .Ok {
			return
		}
		// A retry confirms the durability of the state it reports.
		fd := esf_openat(root, CONFIG_NAME, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
		durable := fd >= 0 && sync_fd(fd)
		if fd >= 0 {
			esf_close(fd)
		}
		if !durable || .Dir_Sync in hooks.faults || !sync_fd(root) {
			status = say(&result, "schedule is paused but durability is unknown", "", .Durability_Unknown)
		}
		return
	case .Pause:
	}
	patched, patched_ok := patch(&l, target, allocator)
	if !patched_ok {
		status = say(&result, "out of memory", "", .Out_Of_Memory)
		return
	}
	// check owns patched from here.
	check: Loaded
	defer loaded_destroy(&check)
	switch load_bytes(&check, patched, allocator) {
	case .Out_Of_Memory:
		status = say(&result, "out of memory", "", .Out_Of_Memory)
		return
	case .Invalid:
		status = say(&result, "cannot update event configuration", ": result exceeds bounds", .Write_Failed)
		return
	case .Ok:
	}
	if !es.only_pause_changed(l.config.sources, check.config.sources, target) {
		status = say(&result, "cannot update event configuration", ": unexpected change", .Write_Failed)
		return
	}
	// Output is prepared before the commit point.
	status = collect(&result, check.config.sources, id, true, now)
	if status != .Ok {
		return
	}
	status = replace(&result, root, root_id, path, l.parser.data, file_id, mode, patched, hooks)
	return
}

// Pauses the cron source with exactly this id and returns its row.
cancel :: proc(path: string, id: string, now: i64, allocator := context.allocator) -> (Result, Status) {
	return cancel_with(path, id, now, {}, allocator)
}
