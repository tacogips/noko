#+build darwin
package mediatool

import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import px "core:sys/posix"
import "core:time"

foreign import apple_libc "system:c"

@(default_calling_convention = "c")
foreign apple_libc {
	@(private, link_name = "acl_get_fd_np")
	apple_acl_get :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	apple_acl_free :: proc(acl: rawptr) -> i32 ---
	@(private, link_name = "acl_get_entry")
	apple_acl_entry :: proc(acl: rawptr, index: i32, entry: ^rawptr) -> i32 ---
	@(private, link_name = "acl_get_tag_type")
	apple_acl_tag :: proc(entry: rawptr, tag: ^u32) -> i32 ---
	@(private, link_name = "acl_get_permset_mask_np")
	apple_acl_permissions :: proc(entry: rawptr, permissions: ^u64) -> i32 ---
}

when #config(NOKO_APPLE_LOCAL_FIXTURES, false) {
	@(default_calling_convention = "c")
	foreign apple_libc {
		@(private, link_name = "getenv")
		apple_fixture_env :: proc(name: cstring) -> cstring ---
	}
}

@(private)
Apple_File :: enum u8 {CLI, Helper, Kernel, Init, Root}

@(private)
APPLE_FILE_LIMIT :: [Apple_File]u64{
	.CLI = 256 << 20, .Helper = 256 << 20, .Kernel = 512 << 20, .Init = 1 << 30, .Root = 8 << 30,
}

@(private)
Apple_Stat :: struct {
	identity: File_Identity,
	links, generation, flags: u32,
}

@(private)
Apple_File_Stamp :: struct {
	stat: Apple_Stat,
	ancestry: [32]u8,
}

@(private)
Apple_Budget :: struct {
	deadline: time.Tick,
	alive: proc(rawptr) -> bool,
	ctx: rawptr,
}

@(private)
apple_live :: proc(b: Apple_Budget) -> bool {
	return time.tick_diff(time.tick_now(), b.deadline) > 0 && (b.alive == nil || b.alive(b.ctx))
}

@(private)
apple_no_acl :: proc(fd: px.FD, allow_read_only := false) -> bool {
	for _ in 0 ..< 16 {
		acl := apple_acl_get(i32(fd), 0x100)
		if acl != nil {
			safe := allow_read_only && apple_read_only_acl(acl)
			freed := apple_acl_free(acl) == 0
			return safe && freed
		}
		err := px.errno()
		if err == .ENOENT {return true}
		if err != .EINTR {return false}
	}
	return false
}

@(private)
apple_read_only_acl :: proc(acl: rawptr) -> bool {
	index: i32 = 0 // ACL_FIRST_ENTRY
	for _ in 0 ..< 128 {
		entry: rawptr
		if apple_acl_entry(acl, index, &entry) != 0 {
			return index == -1 && px.errno() == .EINVAL
		}
		tag: u32
		if entry == nil || apple_acl_tag(entry, &tag) != 0 {return false}
		if tag != 2 { // ACL_EXTENDED_DENY never grants an operation.
			permissions: u64
			read_only :: (1 << 1) | (1 << 3) | (1 << 7) | (1 << 9) | (1 << 11) | (1 << 20)
			if tag != 1 || apple_acl_permissions(entry, &permissions) != 0 || permissions & ~u64(read_only) != 0 {
				return false
			}
		}
		index = -1 // ACL_NEXT_ENTRY
	}
	return false
}

@(private)
apple_stat :: proc(fd: px.FD) -> (Apple_Stat, bool) {
	st: px.stat_t
	for _ in 0 ..< 16 {
		if px.fstat(fd, &st) == .OK {
			if st.st_dev == 0 || st.st_ino == 0 || st.st_size < 0 {return {}, false}
			return {{
				device = u64(u32(st.st_dev)), inode = u64(st.st_ino), size = u64(st.st_size),
				uid = u32(st.st_uid), gid = u32(st.st_gid), mode = u32(transmute(u16)st.st_mode),
				mtime_seconds = i64(st.st_mtim.tv_sec), mtime_nanos = i64(st.st_mtim.tv_nsec),
				change_seconds = i64(st.st_ctim.tv_sec), change_nanos = i64(st.st_ctim.tv_nsec),
			}, u32(st.st_nlink), st.st_gen, st.st_flags}, true
		}
		if px.errno() != .EINTR {return {}, false}
	}
	return {}, false
}

@(private)
apple_exact_path :: proc(fd: px.FD, path: string) -> bool {
	out: [1024]u8
	if len(path) >= len(out) {return false}
	if px.fcntl(fd, transmute(px.FCNTL_Cmd)i32(50), &out) != 0 {return false} // F_GETPATH
	return out[len(path)] == 0 && string(out[:len(path)]) == path
}

@(private)
apple_hash_number :: proc(h: ^sha2.Context_256, n: u64) {
	bytes: [8]u8
	for &byte, i in bytes {byte = u8(n >> (8 * uint(i)))}
	sha2.update(h, bytes[:])
}

@(private)
apple_hash_string :: proc(h: ^sha2.Context_256, s: string) {
	apple_hash_number(h, u64(len(s)))
	sha2.update(h, transmute([]u8)s)
}

@(private)
apple_hash_stat :: proc(h: ^sha2.Context_256, stamp: Apple_Stat) {
	id := stamp.identity
	for n in ([13]u64{
		id.device, id.inode, id.size, u64(id.uid), u64(id.gid), u64(id.mode),
		u64(id.mtime_seconds), u64(id.mtime_nanos), u64(id.change_seconds), u64(id.change_nanos),
		u64(stamp.links), u64(stamp.generation), u64(stamp.flags),
	}) {apple_hash_number(h, n)}
}

// Only the isolated process build can supply synthetic ownership/signature
// observations. The descriptor opens, hashes and subprocess pump still run.
@(private)
apple_fixture_prefix :: proc(path: string) -> bool {
	when #config(NOKO_APPLE_LOCAL_FIXTURES, false) {
		home := string(apple_fixture_env("HOME"))
		if len(home) == 0 || !strings.has_prefix(path, home) {return false}
		return strings.has_prefix(path[len(home):], "/apple-prefix/")
	}
	return false
}

// Returns an owned read-only descriptor. The path and any projection of its
// ancestors borrow the caller's storage. Every directory is opened from its parent.
@(private)
apple_open_trusted :: proc(path: string, kind: Apple_File, admin: bool, budget: Apple_Budget,
                           ancestors: []Ancestor = nil) -> (px.FD, Apple_File_Stamp, bool) {
	if !apple_live(budget) || len(path) < 2 || len(path) >= 1024 || path[0] != '/' ||
	   strings.contains(path, "\x00") {return -1, {}, false}
	cur := px.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if cur < 0 {return -1, {}, false}
	defer if cur >= 0 {_ = px.close(cur)}
	start, index := 1, 0
	synthetic := apple_fixture_prefix(path)
	hash: sha2.Context_256
	sha2.init_256(&hash)
	for time.tick_diff(time.tick_now(), budget.deadline) > 0 {
		dir_path := path[:max(1, start - 1)]
		stamp, found := apple_stat(cur)
		if synthetic && stamp.identity.uid == u32(px.geteuid()) {stamp.identity.uid = 0}
		id := stamp.identity
		if !found || !apple_no_acl(cur, true) || !apple_exact_path(cur, dir_path) ||
		   !trusted_mode(id.uid, id.gid, id.mode, 0o040000, admin) {return -1, {}, false}
		apple_hash_string(&hash, dir_path)
		// Directory ownership and type are relevant. Directory size, link
		// count and timestamps also change when unrelated siblings appear.
		apple_hash_number(&hash, id.device)
		apple_hash_number(&hash, id.inode)
		apple_hash_number(&hash, u64(id.uid))
		apple_hash_number(&hash, u64(id.gid))
		apple_hash_number(&hash, u64(id.mode))
		apple_hash_number(&hash, u64(stamp.generation))
		apple_hash_number(&hash, u64(stamp.flags))
		if ancestors != nil {
			if index >= len(ancestors) {return -1, {}, false}
			ancestors[index] = {dir_path, id.uid, id.gid, id.mode}
			index += 1
		}
		end := start
		for end < len(path) && path[end] != '/' {end += 1}
		part := path[start:end]
		if len(part) == 0 || len(part) > 255 || part == "." || part == ".." {return -1, {}, false}
		leaf := end == len(path)
		name: [256]u8
		copy(name[:], part)
		flags := px.O_Flags{.CLOEXEC, .NOFOLLOW, .NONBLOCK, .NOCTTY}
		if !leaf {flags += {.DIRECTORY}}
		next := px.openat(cur, cstring(&name[0]), flags)
		if next < 0 {return -1, {}, false}
		closed := px.close(cur) == .OK
		cur = next
		if !closed {return -1, {}, false}
		if !leaf {
			start = end + 1
			continue
		}
		if index != len(ancestors) {return -1, {}, false}
		final, present := apple_stat(cur)
		file := final.identity
		if synthetic && file.uid == u32(px.geteuid()) {
			file.uid = 0
		}
		limits := APPLE_FILE_LIMIT
		if !present || final.links != 1 || file.size == 0 || file.size > limits[kind] ||
		   !trusted_mode(file.uid, file.gid, file.mode, 0o100000, admin) ||
		   (kind == .CLI || kind == .Helper) && file.mode & 0o100 == 0 ||
		   !apple_exact_path(cur, path) || !apple_no_acl(cur, true) {return -1, {}, false}
		result := Apple_File_Stamp{stat = final}
		sha2.final(&hash, result.ancestry[:])
		fd := cur
		cur = -1
		return fd, result, true
	}
	return -1, {}, false
}

@(private)
apple_read_bytes :: proc(fd: px.FD, bytes: []u8, budget: Apple_Budget) -> (int, bool) {
	for apple_live(budget) {
		n := px.read(fd, raw_data(bytes), len(bytes))
		if n >= 0 {return int(n), n <= len(bytes)}
		if px.errno() != .EINTR {break}
	}
	return 0, false
}

@(private)
apple_write_bytes :: proc(fd: px.FD, bytes: []u8, budget: Apple_Budget) -> bool {
	tail := bytes
	for len(tail) != 0 && apple_live(budget) {
		chunk := min(len(tail), 65536)
		n := px.write(fd, raw_data(tail), uint(chunk))
		if n > 0 && n <= chunk {tail = tail[n:]; continue}
		if n != -1 || px.errno() != .EINTR {return false}
	}
	return len(tail) == 0
}

// Reads exactly the held length and rechecks the descriptor. The caller must
// independently reopen the name and compare the corresponding file stamp.
@(private)
apple_measure_file :: proc(fd: px.FD, before: Apple_Stat, expected: [32]u8,
                           budget: Apple_Budget, copy_to: px.FD = -1) -> bool {
	if expected == {} {return false}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	bytes: [65536]u8
	defer mem.zero_explicit(&bytes, size_of(bytes))
	remaining := before.identity.size
	for remaining > 0 {
		want := min(remaining, u64(len(bytes)))
		n, read := apple_read_bytes(fd, bytes[:int(want)], budget)
		if !read || n == 0 {return false}
		sha2.update(&ctx, bytes[:n])
		if copy_to >= 0 && !apple_write_bytes(copy_to, bytes[:n], budget) {return false}
		remaining -= u64(n)
	}
	n, eof := apple_read_bytes(fd, bytes[:1], budget)
	if !eof || n != 0 {return false}
	after, read := apple_stat(fd)
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	return read && after == before && digest == expected && apple_live(budget)
}
