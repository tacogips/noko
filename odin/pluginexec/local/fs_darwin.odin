#+build darwin
// Bounded filesystem helpers. No path component named by a plugin is followed
// through a link. Allocations use context.allocator, which callers bind to a
// per-operation arena.
package pluginexec_local

import "base:runtime"
import "core:crypto/sha2"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:time"
import px ".."
import reg "../../pluginregistry"

foreign import pxl_libc "system:c"

@(default_calling_convention = "c")
foreign pxl_libc {
	@(private, link_name = "__error")
	pxl_errno :: proc() -> ^i32 ---
	@(private, link_name = "flock")
	pxl_flock :: proc(fd: i32, operation: i32) -> i32 ---
}

@(private)
ENOENT :: 2
@(private)
EINTR :: 4
@(private)
EIO :: 5
@(private)
EEXIST :: 17
@(private)
EWOULDBLOCK :: 35
@(private)
TYPE_MASK :: u32(0o170000)
@(private)
TYPE_DIR :: u32(0o040000)
@(private)
TYPE_FILE :: u32(0o100000)
@(private)
F_FULLFSYNC :: 51

@(private)
MAX_TREE_FILES :: 1024
@(private)
MAX_TREE_BYTES :: 32 * 1024 * 1024
@(private)
MAX_TREE_DEPTH :: 16

// One regular file of a plugin tree, held in memory between checks and writes.
@(private)
Tree_File :: struct {
	path:       string,
	executable: bool,
	data:       []u8,
}

// nil when it cannot be allocated, which every system call refuses.
@(private)
cstr :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s)
}

@(private)
join :: proc(parts: ..string) -> string {
	return strings.join(parts, "/")
}

// The fixture owns this bounded trace. Ordinary callers pass nil and do not record.
@(private)
Setup_Op :: enum {Claim, Canonical, Mkdir, Lstat, Open, Chmod, Write, Sync, Full_Sync, Stat, Close, Unlink, Cleanup}

@(private)
Setup_Row :: struct {
	op: Setup_Op,
	path: [posix.PATH_MAX]u8,
	path_len: int,
	fd: posix.FD,
	generation: int,
	flags: posix.O_Flags,
	command: posix.FCNTL_Cmd,
	mode: u16,
	data: [256]u8,
	offset, requested: int,
	result, error: int,
}

@(private)
Setup_Trace :: struct {
	rows: [64]Setup_Row,
	count: int,
	invalid: bool,
	open_fd: posix.FD,
	generation: int,
	open_live: bool,
	claimed: [posix.PATH_MAX]u8,
	claimed_len: int,
}

@(private)
setup_attempt :: proc(trace: ^Setup_Trace, op: Setup_Op, path := "", fd: posix.FD = -1,
                      flags: posix.O_Flags = {}, mode: u16 = 0, data: []u8 = nil, offset := 0,
                      command: posix.FCNTL_Cmd = {}) -> ^Setup_Row {
	if trace == nil {return nil}
	if trace.count >= len(trace.rows) || len(path) >= posix.PATH_MAX || len(data) > len(trace.rows[0].data) {
		trace.invalid = true
		return nil
	}
	row := &trace.rows[trace.count]
	trace.count += 1
	row.op = op
	row.path_len = copy(row.path[:], path)
	row.fd = fd
	row.flags = flags
	row.command = command
	row.mode = mode
	row.requested = copy(row.data[:], data)
	row.offset = offset
	if fd >= 0 {
		if !trace.open_live || trace.open_fd != fd {trace.invalid = true}
		row.generation = trace.generation
	}
	return row
}

@(private)
setup_result :: proc(row: ^Setup_Row, result: int, error := 0) {
	if row != nil {
		row.result = result
		row.error = error
	}
}

@(private)
canonical :: proc(path: string, trace: ^Setup_Trace = nil) -> (string, bool) {
	if path == "" || strings.index_byte(path, 0) >= 0 {return "", false}
	resolved: [posix.PATH_MAX + 1]u8
	name := cstr(path)
	if name == nil {return "", false}
	row := setup_attempt(trace, .Canonical, string(name))
	got := posix.realpath(name, raw_data(resolved[:]))
	setup_result(row, got == nil ? -1 : 0)
	if got == nil {return "", false}
	copied, copy_error := strings.clone(string(got))
	return copied, copy_error == nil
}

@(private)
mode_of :: proc(s: posix.stat_t) -> u32 {
	return u32(transmute(posix._mode_t)s.st_mode)
}

// What one lookup of a name found. Only ENOENT says that nothing is there.
@(private)
Presence :: enum u8 {
	Unknown,
	Absent,
	Present,
}

// io_error makes the lookup fail with EIO, for a test.
// lifetime: the C name lives in names.
@(private)
presence :: proc(path: string, names := context.allocator, io_error := false) -> Presence {
	if path == "" || strings.index_byte(path, 0) >= 0 {return .Unknown}
	name, name_error := strings.clone_to_cstring(path, names)
	if name_error != nil || name == nil {return .Unknown}
	s: posix.stat_t
	found := posix.lstat(name, &s)
	if io_error {
		found = .FAIL
		pxl_errno()^ = EIO
	}
	if found == .OK {return .Present}
	return pxl_errno()^ == ENOENT ? .Absent : .Unknown
}

@(private)
exists :: proc(path: string) -> bool {
	s: posix.stat_t
	return posix.lstat(cstr(path), &s) == .OK
}

@(private)
is_directory :: proc(path: string) -> bool {
	s: posix.stat_t
	return posix.stat(cstr(path), &s) == .OK && mode_of(s) & TYPE_MASK == TYPE_DIR
}

@(private)
is_regular :: proc(path: string) -> bool {
	s: posix.stat_t
	return posix.stat(cstr(path), &s) == .OK && mode_of(s) & TYPE_MASK == TYPE_FILE
}

@(private)
Read_Status :: enum u8 {
	Ok,
	Missing,
	Unsafe,
	Lost, // no memory for the name or the bytes: nothing is known of the file
}

// A single-link regular file of the caller that no one else can write. Missing
// is only said of the whole path: an empty, cut or unterminated one, as a lost
// allocation of the caller leaves behind, is Unsafe.
@(private)
read_file :: proc(path: string, limit: int, allocator := context.allocator) -> (data: []u8, mode: u32, status: Read_Status) {
	if path == "" || strings.index_byte(path, 0) >= 0 {return nil, 0, .Unsafe}
	name, name_error := strings.clone_to_cstring(path, allocator)
	if name_error != nil || name == nil {return nil, 0, .Lost}
	fd := posix.open(name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return nil, 0, pxl_errno()^ == ENOENT ? .Missing : .Unsafe}
	defer posix.close(fd)
	return read_open(fd, limit, nil, allocator)
}

// read_file for one name of an open directory. id names the file that was read.
@(private)
read_file_at :: proc(dir: posix.FD, leaf: string, limit: int, id: ^Object_Id = nil, allocator := context.allocator, names := runtime.Allocator{}) -> (data: []u8, mode: u32, status: Read_Status) {
	if leaf == "" || strings.index_byte(leaf, 0) >= 0 || strings.index_byte(leaf, '/') >= 0 {return nil, 0, .Unsafe}
	spelling := names.procedure != nil ? names : allocator
	name, name_error := strings.clone_to_cstring(leaf, spelling)
	if name_error != nil || name == nil {return nil, 0, .Lost}
	defer delete(name, spelling)
	fd := posix.openat(dir, name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return nil, 0, pxl_errno()^ == ENOENT ? .Missing : .Unsafe}
	defer posix.close(fd)
	return read_open(fd, limit, id, allocator)
}

// The checked bytes of an open file.
@(private)
read_open :: proc(fd: posix.FD, limit: int, id: ^Object_Id, allocator: runtime.Allocator) -> (data: []u8, mode: u32, status: Read_Status) {
	s: posix.stat_t
	if posix.fstat(fd, &s) != .OK {return nil, 0, .Unsafe}
	mode = mode_of(s)
	if mode & TYPE_MASK != TYPE_FILE || mode & 0o022 != 0 || s.st_nlink != 1 || u32(s.st_uid) != u32(posix.geteuid()) {
		return nil, 0, .Unsafe
	}
	if s.st_size < 0 || int(s.st_size) > limit {return nil, 0, .Unsafe}
	buf, buf_error := make([]u8, int(s.st_size) + 1, allocator)
	if buf_error != nil || len(buf) != int(s.st_size) + 1 {return nil, 0, .Lost}
	done := 0
	for done < len(buf) {
		// Declared first so the conversion does not type `len` as uint.
		remaining := len(buf) - done
		n := posix.read(fd, raw_data(buf[done:]), uint(remaining))
		if n < 0 {
			if pxl_errno()^ == EINTR {continue}
			return nil, 0, .Unsafe
		}
		if n == 0 {break}
		if int(n) > remaining {return nil, 0, .Unsafe}
		done += int(n)
	}
	if done != int(s.st_size) {return nil, 0, .Unsafe}
	if id != nil {id^ = object_id(s)}
	return buf[:done], mode, .Ok
}

// What one step down from an open directory found. Only ENOENT is a folder that
// is not there. A link, another kind of object, a refused name buffer, permission
// and every other failure are Failed: nothing is known of what is below.
@(private)
Descent :: enum u8 {
	Failed,
	Missing,
	Held,
}

// One directory below an open one, never through a link. The caller closes a
// Held fd.
@(private)
descend :: proc(parent: posix.FD, leaf: string, allocator := context.allocator) -> (fd: posix.FD, found: Descent) {
	if leaf == "" || leaf == "." || leaf == ".." || strings.index_byte(leaf, 0) >= 0 || strings.index_byte(leaf, '/') >= 0 {return -1, .Failed}
	name, name_error := strings.clone_to_cstring(leaf, allocator)
	if name_error != nil || name == nil {return -1, .Failed}
	defer delete(name, allocator)
	fd = posix.openat(parent, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd >= 0 {return fd, .Held}
	return -1, pxl_errno()^ == ENOENT ? .Missing : .Failed
}

// descend for a caller to which every other outcome is a refusal.
@(private)
dir_at :: proc(parent: posix.FD, leaf: string, allocator := context.allocator) -> (fd: posix.FD, ok: bool) {
	found: Descent
	fd, found = descend(parent, leaf, allocator)
	return fd, found == .Held
}

// The directory at an absolute canonical path, reached one component at a time
// so that none is followed through a link. The caller closes a Held fd.
@(private)
walk_dir :: proc(path: string) -> (fd: posix.FD, found: Descent) {
	if len(path) < 2 || path[0] != '/' {return -1, .Failed}
	current := posix.open("/", {.DIRECTORY, .CLOEXEC})
	if current < 0 {return -1, .Failed}
	rest := path[1:]
	for rest != "" {
		slash := strings.index_byte(rest, '/')
		part := rest if slash < 0 else rest[:slash]
		rest = "" if slash < 0 else rest[slash + 1:]
		next, step := descend(current, part)
		posix.close(current)
		if step != .Held {return -1, step}
		current = next
	}
	return current, .Held
}

// walk_dir for a caller to which a missing folder is a refusal too.
@(private)
open_bound_dir :: proc(path: string) -> (fd: posix.FD, ok: bool) {
	found: Descent
	fd, found = walk_dir(path)
	return fd, found == .Held
}

// Both descriptors name one object.
@(private)
same_object :: proc(a, b: posix.FD) -> bool {
	x, y: posix.stat_t
	return posix.fstat(a, &x) == .OK && posix.fstat(b, &y) == .OK && object_id(x) == object_id(y)
}

// path still leads to the directory held as fd.
@(private)
still_at :: proc(path: string, fd: posix.FD) -> bool {
	now := open_bound_dir(path) or_return
	defer posix.close(now)
	return same_object(now, fd)
}

@(private)
write_fd :: proc(fd: posix.FD, data: []u8, trace: ^Setup_Trace = nil) -> bool {
	done := 0
	for done < len(data) {
		remaining := len(data) - done
		row := setup_attempt(trace, .Write, fd = fd, data = data[done:], offset = done)
		n := posix.write(fd, raw_data(data[done:]), uint(remaining))
		error := n < 0 ? int(pxl_errno()^) : 0
		setup_result(row, int(n), error)
		if n < 0 && error == EINTR {continue}
		if n <= 0 || int(n) > remaining {return false}
		done += int(n)
	}
	return true
}

@(private)
full_sync :: proc(fd: posix.FD, trace: ^Setup_Trace = nil) -> bool {
	row := setup_attempt(trace, .Sync, fd = fd)
	synced := posix.fsync(fd)
	setup_result(row, int(synced))
	if synced != .OK {return false}
	command := transmute(posix.FCNTL_Cmd)i32(F_FULLFSYNC)
	full := setup_attempt(trace, .Full_Sync, fd = fd, command = command)
	result := posix.fcntl(fd, command)
	setup_result(full, int(result))
	return result == 0
}

// Names one filesystem object, whatever path leads to it. Zero names none.
@(private)
Object_Id :: struct {
	device, inode: u64,
}

@(private)
object_id :: proc(s: posix.stat_t) -> Object_Id {
	return {u64(s.st_dev), u64(s.st_ino)}
}

// The object at path itself, never a link target. errno explains a failure.
@(private)
identity_of :: proc(path: string) -> (Object_Id, bool) {
	s: posix.stat_t
	if posix.lstat(cstr(path), &s) != .OK {return {}, false}
	return object_id(s), true
}

// Make a directory that did not exist and say which one it is.
@(private)
claim_dir :: proc(path: string) -> (Object_Id, bool) {
	if posix.mkdir(cstr(path), transmute(posix.mode_t)u16(0o700)) != .OK {return {}, false}
	return identity_of(path)
}

// What became of an object this operation made and tried to take back.
@(private)
Discard_Outcome :: enum u8 {
	Unconfirmed, // where the object is could not be established
	Removed,
	Absent, // the public name was already empty
	Foreign, // another object holds the public name; it was not moved
	Retained, // moved into a private holder and kept there
	Holder_Left, // the object is removed, but its holder folder remains
}

// location is where a caller must look: the public path for Foreign and
// Unconfirmed, the held object for Retained, the folder for Holder_Left. It is
// empty for Removed and Absent and lives in context.allocator.
@(private)
Discarded :: struct {
	outcome:  Discard_Outcome,
	location: string,
}

// Remove path only while it is the object this operation made. It is first moved
// into a folder created here below holder_parent, so a later occupant of the
// public name is never deleted. Whatever is not removed stays for recovery.
@(private)
discard_owned :: proc(holder_parent, path: string, owned: Object_Id, fault: ^Faults = nil) -> Discarded {
	now, found := identity_of(path)
	if !found {
		if pxl_errno()^ == ENOENT {return {.Absent, ""}}
		return {.Unconfirmed, path}
	}
	if now != owned {return {.Foreign, path}}
	template := transmute([]u8)strings.concatenate({holder_parent, "/.discard.XXXXXXXX", "\x00"})
	if len(template) == 0 || posix.mkdtemp(raw_data(template)) == nil {return {.Unconfirmed, path}}
	holder := string(template[:len(template) - 1])
	held := join(holder, "object")
	reached(fault, .Before_Capture)
	if posix.rename(cstr(path), cstr(held)) != 0 {
		_ = posix.rmdir(cstr(holder))
		return {.Unconfirmed, path}
	}
	reached(fault, .After_Capture)
	// An object swapped in since the first look stays in the holder.
	moved, seen := identity_of(held)
	if !seen {return {.Unconfirmed, holder}}
	if moved != owned {return {.Retained, held}}
	if (fault != nil && fault.disposal) || !remove_tree(held) {return {.Retained, held}}
	if posix.rmdir(cstr(holder)) != .OK {return {.Holder_Left, holder}}
	return {.Removed, ""}
}

// A new private file that must not exist yet. made names it when it was kept.
@(private)
create_file :: proc(path: string, data: []u8, mode: u16, made: ^Object_Id = nil, trace: ^Setup_Trace = nil) -> bool {
	if path == "" || strings.index_byte(path, 0) >= 0 {return false}
	name, name_error := strings.clone_to_cstring(path)
	if name_error != nil || name == nil {return false}
	return create_named(name, data, mode, made, trace)
}

// create_file for a C name the caller already prepared and checked.
@(private)
create_named :: proc(name: cstring, data: []u8, mode: u16, made: ^Object_Id = nil, trace: ^Setup_Trace = nil) -> bool {
	flags := posix.O_Flags{.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}
	opened := setup_attempt(trace, .Open, string(name), flags = flags, mode = mode)
	fd := posix.open(name, flags, transmute(posix.mode_t)mode)
	setup_result(opened, int(fd))
	if fd < 0 {return false}
	if opened != nil {
		if trace.open_live {trace.invalid = true}
		trace.open_live = true
		trace.open_fd = fd
		trace.generation += 1
		opened.fd = fd
		opened.generation = trace.generation
	}
	chmod := setup_attempt(trace, .Chmod, fd = fd, mode = mode)
	permission := posix.fchmod(fd, transmute(posix.mode_t)mode)
	setup_result(chmod, int(permission))
	ok := permission == .OK
	ok = ok && write_fd(fd, data, trace) && full_sync(fd, trace)
	s: posix.stat_t
	if ok && made != nil {
		stat := setup_attempt(trace, .Stat, fd = fd)
		status := posix.fstat(fd, &s)
		setup_result(stat, int(status))
		ok = status == .OK
		if ok {made^ = object_id(s)}
	}
	closed := setup_attempt(trace, .Close, fd = fd)
	status := posix.close(fd)
	setup_result(closed, int(status))
	if closed != nil {trace.open_live = false}
	if status != .OK {ok = false}
	if !ok {
		rollback := setup_attempt(trace, .Unlink, string(name))
		setup_result(rollback, int(posix.unlink(name)))
	}
	return ok
}

@(private)
sync_dir :: proc(path: string) -> bool {
	fd := posix.open(cstr(path), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return false}
	defer posix.close(fd)
	return posix.fsync(fd) == .OK
}

// How far a rename that publishes something got.
@(private)
Publication :: enum u8 {
	Unpublished,
	Visible, // renamed, but the directory sync failed
	Durable,
}

// Rename inside one directory. The rename is the commit. The refusals are only
// set by a test.
@(private)
rename_in :: proc(dir, from, to: string, refuse_rename := false, refuse_sync := false) -> Publication {
	fd := posix.open(cstr(dir), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return .Unpublished}
	defer posix.close(fd)
	if refuse_rename || posix.renameat(fd, cstr(from), fd, cstr(to)) != .OK {return .Unpublished}
	if refuse_sync || posix.fsync(fd) != .OK {return .Visible}
	return .Durable
}

// Atomic private replacement of dir/name through an owned stage. Only an
// Unpublished result leaves the previous file in place. made names the new file
// unless it is Unpublished. A foreign object is never removed; session, when
// given, names what stays. The refusals are only set by a test.
@(private)
replace_file :: proc(dir, name: string, data: []u8, refuse_rename := false, refuse_sync := false, made: ^Object_Id = nil, session: ^Session = nil, kind := Staged_Kind.Index) -> Publication {
	staged: Staged_File
	defer close_staged(session, &staged)
	fault := session != nil ? session.env.fault : nil
	if !stage_file(&staged, kind, dir, name, data, fault) {return .Unpublished}
	publication: Publication
	switch commit_file(session, &staged, refuse_rename, refuse_sync) {
	case .Refused, .Lost:
		return .Unpublished
	case .Unsynced, .Unconfirmed:
		publication = .Visible
	case .Recorded:
		publication = .Durable
	}
	if made != nil {made^ = staged.id}
	return publication
}

// Create dir when absent and require a private directory of the caller.
@(private)
private_dir :: proc(path: string, trace: ^Setup_Trace = nil) -> bool {
	name := cstr(path)
	if name == nil {return false}
	mode_wanted :: u16(0o700)
	mkdir := setup_attempt(trace, .Mkdir, string(name), mode = mode_wanted)
	created := posix.mkdir(name, transmute(posix.mode_t)mode_wanted)
	error := created != .OK ? int(pxl_errno()^) : 0
	setup_result(mkdir, int(created), error)
	if created != .OK && error != EEXIST {return false}
	s: posix.stat_t
	checked_name := cstr(path)
	if checked_name == nil {return false}
	lstat := setup_attempt(trace, .Lstat, string(checked_name))
	status := posix.lstat(checked_name, &s)
	setup_result(lstat, int(status))
	if status != .OK {return false}
	mode := mode_of(s)
	return mode & TYPE_MASK == TYPE_DIR && mode & 0o777 == 0o700 && u32(s.st_uid) == u32(posix.geteuid())
}

@(private)
walk_names :: proc(walk: ^Walk) -> runtime.Allocator {
	return walk != nil && walk.names.procedure != nil ? walk.names : context.allocator
}

// parent/leaf, or nothing: a lost or cut path never reaches a filesystem call.
// lifetime: the path lives in allocator.
@(private)
walk_path :: proc(parent, leaf: string, allocator := context.allocator) -> (string, bool) {
	if parent == "" || leaf == "" {return "", false}
	path, error := strings.concatenate({parent, "/", leaf}, allocator)
	if error != nil || len(path) != len(parent) + 1 + len(leaf) {return "", false}
	return path, true
}

// Release a listing and the names in it.
@(private)
drop_names :: proc(names: [dynamic]string) {
	for name in names {delete(name, names.allocator)}
	delete(names)
}

// Every name of an open directory, through its end. A failed read is not the
// end. names holds what was read, also on failure, and is the caller's.
@(private)
read_names :: proc(stream: posix.DIR, walk: ^Walk, names: ^[dynamic]string) -> (ok: bool) {
	for {
		pxl_errno()^ = 0
		entry := posix.readdir(stream)
		if walk != nil && walk.eio_at > 0 {
			walk.reads += 1
			if walk.reads == walk.eio_at {
				entry = nil
				pxl_errno()^ = EIO
			}
		}
		if entry == nil {
			return pxl_errno()^ == 0
		}
		name := string(cstring(rawptr(&entry.d_name[0])))
		if name == "." || name == ".." {continue}
		if len(names) >= MAX_TREE_FILES {return false}
		copied, copy_error := strings.clone(name, names.allocator)
		if copy_error != nil || len(copied) != len(name) {return false}
		if _, append_error := append(names, copied); append_error != nil {
			delete(copied, names.allocator)
			return false
		}
	}
}

// The complete sorted listing of one directory, or nothing. The caller releases
// it with drop_names.
@(private)
list_directory :: proc(dir: string, walk: ^Walk, allocator: runtime.Allocator) -> (names: [dynamic]string, ok: bool) {
	if dir == "" {return}
	path, path_error := strings.clone_to_cstring(dir, allocator)
	if path_error != nil || path == nil {return}
	defer delete(path, allocator)
	stream := posix.opendir(path)
	if stream == nil {return}
	listed := make([dynamic]string, allocator)
	complete := read_names(stream, walk, &listed)
	closed := posix.closedir(stream) == .OK
	if walk != nil && walk.close_fails {closed = false}
	if !complete || !closed {
		drop_names(listed)
		return
	}
	slice.sort(listed[:])
	return listed, true
}

// list_directory for an open directory. The names are released with drop_names.
@(private)
list_at :: proc(dir: posix.FD, allocator := context.allocator) -> (names: [dynamic]string, ok: bool) {
	// Its own open file, so the read position of dir is not shared.
	fd := posix.openat(dir, ".", {.DIRECTORY, .CLOEXEC})
	if fd < 0 {return}
	stream := posix.fdopendir(fd)
	if stream == nil {
		posix.close(fd)
		return
	}
	listed := make([dynamic]string, allocator)
	complete := read_names(stream, nil, &listed)
	closed := posix.closedir(stream) == .OK
	if !complete || !closed {
		drop_names(listed)
		return
	}
	slice.sort(listed[:])
	return listed, true
}

// read_tree below an open directory, every name opened relative to it. As in
// collect, listings and paths live in scratch only while their directory is
// walked; a file's bytes and relative path go to the allocator of out.
@(private)
collect_at :: proc(dir: posix.FD, prefix: string, depth: int, out: ^[dynamic]Tree_File, total: ^int, scratch: runtime.Allocator) -> bool {
	if depth > MAX_TREE_DEPTH {return false}
	names := list_at(dir, scratch) or_return
	defer drop_names(names)
	for leaf in names {
		relative := leaf
		if prefix != "" {relative = walk_path(prefix, leaf, scratch) or_return}
		defer if prefix != "" {delete(relative, scratch)}
		name, name_error := strings.clone_to_cstring(leaf, scratch)
		if name_error != nil || name == nil {return false}
		defer delete(name, scratch)
		s: posix.stat_t
		if posix.fstatat(dir, name, &s, {.SYMLINK_NOFOLLOW}) != .OK {return false}
		if mode_of(s) & TYPE_MASK == TYPE_DIR {
			child := dir_at(dir, leaf, scratch) or_return
			complete := collect_at(child, relative, depth + 1, out, total, scratch)
			posix.close(child)
			if !complete {return false}
			continue
		}
		data, mode, status := read_file_at(dir, leaf, MAX_TREE_BYTES, nil, out.allocator, scratch)
		if status != .Ok || len(out) >= MAX_TREE_FILES {return false}
		total^ += len(data)
		if total^ > MAX_TREE_BYTES || !px.valid_relative_path(relative) {return false}
		kept, kept_error := strings.clone(relative, out.allocator)
		if kept_error != nil || len(kept) != len(relative) {return false}
		if _, append_error := append(out, Tree_File{kept, mode & 0o100 != 0, data}); append_error != nil {return false}
	}
	return true
}

// list_directory for a caller whose allocator ends the whole operation.
// lifetime: the names live in the walk's allocator.
@(private)
entry_names :: proc(dir: string, walk: ^Walk = nil) -> (names: []string, ok: bool) {
	listed := list_directory(dir, walk, walk_names(walk)) or_return
	// safety: the slice lives in the operation or walk arena and is never deleted.
	return listed[:], true
}

@(private)
remove_tree :: proc(path: string, depth := 0) -> bool {
	if path == "" {return false}
	name, name_error := strings.clone_to_cstring(path)
	if name_error != nil || name == nil {return false}
	return remove_named(path, name, depth)
}

// name is the prepared C spelling of path.
@(private)
remove_named :: proc(path: string, name: cstring, depth := 0) -> bool {
	s: posix.stat_t
	if posix.lstat(name, &s) != .OK {return pxl_errno()^ == ENOENT}
	if mode_of(s) & TYPE_MASK != TYPE_DIR {return posix.unlink(name) == .OK}
	if depth > MAX_TREE_DEPTH {return false}
	leaves := entry_names(path) or_return
	for leaf in leaves {
		child := walk_path(path, leaf) or_return
		if !remove_tree(child, depth + 1) {return false}
	}
	return posix.rmdir(name) == .OK
}

// Listings and paths live in scratch only while their directory is walked, so
// what is held follows the active depth and widths and not the tree visited. A
// file's bytes and relative path go to the result.
@(private)
collect :: proc(root, prefix: string, depth: int, out: ^[dynamic]Tree_File, total: ^int, walk: ^Walk, scratch: runtime.Allocator) -> bool {
	if depth > MAX_TREE_DEPTH {return false}
	folder := root
	if prefix != "" {folder = walk_path(root, prefix, scratch) or_return}
	defer if prefix != "" {delete(folder, scratch)}
	names := list_directory(folder, walk, scratch) or_return
	defer drop_names(names)
	for name in names {
		relative := name
		if prefix != "" {relative = walk_path(prefix, name, scratch) or_return}
		defer if prefix != "" {delete(relative, scratch)}
		path := walk_path(root, relative, scratch) or_return
		defer delete(path, scratch)
		spelled, spelled_error := strings.clone_to_cstring(path, scratch)
		if spelled_error != nil || spelled == nil {return false}
		defer delete(spelled, scratch)
		s: posix.stat_t
		if posix.lstat(spelled, &s) != .OK {return false}
		if mode_of(s) & TYPE_MASK == TYPE_DIR {
			collect(root, relative, depth + 1, out, total, walk, scratch) or_return
			continue
		}
		data, mode, status := read_file(path, MAX_TREE_BYTES)
		if status != .Ok || len(out) >= MAX_TREE_FILES {return false}
		total^ += len(data)
		if total^ > MAX_TREE_BYTES || !px.valid_relative_path(relative) {return false}
		kept, kept_error := strings.clone(relative, out.allocator)
		if kept_error != nil || len(kept) != len(relative) {return false}
		if _, append_error := append(out, Tree_File{kept, mode & 0o100 != 0, data}); append_error != nil {return false}
	}
	return true
}

// Every regular file below root, or nothing. Links and special files refuse the
// tree. lifetime: the files and their paths live in walk.files, when set, and
// context.allocator.
@(private)
read_tree :: proc(root: string, walk: ^Walk = nil) -> (files: []Tree_File, ok: bool) {
	list := make([dynamic]Tree_File, walk != nil && walk.files.procedure != nil ? walk.files : context.allocator)
	total := 0
	// Scratch is freed piece by piece, which an arena would not do.
	scratch := walk != nil && walk.names.procedure != nil ? walk.names : runtime.heap_allocator()
	collect(root, "", 0, &list, &total, walk, scratch) or_return
	// safety: the slice lives in the operation or walk arena and is never deleted.
	return list[:], true
}

@(private)
write_tree :: proc(root: string, files: []Tree_File) -> bool {
	if !private_dir(root) {return false}
	for file in files {
		for i in 0 ..< len(file.path) {
			if file.path[i] == '/' && !private_dir(join(root, file.path[:i])) {return false}
		}
		if !create_file(join(root, file.path), file.data, file.executable ? 0o700 : 0o600) {return false}
	}
	return sync_dir(root)
}

@(private)
hex_of :: proc(data: []u8) -> string {
	out: [64]u8
	return strings.clone(reg.digest_hex(data, &out))
}

// A SHA-256 sum in hex.
@(private)
DIGEST_BYTES :: 64

@(private)
hash_u64 :: proc(ctx: ^sha2.Context_256, value: u64) {
	bytes: [8]u8
	for i in 0 ..< 8 {bytes[i] = u8(value >> uint(8 * (7 - i)))}
	sha2.update(ctx, bytes[:])
}

// Digest over sorted relative path, permissions, kind, size and content. For one
// file it equals the registry's single file tree digest. The frame is hashed as
// it is walked: only one reference per file is allocated, never the contents.
@(private)
tree_digest :: proc(files: []Tree_File, allocator := context.allocator) -> (out: [DIGEST_BYTES]u8, ok: bool) {
	sorted, error := make([]^Tree_File, len(files), allocator)
	if error != nil {return}
	defer delete(sorted, allocator)
	for &file, i in files {sorted[i] = &file}
	slice.sort_by(sorted, proc(a, b: ^Tree_File) -> bool {return a.path < b.path})
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	for file in sorted {
		hash_u64(&ctx, u64(len(file.path)))
		sha2.update(&ctx, transmute([]u8)file.path)
		mode: u32 = file.executable ? 0o700 : 0o600
		tag := [5]u8{u8(mode >> 24), u8(mode >> 16), u8(mode >> 8), u8(mode), 'f'}
		sha2.update(&ctx, tag[:])
		hash_u64(&ctx, u64(len(file.data)))
		sha2.update(&ctx, file.data)
	}
	sum: [32]u8
	sha2.final(&ctx, sum[:])
	digits := "0123456789abcdef"
	for b, i in sum {
		out[2 * i] = digits[b >> 4]
		out[2 * i + 1] = digits[b & 15]
	}
	return out, true
}

// What an install knows about a checked tree before it takes a lock.
// lifetime: digests and their strings live in the allocator of install_facts.
@(private)
Install_Facts :: struct {
	digests:  []string, // one per manifest executable
	manifest: [DIGEST_BYTES]u8,
	tree:     [DIGEST_BYTES]u8, // only when asked for
}

// Every allocation here is checked. problem is empty on success; nothing on the
// disk was touched either way.
@(private)
install_facts :: proc(files: []Tree_File, manifest: ^px.Manifest, with_tree: bool, allocator: runtime.Allocator) -> (facts: Install_Facts, problem: string) {
	digests, error := make([]string, len(manifest.executables), allocator)
	if error != nil {return {}, "out of memory"}
	for path, i in manifest.executables {
		for file in files {
			if file.path == path && file.executable {
				hex: [DIGEST_BYTES]u8
				copied, clone_error := strings.clone(reg.digest_hex(file.data, &hex), allocator)
				if clone_error != nil || len(copied) != DIGEST_BYTES {return {}, "out of memory"}
				digests[i] = copied
			}
		}
		if digests[i] == "" {return {}, "plugin executable is missing or not executable"}
	}
	facts.digests = digests
	described := false
	for file in files {
		if file.path == MANIFEST_NAME {
			reg.digest_hex(file.data, &facts.manifest)
			described = true
		}
	}
	if !described {return {}, "plugin manifest is missing"}
	if with_tree {
		summed: bool
		facts.tree, summed = tree_digest(files, allocator)
		if !summed {return {}, "out of memory"}
	}
	return facts, ""
}

// An advisory lock held until unlock. Waiting is bounded to about ten seconds.
@(private)
lock :: proc(path: string) -> (fd: posix.FD, ok: bool) {
	fd = posix.open(cstr(path), {.CREAT, .RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {return -1, false}
	return wait_lock(fd)
}

// lock for an existing regular file of an open directory. Nothing is created.
@(private)
lock_at :: proc(dir: posix.FD, leaf: string) -> (fd: posix.FD, ok: bool) {
	name, name_error := strings.clone_to_cstring(leaf)
	if name_error != nil || name == nil {return -1, false}
	fd = posix.openat(dir, name, {.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return -1, false}
	s: posix.stat_t
	if posix.fstat(fd, &s) != .OK || mode_of(s) & TYPE_MASK != TYPE_FILE {
		posix.close(fd)
		return -1, false
	}
	return wait_lock(fd)
}

// Lock the open file, waiting about ten seconds at most. A refusal closes it.
@(private)
wait_lock :: proc(open: posix.FD) -> (fd: posix.FD, ok: bool) {
	fd = open
	LOCK_EXCLUSIVE_NONBLOCKING :: 2 | 4
	for _ in 0 ..< 2000 {
		if pxl_flock(i32(fd), LOCK_EXCLUSIVE_NONBLOCKING) == 0 {return fd, true}
		e := pxl_errno()^
		if e != EWOULDBLOCK && e != EINTR {break}
		time.sleep(5 * time.Millisecond)
	}
	posix.close(fd)
	return -1, false
}

@(private)
unlock :: proc(fd: posix.FD) {
	if fd >= 0 {posix.close(fd)}
}
