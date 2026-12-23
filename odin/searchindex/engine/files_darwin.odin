#+build darwin
package searchindex_engine

// Darwin file primitives. Every name is opened relative to a descriptor the
// caller or this package pinned, without following links, and every file must
// be a private regular file with one link owned by the caller.

import "core:c"
import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:sys/posix"

foreign import si_libc "system:c"

@(default_calling_convention = "c")
foreign si_libc {
	@(private, link_name = "__error")
	si_errno :: proc() -> ^i32 ---
	@(private, link_name = "flock")
	si_flock :: proc(fd: i32, op: i32) -> i32 ---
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
LOCK_SH :: 1
@(private)
LOCK_EX :: 2
@(private)
LOCK_NB :: 4
@(private)
LOCK_UN :: 8
@(private)
CHUNK :: 64 * 1024

@(private)
Meta :: struct {
	dev, ino, links, size: u64,
	uid, mode:             u32,
}

@(private)
fd_meta :: proc(fd: i32) -> (m: Meta, ok: bool) {
	for attempt in 0 ..= 16 {
		st: posix.stat_t
		if posix.fstat(posix.FD(fd), &st) == .OK {
			if st.st_size < 0 {return {}, false}
			return Meta{u64(u32(st.st_dev)), u64(st.st_ino), u64(st.st_nlink), u64(st.st_size), u32(st.st_uid), u32(transmute(posix._mode_t)st.st_mode)}, true
		}
		if si_errno()^ != EINTR || attempt == 16 {return {}, false}
	}
	return {}, false
}

@(private)
named_meta :: proc(dir: i32, name: cstring) -> (m: Meta, found: bool, ok: bool) {
	for attempt in 0 ..= 16 {
		st: posix.stat_t
		if posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) == .OK {
			if st.st_size < 0 {return {}, true, false}
			return Meta{u64(u32(st.st_dev)), u64(st.st_ino), u64(st.st_nlink), u64(st.st_size), u32(st.st_uid), u32(transmute(posix._mode_t)st.st_mode)}, true, true
		}
		err := si_errno()^
		if err == ENOENT {return {}, false, true}
		if err != EINTR || attempt == 16 {return {}, false, false}
	}
	return {}, false, false
}

@(private)
dir_private :: proc(m: Meta) -> bool {
	return m.mode == 0o040700 && m.uid == u32(posix.geteuid())
}

@(private)
file_private :: proc(m: Meta) -> bool {
	return m.mode == 0o100600 && m.links == 1 && m.uid == u32(posix.geteuid())
}

// The directory the caller handed over must itself be private.
dir_checked :: proc(d: Dir) -> Failure {
	m, ok := fd_meta(d.fd)
	if d.fd < 0 || !ok || !dir_private(m) || len(d.path) == 0 {return .Inaccessible}
	return .None
}

@(private)
Name :: struct {
	buf: [96]u8,
}

@(private)
cname :: proc(n: ^Name, s: string) -> cstring {
	k := copy(n.buf[:len(n.buf) - 1], s)
	n.buf[k] = 0
	return cstring(&n.buf[0])
}

@(private)
gen_cname :: proc(n: ^Name, id: u64) -> cstring {
	s := fmt.bprintf(n.buf[:len(n.buf) - 1], "gen-%d", id)
	n.buf[len(s)] = 0
	return cstring(&n.buf[0])
}

@(private)
FILE_TYPE_MASK :: 0o170000
@(private)
REGULAR_FILE :: 0o100000
@(private)
PRIVATE_FILE_PERMISSIONS :: 0o600

// Hako creates its database files with the caller's umask, so a file this
// package just had created inside its own fresh generation is narrowed to owner
// access before anything validates it. Only an owned single-link regular file
// reached without following links is changed. Published or copied files never
// pass through here: open_private still refuses any other mode.
@(private)
tighten_private :: proc(gen_fd: i32, name: string) -> Failure {
	n: Name
	path := cname(&n, name)
	nm, found, ok := named_meta(gen_fd, path)
	if !ok || !found {return .Inaccessible}
	fd := i32(posix.openat(posix.FD(gen_fd), path, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return .Inaccessible}
	defer posix.close(posix.FD(fd))
	om, mok := fd_meta(fd)
	if !mok || om.mode & FILE_TYPE_MASK != REGULAR_FILE || om.links != 1 || om.uid != u32(posix.geteuid()) || om.ino != nm.ino || om.dev != nm.dev {
		return .Inaccessible
	}
	if posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(PRIVATE_FILE_PERMISSIONS)) != .OK {return .Inaccessible}
	return .None
}

@(private)
read_exact :: proc(fd: i32, dst: []u8) -> bool {
	done, interrupted := 0, 0
	for done < len(dst) {
		remaining: int = len(dst) - done
		n := posix.read(posix.FD(fd), raw_data(dst[done:]), c.size_t(uint(remaining)))
		if n < 0 {
			if si_errno()^ != EINTR || interrupted >= 16 {return false}
			interrupted += 1
			continue
		}
		if n == 0 {return false}
		done += int(n)
		interrupted = 0
	}
	return true
}

@(private)
write_exact :: proc(fd: i32, data: []u8) -> bool {
	done, interrupted := 0, 0
	for done < len(data) {
		remaining: int = len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), c.size_t(uint(remaining)))
		if n < 0 {
			if si_errno()^ != EINTR || interrupted >= 16 {return false}
			interrupted += 1
			continue
		}
		if n == 0 || int(n) > remaining {return false}
		done += int(n)
		interrupted = 0
	}
	return true
}

@(private)
flush :: proc(fd: i32) -> bool {
	return posix.fsync(posix.FD(fd)) == .OK
}

digest :: proc(data: []u8) -> (out: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, out[:])
	return
}

// Exact fingerprint of one prepared row. Lengths prefix both fields.
fingerprint :: proc(title, body: string) -> (out: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	n: [16]u8
	for i in 0 ..< 8 {
		n[i] = u8(u64(len(title)) >> (8 * u64(i)))
		n[8 + i] = u8(u64(len(body)) >> (8 * u64(i)))
	}
	sha2.update(&ctx, n[:])
	sha2.update(&ctx, transmute([]u8)title)
	sha2.update(&ctx, transmute([]u8)body)
	sha2.final(&ctx, out[:])
	return
}

// Open a private regular file relative to dir. Missing is reported apart.
@(private)
open_private :: proc(dir: i32, name: cstring) -> (fd: i32, m: Meta, f: Failure) {
	nm, found, ok := named_meta(dir, name)
	if !ok {return -1, {}, .Inaccessible}
	if !found {return -1, {}, .Missing}
	fd = i32(posix.openat(posix.FD(dir), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return -1, {}, .Inaccessible}
	om, mok := fd_meta(fd)
	if !mok || !file_private(om) || om.ino != nm.ino || om.dev != nm.dev {
		posix.close(posix.FD(fd))
		return -1, {}, .Inaccessible
	}
	return fd, om, .None
}

@(private)
read_small :: proc(dir: i32, name: string, max_bytes: int, allocator: mem.Allocator) -> (data: []u8, f: Failure) {
	n: Name
	fd, m, of := open_private(dir, cname(&n, name))
	if of != .None {return nil, of}
	defer posix.close(posix.FD(fd))
	if m.size > u64(max_bytes) {return nil, .Too_Large}
	if m.size == 0 {return nil, .Corrupt}
	buf, err := make([]u8, int(m.size), allocator)
	if err != .None {return nil, .Allocation}
	if !read_exact(fd, buf) {
		delete(buf, allocator)
		return nil, .Corrupt
	}
	return buf, .None
}

// Streamed length and digest of a whole file.
@(private)
hash_named :: proc(dir: i32, name: string) -> (sum: [32]u8, length: u64, f: Failure) {
	n: Name
	fd, m, of := open_private(dir, cname(&n, name))
	if of != .None {return {}, 0, of}
	defer posix.close(posix.FD(fd))
	if m.size > MAX_FILE_BYTES {return {}, 0, .Too_Large}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	chunk: [CHUNK]u8
	total: u64
	for total < m.size {
		want := min(u64(CHUNK), m.size - total)
		if !read_exact(fd, chunk[:want]) {return {}, 0, .Corrupt}
		sha2.update(&ctx, chunk[:want])
		total += want
	}
	sha2.final(&ctx, sum[:])
	return sum, total, .None
}

@(private)
create_file :: proc(dir: i32, name: string, data: []u8) -> Failure {
	n: Name
	fd := i32(posix.openat(posix.FD(dir), cname(&n, name), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return .Inaccessible}
	defer posix.close(posix.FD(fd))
	if !write_exact(fd, data) || !flush(fd) {return .Engine}
	return .None
}

// Independent copy of a closed base file, never a link.
@(private)
copy_file :: proc(src_dir, dst_dir: i32, name: string) -> Failure {
	n: Name
	sfd, m, of := open_private(src_dir, cname(&n, name))
	if of != .None {return of}
	defer posix.close(posix.FD(sfd))
	if m.size > MAX_FILE_BYTES {return .Too_Large}
	dfd := i32(posix.openat(posix.FD(dst_dir), cname(&n, name), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	if dfd < 0 {return .Inaccessible}
	defer posix.close(posix.FD(dfd))
	chunk: [CHUNK]u8
	total: u64
	for total < m.size {
		want := min(u64(CHUNK), m.size - total)
		if !read_exact(sfd, chunk[:want]) || !write_exact(dfd, chunk[:want]) {return .Engine}
		total += want
	}
	if !flush(dfd) {return .Engine}
	return .None
}

@(private)
unlink_file :: proc(dir: i32, name: string) {
	n: Name
	posix.unlinkat(posix.FD(dir), cname(&n, name), {})
}

@(private)
open_gen :: proc(dir: Dir, id: u64) -> (fd: i32, f: Failure) {
	n: Name
	fd = i32(posix.openat(posix.FD(dir.fd), gen_cname(&n, id), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if fd < 0 {
		if si_errno()^ == ENOENT {return -1, .Missing}
		return -1, .Inaccessible
	}
	m, ok := fd_meta(fd)
	if !ok || !dir_private(m) {
		posix.close(posix.FD(fd))
		return -1, .Inaccessible
	}
	return fd, .None
}

@(private)
GEN_FILES := [?]string{"manifest", "literal.db", "word.db", "literal.db-journal", "word.db-journal"}

// Remove one generation directory and the files this package puts in it.
@(private)
remove_gen :: proc(dir: Dir, id: u64, gen_fd: i32) {
	for name in GEN_FILES {unlink_file(gen_fd, name)}
	n: Name
	posix.unlinkat(posix.FD(dir.fd), gen_cname(&n, id), {.REMOVEDIR})
}

@(private)
db_path :: proc(dir: Dir, id: u64, mode: Mode, allocator: mem.Allocator) -> string {
	return fmt.aprintf("%s/gen-%d/%s", dir.path, id, mode == .Literal ? "literal.db" : "word.db", allocator = allocator)
}

@(private)
db_name :: proc "contextless" (mode: Mode) -> string {
	return mode == .Literal ? "literal.db" : "word.db"
}
