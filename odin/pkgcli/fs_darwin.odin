#+build darwin
// Descriptor-relative, no-follow filesystem capture. Reads never create.
package pkgcli

import "core:slice"
import "core:strings"
import "core:sys/posix"
import zip "../pkgarchive"

foreign import libsystem "system:c"

@(default_calling_convention = "c")
foreign libsystem {
	@(private, link_name = "__error")
	c_errno :: proc() -> ^i32 ---
	@(private, link_name = "renameatx_np")
	c_renameatx :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
	@(private, link_name = "flock")
	c_flock :: proc(fd: i32, operation: i32) -> i32 ---
}

@(private)
ENOENT :: 2

// NFC of a valid UTF-8 path.
@(private)
nfc :: proc(path: string) -> (string, bool) {
	composed, status := zip.compose_nfc(path, context.allocator)
	return composed, status == .Composed
}

@(private)
Meta :: struct {
	dev, ino, links, size: u64,
	mtime, mtime_ns:       i64,
	uid, mode:             u32,
}

@(private)
S_TYPE :: 0o170000
@(private)
S_DIR :: 0o040000
@(private)
S_REG :: 0o100000

@(private)
meta_of :: proc(s: posix.stat_t) -> Meta {
	return Meta {
		dev = u64(u32(s.st_dev)),
		ino = u64(s.st_ino),
		links = u64(s.st_nlink),
		size = u64(max(s.st_size, 0)),
		mtime = i64(s.st_mtim.tv_sec),
		mtime_ns = i64(s.st_mtim.tv_nsec),
		uid = u32(s.st_uid),
		mode = u32(transmute(posix._mode_t)s.st_mode),
	}
}

@(private)
is_dir :: proc(m: Meta) -> bool {return m.mode & S_TYPE == S_DIR}
@(private)
is_reg :: proc(m: Meta) -> bool {return m.mode & S_TYPE == S_REG}

@(private)
Stat_Result :: enum u8 {
	Found,
	Absent,
	Failed,
}

@(private)
cstr :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s)
}

@(private)
stat_at :: proc(dir: i32, name: string) -> (Meta, Stat_Result) {
	s: posix.stat_t
	if posix.fstatat(posix.FD(dir), cstr(name), &s, {.SYMLINK_NOFOLLOW}) == .OK {return meta_of(s), .Found}
	return {}, .Absent if c_errno()^ == ENOENT else .Failed
}

@(private)
fd_meta :: proc(fd: i32) -> (Meta, bool) {
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK {return {}, false}
	return meta_of(s), true
}

@(private)
close_fd :: proc(fd: i32) {
	if fd >= 0 {posix.close(posix.FD(fd))}
}

@(private)
open_dir_at :: proc(dir: i32, name: string) -> i32 {
	return i32(posix.openat(posix.FD(dir), cstr(name), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
}

// Open an absolute normalized directory without following any link.
@(private)
open_dir :: proc(path: string) -> (fd: i32, result: Stat_Result) {
	if len(path) == 0 || path[0] != '/' {return -1, .Failed}
	cur := i32(posix.open("/", {.DIRECTORY, .CLOEXEC}))
	if cur < 0 {return -1, .Failed}
	rest := path[1:]
	for len(rest) > 0 {
		slash := strings.index_byte(rest, '/')
		part := rest if slash < 0 else rest[:slash]
		rest = "" if slash < 0 else rest[slash + 1:]
		if part == "" {continue}
		next := open_dir_at(cur, part)
		missing := next < 0 && c_errno()^ == ENOENT
		close_fd(cur)
		if next < 0 {return -1, .Absent if missing else .Failed}
		cur = next
	}
	return cur, .Found
}

// Sorted entry names, without "." and "..".
@(private)
list_dir :: proc(fd: i32) -> ([]string, bool) {
	dup := open_dir_at(fd, ".")
	if dup < 0 {return nil, false}
	dir := posix.fdopendir(posix.FD(dup))
	if dir == nil {
		close_fd(dup)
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
		if len(names) >= 100_000 {return nil, false}
		if _, failed := append(&names, name); failed != nil {return nil, false}
	}
	if c_errno()^ != 0 {return nil, false}
	slice.sort(names[:])
	return names[:], true
}

// Read one regular file of at most limit bytes and require it unchanged.
@(private)
read_at :: proc(dir: i32, name: string, limit: u64) -> (data: []u8, meta: Meta, result: Stat_Result) {
	fd := i32(posix.openat(posix.FD(dir), cstr(name), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return nil, {}, .Absent if c_errno()^ == ENOENT else .Failed}
	defer close_fd(fd)
	m, ok := fd_meta(fd)
	if !ok || !is_reg(m) || m.size > limit {return nil, {}, .Failed}
	size := int(m.size)
	buf, alloc_error := make([]u8, size + 1)
	if alloc_error != nil {return nil, {}, .Failed}
	done := 0
	for done < len(buf) {
		want := len(buf) - done
		n := posix.read(posix.FD(fd), raw_data(buf[done:]), uint(want))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n < 0 {return nil, {}, .Failed}
		if n == 0 {break}
		done += int(n)
	}
	after, aok := fd_meta(fd)
	if done != size || !aok || after != m {return nil, {}, .Failed}
	closed := posix.close(posix.FD(fd)) == .OK
	fd = -1
	if !closed {return nil, {}, .Failed}
	return buf[:size], m, .Found
}

// Create one file exclusively, write it fully and flush it.
@(private)
create_file :: proc(dir: i32, name: string, data: string) -> (Meta, bool) {
	fd := i32(posix.openat(posix.FD(dir), cstr(name), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o644)))
	if fd < 0 {return {}, false}
	defer close_fd(fd)
	done := 0
	for done < len(data) {
		want := len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), uint(want))
		if n <= 0 {
			posix.unlinkat(posix.FD(dir), cstr(name), {})
			return {}, false
		}
		done += int(n)
	}
	m, ok := fd_meta(fd)
	if posix.fsync(posix.FD(fd)) != .OK || !ok {
		posix.unlinkat(posix.FD(dir), cstr(name), {})
		return {}, false
	}
	return m, true
}
