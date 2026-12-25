#+build darwin
// A download goes to a private part file beside the target and is renamed into
// place only when complete. An existing target is replaced only on request.
package connector_transport

import "core:crypto"
import "core:sys/posix"

foreign import partlib "system:c"

@(default_calling_convention = "c")
foreign partlib {
	@(private, link_name = "renameatx_np")
	part_renameatx :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
}

@(private)
RENAME_EXCL :: 4
@(private)
PART_NAME_MAX :: 255

@(private)
Part :: struct {
	dir, fd:  i32,
	leaf:     [PART_NAME_MAX + 1]u8,
	name:     [PART_NAME_MAX + 1]u8,
	present:  bool,
	replace:  bool, // an existing regular file may be renamed over
}

@(private)
part_create :: proc(p: ^Part, path: string, replace := false) -> bool {
	p^ = {dir = -1, fd = -1, replace = replace}
	slash := -1
	for i in 0 ..< len(path) {
		if path[i] == 0 {return false}
		if path[i] == '/' {slash = i}
	}
	leaf := path[slash + 1:]
	// ".<leaf>.<16 hex>.part" must fit one name.
	if len(leaf) == 0 || len(leaf) > PART_NAME_MAX - 23 || leaf == "." || leaf == ".." {return false}
	parent := slash < 0 ? "." : slash == 0 ? "/" : path[:slash]
	parent_z: [1024]u8
	if len(parent) >= len(parent_z) {return false}
	copy(parent_z[:], parent)
	p.dir = i32(posix.open(cstring(&parent_z[0]), {.DIRECTORY, .CLOEXEC}))
	if p.dir < 0 {return false}
	copy(p.leaf[:], leaf)
	s: posix.stat_t
	usable: bool
	if posix.fstatat(posix.FD(p.dir), cstring(&p.leaf[0]), &s, {.SYMLINK_NOFOLLOW}) == .OK {
		usable = replace && posix.S_ISREG(s.st_mode)
	} else {
		usable = posix.errno() == .ENOENT
	}
	if !usable {
		part_abort(p)
		return false
	}
	random: [8]u8
	crypto.rand_bytes(random[:])
	n := copy(p.name[:], ".")
	n += copy(p.name[n:], leaf)
	n += copy(p.name[n:], ".")
	for b in random {
		hex := "0123456789abcdef"
		p.name[n], p.name[n + 1] = hex[b >> 4], hex[b & 15]
		n += 2
	}
	copy(p.name[n:], ".part")
	p.fd = i32(posix.openat(posix.FD(p.dir), cstring(&p.name[0]), {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR}))
	if p.fd < 0 {
		part_abort(p)
		return false
	}
	p.present = true
	if posix.fchmod(posix.FD(p.fd), {.IRUSR, .IWUSR}) != .OK {
		part_abort(p)
		return false
	}
	return true
}

@(private)
part_reset :: proc(fd: i32) -> bool {
	return posix.ftruncate(posix.FD(fd), 0) == .OK
}

@(private)
part_commit :: proc(p: ^Part) -> bool {
	if !p.present || posix.fsync(posix.FD(p.fd)) != .OK {return false}
	// Without replace the rename fails when a target appeared in the meantime.
	flags: u32 = p.replace ? 0 : RENAME_EXCL
	if part_renameatx(p.dir, cstring(&p.name[0]), p.dir, cstring(&p.leaf[0]), flags) != 0 {return false}
	p.present = false
	return posix.fsync(posix.FD(p.dir)) == .OK
}

// Removes an uncommitted part file and closes the descriptors. Idempotent.
@(private)
part_abort :: proc(p: ^Part) {
	if p.present {posix.unlinkat(posix.FD(p.dir), cstring(&p.name[0]), {})}
	p.present = false
	if p.fd >= 0 {posix.close(posix.FD(p.fd))}
	if p.dir >= 0 {posix.close(posix.FD(p.dir))}
	p.fd, p.dir = -1, -1
}
