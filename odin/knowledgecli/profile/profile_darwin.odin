#+build darwin
// Package profile is the one host adapter of the ordinary knowledge commands.
// It reads HOME and opens the private owner root below it one component at a
// time without following links. It creates only missing private directories,
// refuses anything it does not recognise and grants no authority.
package profile

import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"

foreign import profile_libc "system:c"

@(private)
Native_Dirent :: struct {
	ino:     u64,
	seekoff: u64,
	reclen:  u16,
	namlen:  u16,
	kind:    u8,
	name:    [1024]u8,
}

@(default_calling_convention = "c")
foreign profile_libc {
	@(private, link_name = "__error")
	profile_errno :: proc() -> ^c.int ---
	@(private, link_name = "fdopendir")
	profile_fdopendir :: proc(fd: c.int) -> rawptr ---
	@(private, link_name = "readdir")
	profile_readdir :: proc(dir: rawptr) -> ^Native_Dirent ---
	@(private, link_name = "closedir")
	profile_closedir :: proc(dir: rawptr) -> c.int ---
}

@(private)
EEXIST :: 17
@(private)
MAX_HOME :: 512
@(private)
MODE_PRIVATE_DIR :: u32(0o040700)
@(private)
MODE_TYPE :: u32(0o170000)
@(private)
MODE_DIR :: u32(0o040000)
@(private)
MODE_OTHERS_WRITE :: u32(0o022)

// The directories above the owner root may be shared by other commands.
@(private)
PARENTS := [2]string{".noko", "nokoapp"}
ROOT_NAME :: "knowledge"
STORE_NAME :: "store"
INDEX_NAME :: "index"

Failure :: enum u8 {
	None,
	No_Home,
	Unsafe,
	Incompatible,
	IO,
	Memory,
}

// Owned descriptors and strings, released with close.
Roots :: struct {
	allocator:  mem.Allocator,
	store_fd:   i32,
	index_fd:   i32,
	index_path: string,
	identity:   string, // directory identities, binds an index to its store
}

close :: proc(r: ^Roots) {
	if r.store_fd >= 0 {posix.close(posix.FD(r.store_fd))}
	if r.index_fd >= 0 {posix.close(posix.FD(r.index_fd))}
	if len(r.index_path) > 0 {delete(r.index_path, r.allocator)}
	if len(r.identity) > 0 {delete(r.identity, r.allocator)}
	r^ = Roots{store_fd = -1, index_fd = -1}
}

@(private)
Dir_Meta :: struct {
	device, inode: u64,
	uid, mode:     u32,
}

@(private)
dir_meta :: proc(fd: i32) -> (m: Dir_Meta, ok: bool) {
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK {return {}, false}
	return Dir_Meta{u64(u32(st.st_dev)), u64(st.st_ino), u32(st.st_uid), u32(transmute(posix._mode_t)st.st_mode)}, true
}

@(private)
owned_dir :: proc(m: Dir_Meta) -> bool {
	return m.mode & MODE_TYPE == MODE_DIR && m.uid == u32(posix.geteuid())
}

@(private)
open_child :: proc(dir: i32, name: string) -> i32 {
	buf: [256]u8
	if len(name) >= len(buf) {return -1}
	copy(buf[:], name)
	return i32(posix.openat(posix.FD(dir), cstring(raw_data(buf[:])), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
}

@(private)
make_child :: proc(dir: i32, name: string) -> bool {
	buf: [256]u8
	if len(name) >= len(buf) {return false}
	copy(buf[:], name)
	if posix.mkdirat(posix.FD(dir), cstring(raw_data(buf[:])), transmute(posix.mode_t)u16(0o700)) == .OK {return true}
	return profile_errno()^ == EEXIST
}

// Walk an absolute HOME without following any link.
@(private)
open_home :: proc(home: string) -> (fd: i32, why: Failure) {
	if len(home) < 2 || len(home) > MAX_HOME || home[0] != '/' {return -1, .No_Home}
	dir := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if dir < 0 {return -1, .IO}
	rest := strings.trim_right(home[1:], "/")
	for len(rest) > 0 {
		at := strings.index_byte(rest, '/')
		name := rest if at < 0 else rest[:at]
		rest = "" if at < 0 else rest[at + 1:]
		if len(name) == 0 || name == "." || name == ".." {
			posix.close(posix.FD(dir))
			return -1, .Unsafe
		}
		next := open_child(dir, name)
		posix.close(posix.FD(dir))
		if next < 0 {return -1, .Unsafe}
		dir = next
	}
	if m, ok := dir_meta(dir); !ok || !owned_dir(m) {
		posix.close(posix.FD(dir))
		return -1, .Unsafe
	}
	return dir, .None
}

// Create when missing, then require a private directory of this user.
@(private)
private_child :: proc(dir: i32, name: string) -> (fd: i32, m: Dir_Meta, why: Failure) {
	if !make_child(dir, name) {return -1, {}, .IO}
	fd = open_child(dir, name)
	if fd < 0 {return -1, {}, .Unsafe}
	meta, ok := dir_meta(fd)
	if !ok || !owned_dir(meta) || meta.mode != MODE_PRIVATE_DIR {
		posix.close(posix.FD(fd))
		return -1, {}, .Unsafe
	}
	return fd, meta, .None
}

// The owner root holds only the two children of this layout. Anything else, a
// database of an earlier implementation included, is left untouched.
@(private)
layout_known :: proc(root: i32) -> Failure {
	fd := open_child(root, ".")
	if fd < 0 {return .IO}
	handle := profile_fdopendir(c.int(fd))
	if handle == nil {
		posix.close(posix.FD(fd))
		return .IO
	}
	defer profile_closedir(handle)
	for {
		profile_errno()^ = 0
		e := profile_readdir(handle)
		if e == nil {return .IO if profile_errno()^ != 0 else .None}
		n := int(e.namlen)
		if n > len(e.name) {return .IO}
		name := string(e.name[:n])
		if name != "." && name != ".." && name != STORE_NAME && name != INDEX_NAME {return .Incompatible}
	}
}

open_roots :: proc(allocator := context.allocator) -> (out: Roots, why: Failure) {
	out = Roots{allocator = allocator, store_fd = -1, index_fd = -1}
	value := posix.getenv("HOME")
	if value == nil {return out, .No_Home}
	home := string(value)
	dir := open_home(home) or_return
	defer posix.close(posix.FD(dir))
	at := i32(posix.openat(posix.FD(dir), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if at < 0 {return out, .IO}
	defer posix.close(posix.FD(at))
	current := at
	held := [2]i32{-1, -1}
	defer for fd in held {
		if fd >= 0 {posix.close(posix.FD(fd))}
	}
	for name, i in PARENTS {
		if !make_child(current, name) {return out, .IO}
		held[i] = open_child(current, name)
		if held[i] < 0 {return out, .Unsafe}
		m, ok := dir_meta(held[i])
		if !ok || !owned_dir(m) || m.mode & MODE_OTHERS_WRITE != 0 {return out, .Unsafe}
		current = held[i]
	}
	root, _, rf := private_child(current, ROOT_NAME)
	if rf != .None {return out, rf}
	defer posix.close(posix.FD(root))
	layout_known(root) or_return
	store_fd, sm, sf := private_child(root, STORE_NAME)
	if sf != .None {return out, sf}
	out.store_fd = store_fd
	index_fd, im, xf := private_child(root, INDEX_NAME)
	if xf != .None {
		close(&out)
		return out, xf
	}
	out.index_fd = index_fd
	out.index_path = fmt.aprintf("%s/%s/%s/%s/%s", strings.trim_right(home, "/"), PARENTS[0], PARENTS[1], ROOT_NAME, INDEX_NAME, allocator = allocator)
	out.identity = fmt.aprintf("noko-knowledge-cli 1 store=%d:%d index=%d:%d", sm.device, sm.inode, im.device, im.inode, allocator = allocator)
	if len(out.index_path) == 0 || len(out.identity) == 0 {
		close(&out)
		return out, .Memory
	}
	return out, .None
}

// An existing note store, admitted without opening or updating the search index.
open_notes_read :: proc(home: string) -> (fd: i32, absent, ok: bool) {
	current, why := open_home(home)
	if why != .None {return -1, false, false}
	names := [4]string{PARENTS[0], PARENTS[1], ROOT_NAME, STORE_NAME}
	for name, i in names {
		next := open_child(current, name)
		missing := next < 0 && posix.errno() == .ENOENT
		if posix.close(posix.FD(current)) != .OK {
			if next >= 0 {_ = posix.close(posix.FD(next))}
			return -1, false, false
		}
		if next < 0 {return -1, missing, missing}
		current = next
		meta, valid := dir_meta(current)
		if !valid || !owned_dir(meta) || (meta.mode & MODE_OTHERS_WRITE != 0) ||
		   (i >= 2 && meta.mode != MODE_PRIVATE_DIR) || (i == 2 && layout_known(current) != .None) {
			_ = posix.close(posix.FD(current))
			return -1, false, false
		}
	}
	return current, false, true
}
