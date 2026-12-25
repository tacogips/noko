#+build darwin
// Descriptor-relative, no-follow filesystem operations. Callers run inside an
// arena, so returned strings are not freed one by one.
package pkgstore_local

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import view "../../pkgview"

foreign import libsystem "system:c"

@(default_calling_convention = "c")
foreign libsystem {
	@(private, link_name = "__error")
	c_errno :: proc() -> ^i32 ---
	@(private, link_name = "flock")
	c_flock :: proc(fd: i32, operation: i32) -> i32 ---
}

@(private)
ENOENT :: 2
@(private)
LOCK_SHARED :: 1
@(private)
LOCK_EXCLUSIVE :: 2
@(private)
LOCK_NONBLOCK :: 4
@(private)
TYPE_MASK :: 0o170000
@(private)
TYPE_DIRECTORY :: 0o040000
@(private)
TYPE_REGULAR :: 0o100000

@(private)
Stat_Result :: enum u8 {
	Found,
	Absent,
	Failed,
}

@(private)
Meta :: struct {
	size, links: u64,
	device, inode: u64,
	mode:        u32,
}

@(private)
cstr :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s)
}

@(private)
join :: proc(base, rel: string) -> string {
	if rel == "" {return base}
	if strings.has_suffix(base, "/") {return strings.concatenate({base, rel})}
	return strings.concatenate({base, "/", rel})
}

// Lexical standardization of a typed path against an absolute base.
@(private)
lexical :: proc(base, path: string) -> string {
	full := path if strings.has_prefix(path, "/") else join(base, path)
	parts := make([dynamic]string)
	rest := full
	for len(rest) > 0 {
		slash := strings.index_byte(rest, '/')
		part := rest if slash < 0 else rest[:slash]
		rest = "" if slash < 0 else rest[slash + 1:]
		switch part {
		case "", ".":
		case "..":
			if len(parts) > 0 {pop(&parts)}
		case:
			append(&parts, part)
		}
	}
	return strings.concatenate({"/", strings.join(parts[:], "/")})
}

@(private)
parent_of :: proc(path: string) -> (string, string) {
	slash := strings.last_index_byte(path, '/')
	if slash < 0 {return ".", path}
	return path[:max(slash, 1)], path[slash + 1:]
}

// True when inner equals outer or lies below it, by whole components.
@(private)
within :: proc(outer, inner: string) -> bool {
	if !strings.has_prefix(inner, outer) {return false}
	return len(inner) == len(outer) || outer == "/" || inner[len(outer)] == '/'
}

@(private)
is_dir :: proc(m: Meta) -> bool {return m.mode & TYPE_MASK == TYPE_DIRECTORY}
@(private)
is_reg :: proc(m: Meta) -> bool {return m.mode & TYPE_MASK == TYPE_REGULAR}

@(private)
meta_of :: proc(s: posix.stat_t) -> Meta {
	return Meta{size = u64(max(s.st_size, 0)), links = u64(s.st_nlink), device = u64(s.st_dev), inode = u64(s.st_ino), mode = u32(transmute(posix._mode_t)s.st_mode)}
}

@(private)
stat_at :: proc(dir: i32, name: string) -> (Meta, Stat_Result) {
	s: posix.stat_t
	if posix.fstatat(posix.FD(dir), cstr(name), &s, {.SYMLINK_NOFOLLOW}) == .OK {return meta_of(s), .Found}
	return {}, .Absent if c_errno()^ == ENOENT else .Failed
}

@(private)
close_fd :: proc(fd: i32) {
	if fd >= 0 {posix.close(posix.FD(fd))}
}

@(private)
open_dir_at :: proc(dir: i32, name: string) -> i32 {
	return i32(posix.openat(posix.FD(dir), cstr(name), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
}

@(private)
private_mode :: proc(bits: u16) -> posix.mode_t {
	return transmute(posix.mode_t)bits
}

// Open an absolute normalized directory without following any link. With
// create, missing components are made private to the owner.
@(private)
open_dir :: proc(path: string, create := false) -> (fd: i32, result: Stat_Result) {
	if len(path) == 0 || path[0] != '/' {return -1, .Failed}
	current := i32(posix.open("/", {.DIRECTORY, .CLOEXEC}))
	if current < 0 {return -1, .Failed}
	rest := path[1:]
	for len(rest) > 0 {
		slash := strings.index_byte(rest, '/')
		part := rest if slash < 0 else rest[:slash]
		rest = "" if slash < 0 else rest[slash + 1:]
		if part == "" {continue}
		child := open_dir_at(current, part)
		if child < 0 && c_errno()^ == ENOENT {
			if !create {
				close_fd(current)
				return -1, .Absent
			}
			_ = posix.mkdirat(posix.FD(current), cstr(part), private_mode(0o700))
			child = open_dir_at(current, part)
		}
		close_fd(current)
		if child < 0 {return -1, .Failed}
		current = child
	}
	return current, .Found
}

// Sorted entry names without "." and "..".
@(private)
list_dir :: proc(fd: i32) -> ([]string, bool) {
	again := open_dir_at(fd, ".")
	if again < 0 {return nil, false}
	dir := posix.fdopendir(posix.FD(again))
	if dir == nil {
		close_fd(again)
		return nil, false
	}
	defer posix.closedir(dir)
	names := make([dynamic]string)
	for {
		c_errno()^ = 0
		entry := posix.readdir(dir)
		if entry == nil {break}
		name := strings.clone_from_cstring(cstring(raw_data(entry.d_name[:])))
		if name == "." || name == ".." {continue}
		if len(names) >= ENTRY_LIMIT {return nil, false}
		append(&names, name)
	}
	if c_errno()^ != 0 {return nil, false}
	slice.sort(names[:])
	return names[:], true
}

// Read one regular file of at most DOCUMENT_LIMIT bytes.
@(private)
read_at :: proc(dir: i32, name: string) -> ([]u8, Stat_Result) {
	fd := i32(posix.openat(posix.FD(dir), cstr(name), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return nil, .Absent if c_errno()^ == ENOENT else .Failed}
	defer close_fd(fd)
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK {return nil, .Failed}
	m := meta_of(s)
	if !is_reg(m) || m.size > DOCUMENT_LIMIT {return nil, .Failed}
	size := int(m.size)
	buf := make([]u8, size + 1)
	done := 0
	for done < len(buf) {
		want := len(buf) - done
		n := posix.read(posix.FD(fd), raw_data(buf[done:]), uint(want))
		if n < 0 {return nil, .Failed}
		if n == 0 {break}
		done += int(n)
	}
	if done != size {return nil, .Failed}
	return buf[:size], .Found
}

@(private)
read_path :: proc(path: string) -> ([]u8, Stat_Result) {
	parent, leaf := parent_of(path)
	dir, found := open_dir(parent)
	if found != .Found {return nil, found}
	defer close_fd(dir)
	return read_at(dir, leaf)
}

@(private)
write_all :: proc(fd: i32, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		want := len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), uint(want))
		if n <= 0 {return false}
		done += int(n)
	}
	return true
}

// Per-call fault injection for the lockfile directory confirmation.
@(private)
Atomic_Test_Seam :: struct {
	fail_path_name: string,
	fail_path_device, fail_path_inode: u64,
	saw_path_failure: bool,
	fail_journal_rename, saw_journal_rename: bool,
	fail_journal_sync, saw_journal_sync: bool,
	fail_lock_sync, saw_lock_sync: bool,
	fail_lock_rename, saw_lock_rename: bool,
	fail_backup_restore, saw_backup_restore: bool,
	fail_receipt_restore, saw_receipt_restore: bool,
	fail_undo_journal_unlink, saw_undo_journal_unlink: bool,
	fail_undo_journal_sync, saw_undo_journal_sync: bool,
	events: [dynamic]string,
}

// Confirm the directory entry even when it existed before this attempt: a
// previous failed confirmation may have left a directory behind.
@(private)
open_managed_child :: proc(parent: i32, name: string, seam: ^Atomic_Test_Seam) -> i32 {
	child := open_dir_at(parent, name)
	if child < 0 && c_errno()^ == ENOENT {
		_ = posix.mkdirat(posix.FD(parent), cstr(name), private_mode(0o700))
		child = open_dir_at(parent, name)
	}
	if child < 0 {return -1}
	if seam != nil {
		st: posix.stat_t
		if posix.fstat(posix.FD(parent), &st) != .OK {close_fd(child); return -1}
		m := meta_of(st)
		if seam.fail_path_name == name && seam.fail_path_device == m.device && seam.fail_path_inode == m.inode {
			seam.saw_path_failure = true
			close_fd(child)
			return -1
		}
	}
	if posix.fsync(posix.FD(parent)) != .OK {close_fd(child); return -1}
	if seam != nil {append(&seam.events, fmt.aprintf("path:%s", name))}
	return child
}

@(private)
open_managed_root :: proc(store_root: string, packages: bool, seam: ^Atomic_Test_Seam) -> (i32, Stat_Result) {
	noko, leaf := parent_of(store_root)
	base, name := parent_of(noko)
	if leaf != "packages" || name != ".noko" {return -1, .Failed}
	parent, found := open_dir(base, true)
	if found != .Found {return -1, found}
	child := open_managed_child(parent, name, seam)
	close_fd(parent)
	if child < 0 {return -1, .Failed}
	if !packages {return child, .Found}
	store := open_managed_child(child, leaf, seam)
	close_fd(child)
	if store < 0 {return -1, .Failed}
	return store, .Found
}

@(private)
Atomic_Result :: enum { Unpublished, Visible, Confirmed }

// Replace one file atomically through a flushed private temporary.
@(private)
write_atomic :: proc(dir: i32, name: string, data: []u8, mode: u16, seam: ^Atomic_Test_Seam = nil) -> Atomic_Result {
	temporary := fmt.aprintf(".%s.tmp-%d", name, posix.getpid())
	_ = posix.unlinkat(posix.FD(dir), cstr(temporary), {})
	fd := i32(posix.openat(posix.FD(dir), cstr(temporary), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, private_mode(mode)))
	if fd < 0 {return .Unpublished}
	written := write_all(fd, data) && posix.fchmod(posix.FD(fd), private_mode(mode)) == .OK && posix.fsync(posix.FD(fd)) == .OK
	close_fd(fd)
	if written && seam != nil && name == JOURNAL_NAME {
		seam.saw_journal_rename = true
		if seam.fail_journal_rename {
			_ = posix.unlinkat(posix.FD(dir), cstr(temporary), {})
			return .Unpublished
		}
	}
	if written && seam != nil && seam.fail_receipt_restore && strings.has_suffix(name, ".json") && name != LOCKFILE_NAME && name != JOURNAL_NAME {
		seam.saw_receipt_restore = true
		_ = posix.unlinkat(posix.FD(dir), cstr(temporary), {})
		return .Unpublished
	}
	if written && seam != nil && name == LOCKFILE_NAME {
		seam.saw_lock_rename = true
		if seam.fail_lock_rename {
			_ = posix.unlinkat(posix.FD(dir), cstr(temporary), {})
			return .Unpublished
		}
	}
	if !written || posix.renameat(posix.FD(dir), cstr(temporary), posix.FD(dir), cstr(name)) != .OK {
		_ = posix.unlinkat(posix.FD(dir), cstr(temporary), {})
		return .Unpublished
	}
	if seam != nil && name == JOURNAL_NAME {
		append(&seam.events, "store:sync")
		seam.saw_journal_sync = true
		if seam.fail_journal_sync {return .Visible}
	}
	if seam != nil && name == LOCKFILE_NAME {
		append(&seam.events, "lock:sync")
		seam.saw_lock_sync = true
		if seam.fail_lock_sync {return .Visible}
	}
	return .Confirmed if posix.fsync(posix.FD(dir)) == .OK else .Visible
}

@(private)
rename_at :: proc(from_dir: i32, from: string, to_dir: i32, to: string) -> bool {
	return posix.renameat(posix.FD(from_dir), cstr(from), posix.FD(to_dir), cstr(to)) == .OK
}

// Remove one entry and everything below it. Links are unlinked, never followed.
@(private)
remove_tree :: proc(dir: i32, name: string) {
	child := open_dir_at(dir, name)
	if child < 0 {
		_ = posix.unlinkat(posix.FD(dir), cstr(name), {})
		return
	}
	names, ok := list_dir(child)
	if ok {
		for entry in names {remove_tree(child, entry)}
	}
	close_fd(child)
	_ = posix.unlinkat(posix.FD(dir), cstr(name), {.REMOVEDIR})
}

// Checked variant for transaction recovery and backup cleanup.
@(private)
remove_tree_checked :: proc(dir: i32, name: string) -> bool {
	_, found := stat_at(dir, name)
	if found == .Absent {return true}
	if found != .Found {return false}
	child := open_dir_at(dir, name)
	if child < 0 {return posix.unlinkat(posix.FD(dir), cstr(name), {}) == .OK}
	names, ok := list_dir(child)
	if ok {
		for entry in names {
			if !remove_tree_checked(child, entry) {ok = false}
		}
	}
	close_fd(child)
	if !ok {return false}
	return posix.unlinkat(posix.FD(dir), cstr(name), {.REMOVEDIR}) == .OK
}

@(private)
Copy_Budget :: struct {
	entries: int,
	bytes:   u64,
}

@(private)
copy_file :: proc(from_dir, to_dir: i32, name: string, size: u64, executable: bool) -> bool {
	source := i32(posix.openat(posix.FD(from_dir), cstr(name), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if source < 0 {return false}
	defer close_fd(source)
	mode: u16 = 0o755 if executable else 0o644
	target := i32(posix.openat(posix.FD(to_dir), cstr(name), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, private_mode(mode)))
	if target < 0 {return false}
	defer close_fd(target)
	chunk: [32 * 1024]u8
	left := size
	for left > 0 {
		want := int(min(left, u64(len(chunk))))
		n := posix.read(posix.FD(source), raw_data(chunk[:]), uint(want))
		if n <= 0 || !write_all(target, chunk[:int(n)]) {return false}
		left -= u64(n)
	}
	return posix.fchmod(posix.FD(target), private_mode(mode)) == .OK && posix.fsync(posix.FD(target)) == .OK
}

// Copy the regular files of a package tree. Ignored names stay behind. Links,
// special files and hard links are refused.
@(private)
copy_tree :: proc(from_dir, to_dir: i32, depth: int, budget: ^Copy_Budget) -> bool {
	if depth > DEPTH_LIMIT {return false}
	names, ok := list_dir(from_dir)
	if !ok {return false}
	for name in names {
		if view.ignored_name(name) {continue}
		budget.entries += 1
		if budget.entries > ENTRY_LIMIT {return false}
		m, found := stat_at(from_dir, name)
		if found != .Found {return false}
		if is_dir(m) {
			if posix.mkdirat(posix.FD(to_dir), cstr(name), private_mode(0o755)) != .OK {return false}
			source := open_dir_at(from_dir, name)
			target := open_dir_at(to_dir, name)
			copied := source >= 0 && target >= 0 && copy_tree(source, target, depth + 1, budget)
			close_fd(source)
			close_fd(target)
			if !copied {return false}
		} else if is_reg(m) && m.links == 1 {
			if m.size > FILE_LIMIT || TOTAL_LIMIT - budget.bytes < m.size {return false}
			budget.bytes += m.size
			if !copy_file(from_dir, to_dir, name, m.size, m.mode & 0o100 != 0) {return false}
		} else {
			return false
		}
	}
	return posix.fsync(posix.FD(to_dir)) == .OK
}

// Copy source_path into the new directory parent/name.
@(private)
copy_into :: proc(source_path: string, parent: i32, name: string) -> bool {
	source, found := open_dir(source_path)
	if found != .Found {return false}
	defer close_fd(source)
	if posix.mkdirat(posix.FD(parent), cstr(name), private_mode(0o755)) != .OK {return false}
	target := open_dir_at(parent, name)
	if target < 0 {return false}
	defer close_fd(target)
	budget: Copy_Budget
	return copy_tree(source, target, 0, &budget)
}
