#+build darwin
// Read-only descriptor observation behind `noko gc`. Nothing here creates,
// writes, renames or removes anything, and no database or log is opened.
package gcsweep_local

import gs ".."
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"

foreign import gs_libc "system:c"

@(default_calling_convention = "c")
foreign gs_libc {
	@(private, link_name = "__error")
	gs_errno :: proc() -> ^i32 ---
	@(private, link_name = "acl_get_fd_np")
	gs_acl_get :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	gs_acl_free :: proc(acl: rawptr) -> i32 ---
}

MAX_PATH :: 4096
// Entries examined by one directory category of one target.
MAX_ENTRIES :: 100_000
// Deepest directory nesting below a generated category directory.
MAX_DEPTH :: 128
PRIVATE_MODE :: u32(0o700)

@(private)
ACL_TYPE_EXTENDED :: i32(0x100)
@(private)
ENOENT :: 2
@(private)
EINTR :: 4
@(private)
EINTR_RETRIES :: 16

// Fault hooks exist only in builds that define GCSWEEP_FAULTS.
FAULTS :: #config(GCSWEEP_FAULTS, false)

Fault_Point :: enum u8 {
	Before_Open, // the entry was examined and is about to be opened
	Listed, // the names were read and the directory is about to be checked
	Before_Leaf, // one listed leaf is about to be examined
}

when FAULTS {
	fault_hook: proc(point: Fault_Point, name: string)
}

@(private)
fault :: proc(point: Fault_Point, name: string) {
	when FAULTS {
		if fault_hook != nil {fault_hook(point, name)}
	}
}

@(private)
Stat :: struct {
	dev, ino, size:       u64,
	uid, mode:            u32,
	mtime_ns, ctime_ns:   i128,
}

@(private)
S_IFMT :: u32(0o170000)

@(private)
kind_of :: proc(s: Stat) -> gs.Entry_Kind {
	switch s.mode & S_IFMT {
	case 0o040000: return .Directory
	case 0o120000: return .Link
	case 0o100000: return .Regular
	}
	return .Special
}

@(private)
stat_of :: proc(s: posix.stat_t) -> Stat {
	return Stat {
		dev = u64(u32(s.st_dev)),
		ino = u64(s.st_ino),
		size = u64(max(s.st_size, 0)),
		uid = u32(s.st_uid),
		mode = u32(transmute(posix._mode_t)s.st_mode),
		mtime_ns = i128(s.st_mtim.tv_sec) * gs.NANOS_PER_SECOND + i128(s.st_mtim.tv_nsec),
		ctime_ns = i128(s.st_ctim.tv_sec) * gs.NANOS_PER_SECOND + i128(s.st_ctim.tv_nsec),
	}
}

@(private)
Cname :: struct {
	buf: [MAX_PATH]u8,
}

@(private)
cname :: proc(c: ^Cname, name: string) -> (cstring, bool) {
	if len(name) == 0 || len(name) >= len(c.buf) || strings.index_byte(name, 0) >= 0 {return nil, false}
	n := copy(c.buf[:], name)
	c.buf[n] = 0
	return cstring(&c.buf[0]), true
}

// code is zero on success. Links are never followed.
@(private)
stat_at :: proc(dir: i32, name: string) -> (result: Stat, code: i32) {
	c: Cname
	path, ok := cname(&c, name)
	if !ok {return {}, -1}
	for _ in 0 ..< EINTR_RETRIES {
		s: posix.stat_t
		if posix.fstatat(posix.FD(dir), path, &s, {.SYMLINK_NOFOLLOW}) == .OK {return stat_of(s), 0}
		code = gs_errno()^
		if code != EINTR {return {}, code}
	}
	return {}, code
}

@(private)
stat_fd :: proc(fd: i32) -> (Stat, bool) {
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK {return {}, false}
	return stat_of(s), true
}

@(private)
close_fd :: proc(fd: i32) {
	if fd >= 0 {posix.close(posix.FD(fd))}
}

// Open one child directory and confirm it is the entry that was examined.
@(private)
open_checked :: proc(parent: i32, name: string, seen: Stat) -> i32 {
	c: Cname
	path, ok := cname(&c, name)
	if !ok {return -1}
	fault(.Before_Open, name)
	fd := i32(posix.openat(posix.FD(parent), path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return -1}
	s, stated := stat_fd(fd)
	if !stated || s.dev != seen.dev || s.ino != seen.ino {
		close_fd(fd)
		return -1
	}
	return fd
}

// A trusted base may be reached through links.
@(private)
open_base :: proc(path: string) -> (fd: i32, s: Stat, ok: bool) {
	c: Cname
	name := cname(&c, path) or_return
	fd = i32(posix.open(name, {.DIRECTORY, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return}
	s, ok = stat_fd(fd)
	if !ok {close_fd(fd)}
	return
}

// No granting ACL on the descriptor. ENOENT is the only proof of absence.
@(private)
acl_free_of_grants :: proc(fd: i32) -> bool {
	for _ in 0 ..< EINTR_RETRIES {
		acl := gs_acl_get(fd, ACL_TYPE_EXTENDED)
		if acl != nil {
			gs_acl_free(acl)
			return false
		}
		if code := gs_errno()^; code != EINTR {return code == ENOENT}
	}
	return false
}

Dir_State :: enum u8 {
	Absent,
	Safe,
	Unsafe,
}

// Walk private directories below a trusted base. Each component must be an
// owned 0700 directory without ACL entries on the device of the base.
@(private)
open_private :: proc(base: string, parts: []string) -> (fd: i32, device: u64, state: Dir_State) {
	current, base_stat, ok := open_base(base)
	if !ok {return -1, 0, .Unsafe}
	for part in parts {
		s, code := stat_at(current, part)
		next: i32 = -1
		if code == 0 && kind_of(s) == .Directory && s.uid == u32(posix.geteuid()) &&
		   s.mode & 0o7777 == PRIVATE_MODE && s.dev == base_stat.dev {
			next = open_checked(current, part, s)
			if next >= 0 && !acl_free_of_grants(next) {
				close_fd(next)
				next = -1
			}
		}
		close_fd(current)
		if next < 0 {return -1, 0, .Absent if code == ENOENT else .Unsafe}
		current = next
	}
	return current, base_stat.dev, .Safe
}

directory_state :: proc(base: string, parts: []string) -> Dir_State {
	fd, _, state := open_private(base, parts)
	close_fd(fd)
	return state
}

// False only when some component is provably missing. A link or a wrong kind on
// the way is never followed and leaves absence unestablished.
entry_present :: proc(base: string, parts: []string) -> bool {
	current, _, ok := open_base(base)
	if !ok {return true}
	defer close_fd(current)
	for part, i in parts {
		s, code := stat_at(current, part)
		if code != 0 {return code != ENOENT}
		if i == len(parts) - 1 || kind_of(s) != .Directory {return true}
		next := open_checked(current, part, s)
		if next < 0 {return true}
		close_fd(current)
		current = next
	}
	return true
}

// A base that does not exist holds no configuration entry.
config_entry_absent :: proc(config_base: string) -> bool {
	c: Cname
	name, ok := cname(&c, config_base)
	if !ok {return false}
	s: posix.stat_t
	if posix.stat(name, &s) != .OK {return gs_errno()^ == ENOENT}
	return !entry_present(config_base, {"noko", "config.toml"})
}

Config_Read :: enum u8 {
	Absent,
	Read,
	Unreadable,
	// `.noko` is a link or not a directory, so nothing below it was read.
	Unsafe_Root,
}

// Read `base/.noko/config.json` without following links below the base.
read_config :: proc(base: string, allocator: mem.Allocator) -> (data: []u8, state: Config_Read) {
	root, _, ok := open_base(base)
	if !ok {return nil, .Unreadable}
	defer close_fd(root)
	s, code := stat_at(root, ".noko")
	if code != 0 {return nil, .Absent if code == ENOENT else .Unreadable}
	if kind_of(s) != .Directory {return nil, .Unsafe_Root}
	dir := open_checked(root, ".noko", s)
	if dir < 0 {return nil, .Unreadable}
	defer close_fd(dir)
	seen, seen_code := stat_at(dir, "config.json")
	if seen_code != 0 {return nil, .Absent if seen_code == ENOENT else .Unreadable}
	if kind_of(seen) != .Regular || seen.size > gs.MAX_CONFIG_BYTES {return nil, .Unreadable}
	fd := i32(posix.openat(posix.FD(dir), "config.json", {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return nil, .Unreadable}
	defer close_fd(fd)
	opened, stated := stat_fd(fd)
	if !stated || kind_of(opened) != .Regular || opened.dev != seen.dev || opened.ino != seen.ino {
		return nil, .Unreadable
	}
	// One spare byte detects growth.
	size := int(seen.size) // bounded by MAX_CONFIG_BYTES above
	capacity: int = size + 1
	buf, err := make([]u8, capacity, allocator)
	if err != nil {return nil, .Unreadable}
	// `done` only grows and never passes `capacity`, so it is always a valid offset.
	done: int = 0
	failed := false
	for done < capacity {
		room: int = capacity - done
		n := int(posix.read(posix.FD(fd), raw_data(buf[done:]), uint(room)))
		if n < 0 && gs_errno()^ == EINTR {continue}
		if n <= 0 || n > room {
			failed = n != 0
			break
		}
		done += n
	}
	if failed || done != size {
		delete(buf, allocator)
		return nil, .Unreadable
	}
	return buf[:done], .Read
}

// Copy of the canonical form of an existing directory.
canonical_directory :: proc(path: string, allocator: mem.Allocator) -> (out: string, ok: bool) {
	c: Cname
	name := cname(&c, path) or_return
	resolved: [MAX_PATH]u8
	if posix.realpath(name, raw_data(resolved[:])) == nil {return}
	s: posix.stat_t
	if posix.stat(cstring(&resolved[0]), &s) != .OK || kind_of(stat_of(s)) != .Directory {return}
	text := string(cstring(&resolved[0]))
	if !utf8.valid_string(text) {return}
	copied, err := strings.clone(text, allocator)
	return copied, err == nil
}

// Owns every retained name until `observation_destroy`.
Observation :: struct {
	entries:   [dynamic]gs.Log_Entry,
	aged:      [dynamic]string,
	owned:     [dynamic]string,
	allocator: mem.Allocator,
}

observation_init :: proc(o: ^Observation, allocator: mem.Allocator) {
	o.allocator = allocator
	o.entries.allocator = allocator
	o.aged.allocator = allocator
	o.owned.allocator = allocator
}

observation_destroy :: proc(o: ^Observation) {
	for s in o.owned {delete(s, o.allocator)}
	delete(o.owned)
	delete(o.entries)
	delete(o.aged)
	o^ = {}
}

@(private)
keep :: proc(o: ^Observation, parts: []string) -> (string, bool) {
	s, err := strings.concatenate(parts, o.allocator)
	if err != nil {return "", false}
	if _, aerr := append(&o.owned, s); aerr != nil {
		delete(s, o.allocator)
		return "", false
	}
	return s, true
}

@(private)
free_names :: proc(names: ^[dynamic]string, allocator: mem.Allocator) {
	for n in names {delete(n, allocator)}
	delete(names^)
}

// Complete names of one directory in byte order. A partial listing, an exceeded
// bound or a change during the read fails.
@(private)
list_names :: proc(fd: i32, label: string, budget: ^int, allocator: mem.Allocator) -> (names: [dynamic]string, ok: bool) {
	names.allocator = allocator
	before := stat_fd(fd) or_return
	// An independent open description keeps the caller offset untouched.
	own := i32(posix.openat(posix.FD(fd), ".", {.DIRECTORY, .CLOEXEC, .NONBLOCK}))
	if own < 0 {return}
	handle := posix.fdopendir(posix.FD(own))
	if handle == nil {
		close_fd(own)
		return
	}
	defer posix.closedir(handle)
	for {
		gs_errno()^ = 0
		entry := posix.readdir(handle)
		if entry == nil {
			if gs_errno()^ != 0 {return}
			break
		}
		name := string(cstring(rawptr(&entry.d_name[0])))
		if name == "." || name == ".." {continue}
		if budget^ <= 0 {return}
		budget^ -= 1
		copied, err := strings.clone(name, allocator)
		if err != nil {return}
		if _, aerr := append(&names, copied); aerr != nil {
			delete(copied, allocator)
			return
		}
	}
	slice.sort(names[:])
	fault(.Listed, label)
	after := stat_fd(fd) or_return
	if after.mtime_ns != before.mtime_ns || after.ctime_ns != before.ctime_ns {return}
	return names, true
}

// Immediate entries of a private logs directory. Leaves are only statted.
observe_logs :: proc(o: ^Observation, base: string, parts: []string) -> gs.Logs_State {
	fd, _, state := open_private(base, parts)
	switch state {
	case .Absent: return .Missing
	case .Unsafe: return .Unavailable
	case .Safe:
	}
	defer close_fd(fd)
	before, stated := stat_fd(fd)
	if !stated {return .Unavailable}
	budget := MAX_ENTRIES
	names, ok := list_names(fd, "logs", &budget, o.allocator)
	defer free_names(&names, o.allocator)
	if !ok {return .Unavailable}
	for name in names {
		fault(.Before_Leaf, name)
		s, code := stat_at(fd, name)
		if code != 0 {return .Unavailable}
		kept, copied := keep(o, {name})
		if !copied {return .Unavailable}
		entry := gs.Log_Entry{name = kept, kind = kind_of(s), size = s.size, mtime_ns = s.mtime_ns}
		if _, err := append(&o.entries, entry); err != nil {return .Unavailable}
	}
	// The directory must be unchanged once every leaf has been examined.
	after, checked := stat_fd(fd)
	if !checked || after.mtime_ns != before.mtime_ns || after.ctime_ns != before.ctime_ns {return .Unavailable}
	return .Listed
}

@(private)
Walk :: struct {
	o:      ^Observation,
	device: u64,
	now_ns: i128,
	budget: int,
	failed: bool,
}

// True only when every node is a regular file or readable directory strictly
// older than the cutoff. A young or unsafe node is not listed. An exceeded
// bound or a change during the walk fails the whole observation.
@(private)
tree_aged :: proc(w: ^Walk, parent: i32, name: string, depth: int) -> bool {
	fault(.Before_Leaf, name)
	s, code := stat_at(parent, name)
	if code != 0 {
		w.failed = true
		return false
	}
	if !gs.node_aged(s.mtime_ns, w.now_ns) || s.dev != w.device {return false}
	switch kind_of(s) {
	case .Regular: return true
	case .Link, .Special: return false
	case .Directory:
	}
	if depth >= MAX_DEPTH {
		w.failed = true
		return false
	}
	if s.mode & 0o444 == 0 {return false}
	fd := open_checked(parent, name, s)
	if fd < 0 {return false}
	defer close_fd(fd)
	names, ok := list_names(fd, name, &w.budget, w.o.allocator)
	defer free_names(&names, w.o.allocator)
	if !ok {
		w.failed = true
		return false
	}
	for child in names {
		if !tree_aged(w, fd, child, depth + 1) {return false}
	}
	return true
}

@(private)
collect_children :: proc(w: ^Walk, fd: i32, relative: string) {
	names, ok := list_names(fd, relative, &w.budget, w.o.allocator)
	defer free_names(&names, w.o.allocator)
	if !ok {
		w.failed = true
		return
	}
	for name in names {
		if w.failed {return}
		if !tree_aged(w, fd, name, 0) {continue}
		path, copied := keep(w.o, {relative, "/", name})
		if !copied || !utf8.valid_string(path) {
			w.failed = true
			return
		}
		if _, err := append(&w.o.aged, path); err != nil {
			w.failed = true
			return
		}
	}
}

@(private)
scan_history :: proc(w: ^Walk, fd: i32, relative: string, depth: int) {
	names, ok := list_names(fd, relative, &w.budget, w.o.allocator)
	defer free_names(&names, w.o.allocator)
	if !ok || depth >= MAX_DEPTH {
		w.failed = true
		return
	}
	for name in names {
		if w.failed {return}
		s, code := stat_at(fd, name)
		if code != 0 {
			w.failed = true
			return
		}
		if kind_of(s) != .Directory || s.dev != w.device {continue}
		child := open_checked(fd, name, s)
		if child < 0 {
			w.failed = true
			return
		}
		defer close_fd(child)
		path, copied := keep(w.o, {relative, "/", name})
		if !copied {
			w.failed = true
			return
		}
		if name == "snapshots" {
			collect_children(w, child, path)
		} else {
			scan_history(w, child, path, depth + 1)
		}
	}
}

// Aged generated entries below the generated root `base/parts`, receipts first
// and then history, each bytewise ordered. A failure reports no path.
observe_generated :: proc(o: ^Observation, base: string, parts: []string, now_ns: i128) -> (ok: bool) {
	fd, device, state := open_private(base, parts)
	switch state {
	case .Absent: return true
	case .Unsafe: return false
	case .Safe:
	}
	close_fd(fd)
	w := Walk{o = o, device = device, now_ns = now_ns, budget = MAX_ENTRIES}
	defer if !ok {clear(&o.aged)}
	full: [8]string
	n := copy(full[:], parts)
	Category :: struct {
		first, second, relative: string,
		history:                 bool,
	}
	for category in ([2]Category{{"events", "receipts", "events/receipts", false}, {"workflow-history", "", "workflow-history", true}}) {
		full[n] = category.first
		full[n + 1] = category.second
		length := n + (2 if category.second != "" else 1)
		dir, _, found := open_private(base, full[:length])
		if found == .Absent {continue}
		if found == .Unsafe {return false}
		defer close_fd(dir)
		start := len(o.aged)
		if category.history {
			scan_history(&w, dir, category.relative, 0)
		} else {
			collect_children(&w, dir, category.relative)
		}
		if w.failed {return false}
		slice.sort(o.aged[start:])
	}
	return true
}
