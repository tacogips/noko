#+build darwin
package mediacustody

import px "core:sys/posix"
import "core:crypto/sha2"
import "core:mem"

Status :: enum u8 {Refused, Ok, Missing, Io, Changed, Memory}

foreign import custody_libc "system:c"

@(default_calling_convention = "c")
foreign custody_libc {
	@(private, link_name = "__error")
	custody_errno :: proc() -> ^i32 ---
	@(private, link_name = "acl_get_fd_np")
	extended_acl :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	free_acl :: proc(acl: rawptr) -> i32 ---
}

@(private)
private_acl :: proc(fd: px.FD) -> bool {
	for _ in 0 ..< 16 {
		acl := extended_acl(i32(fd), 0x100) // ACL_TYPE_EXTENDED
		if acl != nil {
			_ = free_acl(acl)
			return false
		}
		error := px.errno()
		if error == .ENOENT {return true}
		if error != .EINTR {return false}
	}
	return false
}

@(private)
file_name :: proc(index: int, buffer: ^[4]u8) -> cstring {
	assert(index >= 0 && index < MAX_INPUTS)
	buffer^ = {u8('0' + index / 100), u8('0' + index / 10 % 10), u8('0' + index % 10), 0}
	return cstring(&buffer[0])
}

@(private)
leaf_name :: proc(leaf: string, buffer: ^[256]u8) -> cstring {
	if !valid_leaf(leaf) {return nil}
	copy(buffer[:], leaf)
	buffer[len(leaf)] = 0
	return cstring(&buffer[0])
}

@(private)
close :: proc(fd: px.FD, status: Status) -> Status {
	if fd >= 0 && px.close(fd) != .OK {return .Io}
	return status
}

@(private)
private_directory :: proc(fd: px.FD, device: u64 = 0) -> (px.stat_t, bool) {
	info: px.stat_t
	ok := fd >= 0 && px.fstat(fd, &info) == .OK && info.st_ino != 0 &&
	      info.st_uid == px.geteuid() && (device == 0 || media_device(info.st_dev) == device) &&
	      transmute(u16)info.st_mode == 0o040700 && private_acl(fd)
	return info, ok
}

@(private)
directory_named :: proc(parent: px.FD, name: cstring, held: px.stat_t) -> bool {
	actual: px.stat_t
	return px.fstatat(parent, name, &actual, {.SYMLINK_NOFOLLOW}) == .OK &&
	       actual.st_dev == held.st_dev && actual.st_ino == held.st_ino &&
	       actual.st_mode == held.st_mode && actual.st_uid == held.st_uid
}

@(private)
file_snapshot :: proc(parent: px.FD, name: cstring, fd: px.FD, device: u64) -> (px.stat_t, bool) {
	held, actual: px.stat_t
	ok := px.fstat(fd, &held) == .OK &&
	      px.fstatat(parent, name, &actual, {.SYMLINK_NOFOLLOW}) == .OK &&
	      media_device(held.st_dev) == device && held.st_ino != 0 && held.st_uid == px.geteuid() &&
	      transmute(u16)held.st_mode == 0o100600 && private_acl(fd) &&
	      held.st_nlink == 1 && held.st_size >= 0 && same_file(held, actual)
	return held, ok
}

@(private)
same_file :: proc(a, b: px.stat_t) -> bool {
	return a.st_dev == b.st_dev && a.st_ino == b.st_ino &&
	       a.st_uid == b.st_uid && a.st_mode == b.st_mode && a.st_nlink == b.st_nlink &&
	       a.st_size == b.st_size && a.st_ctim == b.st_ctim && a.st_mtim == b.st_mtim
}

@(private)
read_some :: proc(fd: px.FD, buffer: []u8) -> (int, bool) {
	for _ in 0..<16 {
		n := px.read(fd, raw_data(buffer), len(buffer))
		if n >= 0 {return int(n), n <= len(buffer)}
		if px.errno() != .EINTR {break}
	}
	return 0, false
}

@(private)
write_all :: proc(fd: px.FD, bytes: []u8) -> bool {
	rest := bytes
	stalls := 0
	for len(rest) > 0 {
		n := px.write(fd, raw_data(rest), len(rest))
		if n > 0 && n <= len(rest) {
			rest = rest[n:]
			stalls = 0
		} else {
			if n != -1 || px.errno() != .EINTR || stalls == 15 {return false}
			stalls += 1
		}
	}
	return true
}

@(private)
sync_file :: proc(fd: px.FD) -> bool {
	for _ in 0..<16 {
		if px.fsync(fd) == .OK {return true}
		if px.errno() != .EINTR {return false}
	}
	return false
}

@(private)
transfer :: proc(parent: px.FD, name: cstring, device: u64, input: Input, dst: px.FD = -1, snapshot: []u8 = nil) -> Status {
	fd := px.openat(parent, name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return .Missing if px.errno() == .ENOENT else .Refused}
	before, ok := file_snapshot(parent, name, fd, device)
	if !ok || before.st_size != px.off_t(input.size) || snapshot != nil && len(snapshot) != int(input.size) {
		return close(fd, .Changed)
	}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	buffer: [32768]u8
	defer mem.zero_explicit(&buffer, size_of(buffer))
	at := 0
	for at < int(input.size) {
		want := min(len(buffer), int(input.size) - at)
		n, read := read_some(fd, buffer[:want])
		if !read || n == 0 {return close(fd, .Io)}
		part := buffer[:n]
		sha2.update(&ctx, part)
		if dst >= 0 && !write_all(dst, part) {return close(fd, .Io)}
		if snapshot != nil {copy(snapshot[at:], part)}
		at += n
	}
	extra, eof := read_some(fd, buffer[:1])
	after, bound := file_snapshot(parent, name, fd, device)
	actual: [32]u8
	sha2.final(&ctx, actual[:])
	if !eof {return close(fd, .Io)}
	if extra != 0 || !bound || !same_file(before, after) || actual != input.digest {return close(fd, .Changed)}
	return close(fd, .Ok)
}

// Checks every input before mutation. Stage repeats the checks over the bytes
// it consumes. dir must already be a securely opened operator input directory.
preflight :: proc(dir: px.FD, leaves: []Input_Leaf) -> Status {
	if len(leaves) > MAX_INPUTS {return .Refused}
	rows: [MAX_INPUTS]Input
	for row, i in leaves {
		if !valid_leaf(row.leaf) {return .Refused}
		rows[i] = row.input
	}
	if !valid_inputs(rows[:len(leaves)]) {return .Refused}
	if len(leaves) == 0 {return .Ok}
	info, valid := private_directory(dir)
	if !valid {return .Refused}
	for row in leaves {
		buffer: [256]u8
		status := transfer(dir, leaf_name(row.leaf, &buffer), media_device(info.st_dev), row.input)
		if status != .Ok {return status}
	}
	return .Ok
}

@(private)
media_device :: proc "contextless" (device: px.dev_t) -> u64 {
	return u64(u32(device))
}
