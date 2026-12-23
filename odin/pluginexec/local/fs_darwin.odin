#+build darwin
// Bounded filesystem helpers. No path component named by a plugin is followed
// through a link. Allocations use context.allocator, which callers bind to a
// per-operation arena.
package pluginexec_local

import "core:slice"
import "core:strconv"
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

@(private)
cstr :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s)
}

@(private)
join :: proc(parts: ..string) -> string {
	return strings.join(parts, "/")
}

@(private)
canonical :: proc(path: string) -> (string, bool) {
	if path == "" || strings.index_byte(path, 0) >= 0 {return "", false}
	resolved: [posix.PATH_MAX + 1]u8
	got := posix.realpath(cstr(path), raw_data(resolved[:]))
	if got == nil {return "", false}
	return strings.clone(string(got)), true
}

@(private)
mode_of :: proc(s: posix.stat_t) -> u32 {
	return u32(transmute(posix._mode_t)s.st_mode)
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
}

// A single-link regular file of the caller that no one else can write.
@(private)
read_file :: proc(path: string, limit: int) -> (data: []u8, mode: u32, status: Read_Status) {
	fd := posix.open(cstr(path), {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return nil, 0, pxl_errno()^ == ENOENT ? .Missing : .Unsafe}
	defer posix.close(fd)
	s: posix.stat_t
	if posix.fstat(fd, &s) != .OK {return nil, 0, .Unsafe}
	mode = mode_of(s)
	if mode & TYPE_MASK != TYPE_FILE || mode & 0o022 != 0 || s.st_nlink != 1 || u32(s.st_uid) != u32(posix.geteuid()) {
		return nil, 0, .Unsafe
	}
	if s.st_size < 0 || int(s.st_size) > limit {return nil, 0, .Unsafe}
	buf := make([]u8, int(s.st_size) + 1)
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
	return buf[:done], mode, .Ok
}

@(private)
write_fd :: proc(fd: posix.FD, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		remaining := len(data) - done
		n := posix.write(fd, raw_data(data[done:]), uint(remaining))
		if n < 0 && pxl_errno()^ == EINTR {continue}
		if n <= 0 || int(n) > remaining {return false}
		done += int(n)
	}
	return true
}

@(private)
full_sync :: proc(fd: posix.FD) -> bool {
	return posix.fsync(fd) == .OK && posix.fcntl(fd, transmute(posix.FCNTL_Cmd)i32(F_FULLFSYNC)) == 0
}

// A new private file that must not exist yet.
@(private)
create_file :: proc(path: string, data: []u8, mode: u16) -> bool {
	fd := posix.open(cstr(path), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)mode)
	if fd < 0 {return false}
	ok := posix.fchmod(fd, transmute(posix.mode_t)mode) == .OK && write_fd(fd, data) && full_sync(fd)
	if posix.close(fd) != .OK {ok = false}
	if !ok {_ = posix.unlink(cstr(path))}
	return ok
}

@(private)
sync_dir :: proc(path: string) -> bool {
	fd := posix.open(cstr(path), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return false}
	defer posix.close(fd)
	return posix.fsync(fd) == .OK
}

// Rename inside one directory. The rename is the commit.
@(private)
rename_in :: proc(dir, from, to: string) -> bool {
	fd := posix.open(cstr(dir), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return false}
	defer posix.close(fd)
	return posix.renameat(fd, cstr(from), fd, cstr(to)) == .OK && posix.fsync(fd) == .OK
}

// The decimal process ID, used to keep private scratch names apart.
@(private)
process_name :: proc() -> string {
	digits: [24]u8
	return strings.clone(strconv.write_uint(digits[:], u64(posix.getpid()), 10))
}

// Atomic private replacement of dir/name.
@(private)
replace_file :: proc(dir, name: string, data: []u8) -> bool {
	staged := strings.concatenate({".", name, ".stage.", process_name()})
	path := join(dir, staged)
	_ = posix.unlink(cstr(path))
	if !create_file(path, data, 0o600) {return false}
	if !rename_in(dir, staged, name) {
		_ = posix.unlink(cstr(path))
		return false
	}
	return true
}

// Create dir when absent and require a private directory of the caller.
@(private)
private_dir :: proc(path: string) -> bool {
	if posix.mkdir(cstr(path), transmute(posix.mode_t)u16(0o700)) != .OK && pxl_errno()^ != EEXIST {return false}
	s: posix.stat_t
	if posix.lstat(cstr(path), &s) != .OK {return false}
	mode := mode_of(s)
	return mode & TYPE_MASK == TYPE_DIR && mode & 0o777 == 0o700 && u32(s.st_uid) == u32(posix.geteuid())
}

@(private)
entry_names :: proc(dir: string) -> (names: []string, ok: bool) {
	stream := posix.opendir(cstr(dir))
	if stream == nil {return}
	defer posix.closedir(stream)
	list := make([dynamic]string)
	for {
		entry := posix.readdir(stream)
		if entry == nil {break}
		name := string(cstring(rawptr(&entry.d_name[0])))
		if name == "." || name == ".." {continue}
		if len(list) >= MAX_TREE_FILES {return}
		append(&list, strings.clone(name))
	}
	slice.sort(list[:])
	return list[:], true
}

@(private)
remove_tree :: proc(path: string, depth := 0) -> bool {
	s: posix.stat_t
	if posix.lstat(cstr(path), &s) != .OK {return pxl_errno()^ == ENOENT}
	if mode_of(s) & TYPE_MASK != TYPE_DIR {return posix.unlink(cstr(path)) == .OK}
	if depth > MAX_TREE_DEPTH {return false}
	names := entry_names(path) or_return
	for name in names {
		if !remove_tree(join(path, name), depth + 1) {return false}
	}
	return posix.rmdir(cstr(path)) == .OK
}

@(private)
collect :: proc(root, prefix: string, depth: int, out: ^[dynamic]Tree_File, total: ^int) -> bool {
	if depth > MAX_TREE_DEPTH {return false}
	names := entry_names(prefix == "" ? root : join(root, prefix)) or_return
	for name in names {
		relative := prefix == "" ? name : join(prefix, name)
		path := join(root, relative)
		s: posix.stat_t
		if posix.lstat(cstr(path), &s) != .OK {return false}
		if mode_of(s) & TYPE_MASK == TYPE_DIR {
			collect(root, relative, depth + 1, out, total) or_return
			continue
		}
		data, mode, status := read_file(path, MAX_TREE_BYTES)
		if status != .Ok || len(out) >= MAX_TREE_FILES {return false}
		total^ += len(data)
		if total^ > MAX_TREE_BYTES || !px.valid_relative_path(relative) {return false}
		append(out, Tree_File{relative, mode & 0o100 != 0, data})
	}
	return true
}

// Every regular file below root. Links and special files refuse the tree.
@(private)
read_tree :: proc(root: string) -> (files: []Tree_File, ok: bool) {
	list := make([dynamic]Tree_File)
	total := 0
	collect(root, "", 0, &list, &total) or_return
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

// Digest over sorted relative path, permissions, kind, size and content. For one
// file it equals the registry's single file tree digest.
@(private)
tree_digest :: proc(files: []Tree_File) -> string {
	sorted := slice.clone(files)
	slice.sort_by(sorted, proc(a, b: Tree_File) -> bool {return a.path < b.path})
	bytes := make([dynamic]u8)
	put_u64 :: proc(out: ^[dynamic]u8, value: u64) {
		for i in 0 ..< 8 {append(out, u8(value >> uint(8 * (7 - i))))}
	}
	for file in sorted {
		put_u64(&bytes, u64(len(file.path)))
		append(&bytes, file.path)
		mode: u32 = file.executable ? 0o700 : 0o600
		append(&bytes, u8(mode >> 24), u8(mode >> 16), u8(mode >> 8), u8(mode))
		append(&bytes, u8('f'))
		put_u64(&bytes, u64(len(file.data)))
		append(&bytes, ..file.data)
	}
	return hex_of(bytes[:])
}

// An advisory lock held until unlock. Waiting is bounded to about ten seconds.
@(private)
lock :: proc(path: string) -> (fd: posix.FD, ok: bool) {
	fd = posix.open(cstr(path), {.CREAT, .RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {return -1, false}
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
