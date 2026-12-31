#+build darwin
// Descriptor-relative access to one private plugin store. Nothing here creates
// a store, and no component is reached through a link.
package pluginregistry_local

import "base:runtime"
import "core:sys/posix"
import "core:time"
import reg ".."

foreign import plr_libc "system:c"

@(default_calling_convention = "c")
foreign plr_libc {
	@(private, link_name = "__error")
	plr_errno :: proc() -> ^i32 ---
	@(private, link_name = "acl_get_fd_np")
	plr_acl_get_fd :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	plr_acl_free :: proc(acl: rawptr) -> i32 ---
	@(private, link_name = "flock")
	plr_flock :: proc(fd: i32, operation: i32) -> i32 ---
}

// Failure injection exists only in builds that define PLUGINREGISTRY_FAULTS.
@(private)
FAULTS :: #config(PLUGINREGISTRY_FAULTS, false)

@(private)
Fault :: enum u8 {
	None,
	Short_Write,
	File_Sync,
	Rename,
	Dir_Sync,
	Reopen,
	Foreign_Owner,
	// A failed tree move, and interruptions that leave the journal behind.
	Move,
	Stop_Journaled,
	Stop_Old_Moved,
	Stop_New_Placed,
	Stop_Committed,
}

when FAULTS {
	@(private)
	fault_next: Fault
	// Runs after staging and before the final revalidation.
	@(private)
	commit_hook: proc()
}

@(private)
fault_hit :: proc(f: Fault) -> bool {
	when FAULTS {
		if fault_next == f {
			fault_next = .None
			return true
		}
	}
	return false
}

// The only uid whose objects count as owned. The injected form stays set.
@(private)
owner :: proc() -> u32 {
	when FAULTS {
		if fault_next == .Foreign_Owner {return u32(posix.geteuid()) + 1}
	}
	return u32(posix.geteuid())
}

@(private)
ENOENT :: 2
@(private)
EINTR :: 4
@(private)
EEXIST :: 17
@(private)
ENOTDIR :: 20
@(private)
EWOULDBLOCK :: 35
@(private)
ELOOP :: 62
@(private)
TYPE_MASK :: u32(0o170000)
@(private)
TYPE_DIR :: u32(0o040000)
@(private)
TYPE_FILE :: u32(0o100000)
@(private)
PATH_CAP :: 4608

@(private)
INDEX_NAME: cstring = "registry.json"
@(private)
LOCK_NAME: cstring = ".registry.lock"
@(private)
JOURNAL_NAME: cstring = ".installed-transaction.json"
@(private)
MANIFEST_NAME: cstring = "noko-plugin.toml"

@(private)
Path :: struct {
	buf: [PATH_CAP + 1]u8,
	n:   int,
}

@(private)
path_text :: proc(p: ^Path) -> string {
	return string(p.buf[:p.n])
}

@(private)
path_add :: proc(p: ^Path, text: string) -> bool {
	if p.n + len(text) > PATH_CAP {return false}
	p.n += copy(p.buf[p.n:], text)
	p.buf[p.n] = 0
	return true
}

@(private)
Meta :: struct {
	device, inode, links, size: u64,
	uid, mode:                  u32,
}

@(private)
meta_of :: proc(s: posix.stat_t) -> Meta {
	return Meta {
		device = u64(u32(s.st_dev)),
		inode = u64(s.st_ino),
		links = u64(s.st_nlink),
		size = u64(max(s.st_size, 0)),
		uid = u32(s.st_uid),
		mode = u32(transmute(posix._mode_t)s.st_mode),
	}
}

@(private)
fd_meta :: proc(fd: i32) -> (Meta, bool) {
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK {return {}, false}
	return meta_of(s), true
}

@(private)
named_meta :: proc(dir: i32, name: cstring) -> (m: Meta, found: bool, status: reg.Status) {
	s: posix.stat_t
	if posix.fstatat(posix.FD(dir), name, &s, {.SYMLINK_NOFOLLOW}) == .OK {return meta_of(s), true, .Ok}
	if plr_errno()^ == ENOENT {return {}, false, .Ok}
	return {}, false, .IO
}

@(private)
no_acl :: proc(fd: i32) -> bool {
	acl := plr_acl_get_fd(fd, 0x100) // ACL_TYPE_EXTENDED
	if acl != nil {
		plr_acl_free(acl)
		return false
	}
	return plr_errno()^ == ENOENT
}

@(private)
close_fd :: proc(fd: i32) {
	if fd >= 0 {posix.close(posix.FD(fd))}
}

@(private)
private_dir :: proc(fd: i32) -> bool {
	m, ok := fd_meta(fd)
	return ok && m.mode & TYPE_MASK == TYPE_DIR && m.mode & 0o7777 == 0o700 && m.uid == owner() && no_acl(fd)
}

@(private)
private_file :: proc(fd: i32) -> (Meta, bool) {
	m, ok := fd_meta(fd)
	if !ok || m.mode & TYPE_MASK != TYPE_FILE || m.mode & 0o7777 != 0o600 {return {}, false}
	if m.links != 1 || m.uid != owner() || !no_acl(fd) {return {}, false}
	return m, true
}

// An existing caller directory with links resolved.
@(private)
resolve_dir :: proc(text: string, out: ^Path) -> reg.Status {
	input: Path
	if text == "" || !path_add(&input, text) {return .Invalid_Directory}
	for i in 0 ..< len(text) {
		if text[i] == 0 {return .Invalid_Directory}
	}
	resolved: [posix.PATH_MAX + 1]u8
	got := posix.realpath(cstring(&input.buf[0]), raw_data(resolved[:]))
	if got == nil {return .Invalid_Directory}
	out.n = 0
	if !path_add(out, string(got)) {return .Invalid_Directory}
	s: posix.stat_t
	if posix.stat(cstring(&out.buf[0]), &s) != .OK {return .Invalid_Directory}
	if meta_of(s).mode & TYPE_MASK != TYPE_DIR {return .Invalid_Directory}
	return .Ok
}

@(private)
open_child :: proc(dir: i32, name: cstring) -> (fd: i32, missing: bool, status: reg.Status) {
	fd = i32(posix.openat(posix.FD(dir), name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd >= 0 {return fd, false, .Ok}
	e := plr_errno()^
	if e == ENOENT {return -1, true, .Ok}
	return -1, false, e == ELOOP || e == ENOTDIR ? .Unsafe : .IO
}

// An ancestor owned by another user, or writable by everyone without the
// sticky bit, lets someone else replace what follows.
@(private)
safe_ancestor :: proc(fd: i32) -> bool {
	m, ok := fd_meta(fd)
	if !ok || (m.uid != 0 && m.uid != owner()) {return false}
	return m.mode & 0o002 == 0 || m.mode & 0o1000 != 0
}

// Walk a clean absolute path from "/" without following links.
@(private)
walk :: proc(path: string) -> (fd: i32, missing: bool, status: reg.Status) {
	cur := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if cur < 0 {return -1, false, .IO}
	keep := false
	defer if !keep {close_fd(cur)}
	start := 1
	for start < len(path) {
		end := start
		for end < len(path) && path[end] != '/' {end += 1}
		name: Path
		if !path_add(&name, path[start:end]) {return -1, false, .Unsafe}
		next, absent := open_child(cur, cstring(&name.buf[0])) or_return
		if absent {return -1, true, .Ok}
		close_fd(cur)
		cur = next
		if !safe_ancestor(cur) {return -1, false, .Unsafe}
		start = end + 1
	}
	keep = true
	return cur, false, .Ok
}

@(private)
Store :: struct {
	path:      string,
	dir, lock: i32,
	dir_meta:  Meta,
	lock_meta: Meta,
}

@(private)
close_store :: proc(s: ^Store) {
	_ = close_store_checked(s)
}

@(private)
close_store_checked :: proc(s: ^Store) -> bool {
	lock := s.lock < 0 || posix.close(posix.FD(s.lock)) == .OK
	dir := s.dir < 0 || posix.close(posix.FD(s.dir)) == .OK
	s.lock, s.dir = -1, -1
	return lock && dir
}

// present is false only when the store is genuinely absent. A partial or
// unsafe store is refused and never repaired. path must outlive the store.
@(private)
open_store :: proc(s: ^Store, path: ^Path, exclusive: bool) -> (present: bool, status: reg.Status) {
	s^ = {path = path_text(path), dir = -1, lock = -1}
	dir, missing := walk(s.path) or_return
	if missing {return false, .Ok}
	s.dir = dir
	defer if status != .Ok {close_store(s)}
	if !private_dir(s.dir) {return false, .Unsafe}
	for name in LAYOUT_DIRS {
		child, absent := open_child(s.dir, name) or_return
		if absent {return false, .Unsafe}
		ok := private_dir(child)
		close_fd(child)
		if !ok {return false, .Unsafe}
	}
	if exclusive {
		s.lock = i32(posix.openat(posix.FD(s.dir), LOCK_NAME, {.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	} else {
		s.lock = i32(posix.openat(posix.FD(s.dir), LOCK_NAME, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	}
	if s.lock < 0 {return false, .Unsafe}
	lock_meta, private := private_file(s.lock)
	if !private {return false, .Unsafe}
	s.lock_meta = lock_meta
	dir_meta, known := fd_meta(s.dir)
	if !known {return false, .IO}
	s.dir_meta = dir_meta
	acquire(s.lock, exclusive) or_return
	check_current(s) or_return
	return true, .Ok
}

// Bounded wait of about ten seconds.
@(private)
acquire :: proc(fd: i32, exclusive: bool) -> reg.Status {
	operation: i32 = exclusive ? 2 | 4 : 1 | 4 // LOCK_EX or LOCK_SH, LOCK_NB
	for _ in 0 ..< 2000 {
		if plr_flock(fd, operation) == 0 {return .Ok}
		e := plr_errno()^
		if e == EINTR {continue}
		if e != EWOULDBLOCK {return .IO}
		time.sleep(5 * time.Millisecond)
	}
	return .Busy
}

// The configured path and the lock name still denote the held objects.
@(private)
check_current :: proc(s: ^Store) -> reg.Status {
	again, missing := walk(s.path) or_return
	if missing {return .Stale}
	defer close_fd(again)
	named, ok := fd_meta(again)
	if !ok {return .IO}
	if named.device != s.dir_meta.device || named.inode != s.dir_meta.inode {return .Stale}
	if !private_dir(s.dir) {return .Unsafe}
	lock, found := named_meta(s.dir, LOCK_NAME) or_return
	if !found || lock.device != s.lock_meta.device || lock.inode != s.lock_meta.inode {return .Stale}
	if _, private := private_file(s.lock); !private {return .Unsafe}
	return .Ok
}

@(private)
journal_present :: proc(s: ^Store) -> (present: bool, status: reg.Status) {
	_, found := named_meta(s.dir, JOURNAL_NAME) or_return
	return found, .Ok
}

// Read a whole file whose identity and size stay put. The caller owns data.
@(private)
read_open :: proc(dir, fd: i32, name: cstring, m: Meta, limit: int, a: runtime.Allocator) -> (data: []u8, status: reg.Status) {
	if m.size > u64(limit) {return nil, .Limit}
	size := int(m.size)
	buf, err := make([]u8, size + 1, a)
	if err != nil {return nil, .Memory}
	defer if status != .Ok {delete(buf, a)}
	done := 0
	for done < len(buf) {
		want: int = len(buf) - done
		n := posix.read(posix.FD(fd), raw_data(buf[done:]), uint(want))
		if n < 0 {
			if plr_errno()^ == EINTR {continue}
			return nil, .IO
		}
		if n == 0 {break}
		done += int(n)
	}
	named, found := named_meta(dir, name) or_return
	if !found || named.device != m.device || named.inode != m.inode || named.size != m.size || done != size {
		return nil, .Stale
	}
	return buf[:size], .Ok
}

// A private single-link 0600 file. Only absence gives found false.
@(private)
read_private :: proc(
	dir: i32,
	name: cstring,
	limit: int,
	a: runtime.Allocator,
) -> (
	data: []u8,
	meta: Meta,
	found: bool,
	status: reg.Status,
) {
	_, exists := named_meta(dir, name) or_return
	if !exists {return nil, {}, false, .Ok}
	fd := i32(posix.openat(posix.FD(dir), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return nil, {}, false, .Unsafe}
	defer close_fd(fd)
	m, private := private_file(fd)
	if !private {return nil, {}, false, .Unsafe}
	content := read_open(dir, fd, name, m, limit, a) or_return
	return content, m, true, .Ok
}

// The manifest of a registered source. The source stays owner managed, so it
// need not be 0600, but no one else may be able to write it.
@(private)
read_manifest :: proc(root: string, a: runtime.Allocator) -> (data: []u8, meta: Meta, status: reg.Status) {
	dir, missing := walk(root) or_return
	if missing {return nil, {}, .Mismatch}
	defer close_fd(dir)
	_, found := named_meta(dir, MANIFEST_NAME) or_return
	if !found {return nil, {}, .Mismatch}
	fd := i32(posix.openat(posix.FD(dir), MANIFEST_NAME, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return nil, {}, .Unsafe}
	defer close_fd(fd)
	m, ok := fd_meta(fd)
	if !ok || m.mode & TYPE_MASK != TYPE_FILE || m.mode & 0o022 != 0 || m.links != 1 || m.uid != owner() || !no_acl(fd) {
		return nil, {}, .Unsafe
	}
	content := read_open(dir, fd, MANIFEST_NAME, m, reg.MAX_MANIFEST_BYTES, a) or_return
	return content, m, .Ok
}

// logs/ID/plugin.jsonl below private directories.
@(private)
read_log :: proc(s: ^Store, id: string, a: runtime.Allocator) -> (data: []u8, status: reg.Status) {
	logs, no_logs := open_child(s.dir, "logs") or_return
	if no_logs {return nil, .Unsafe}
	defer close_fd(logs)
	if !private_dir(logs) {return nil, .Unsafe}
	name: Path
	if !path_add(&name, id) {return nil, .Invalid_ID}
	own, no_own := open_child(logs, cstring(&name.buf[0])) or_return
	if no_own {return nil, .Invalid_Log}
	defer close_fd(own)
	if !private_dir(own) {return nil, .Unsafe}
	content, _, found := read_private(own, "plugin.jsonl", reg.MAX_DOCUMENT_BYTES, a) or_return
	if !found {return nil, .Invalid_Log}
	return content, .Ok
}

@(private)
write_all :: proc(fd: i32, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		want: int = len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), uint(want))
		if n < 0 {
			if plr_errno()^ == EINTR {continue}
			return false
		}
		if n == 0 {return false}
		done += int(n)
	}
	return true
}
