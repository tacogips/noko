#+build darwin
package main

import "core:c"
import "core:mem"
import "core:sys/posix"
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"

foreign import files_libc "system:c"
@(default_calling_convention = "c")
foreign files_libc {
	@(link_name = "acl_get_fd_np")
	get_acl :: proc(fd, kind: c.int) -> rawptr ---
	@(link_name = "acl_get_entry")
	get_acl_entry :: proc(acl: rawptr, entry_id: c.int, entry: ^rawptr) -> c.int ---
	@(link_name = "acl_free")
	free_acl :: proc(acl: rawptr) -> c.int ---
}

no_acl :: proc(fd: posix.FD) -> bool {
	acl := get_acl(c.int(fd), 0x100)
	if acl == nil do return posix.errno() == .ENOENT
	entry: rawptr
	result := get_acl_entry(acl, 0, &entry)
	reason := posix.errno()
	return free_acl(acl) == 0 && result == -1 && entry == nil && reason == .EINVAL
}

same_file :: proc(a, b: posix.stat_t) -> bool {
	return stat_id(a) == stat_id(b) && a.st_uid == b.st_uid && a.st_gid == b.st_gid &&
		a.st_mode == b.st_mode && a.st_nlink == b.st_nlink && a.st_size == b.st_size &&
		a.st_mtim == b.st_mtim && a.st_ctim == b.st_ctim && a.st_flags == b.st_flags && a.st_gen == b.st_gen
}

read_file :: proc(parent: posix.FD, name: cstring, mode: u16, limit: int, allocator: mem.Allocator) -> ([]u8, dd.Error) {
	before, dir: posix.stat_t
	if posix.fstat(parent, &dir) != .OK ||
	   posix.fstatat(parent, name, &before, {.SYMLINK_NOFOLLOW}) != .OK {
				return nil, .IO
			}
	if transmute(u16)before.st_mode != (0o100000 | mode) || before.st_uid != posix.geteuid() ||
	   before.st_dev != dir.st_dev || before.st_nlink != 1 {
				return nil, .Identity
			}
	if before.st_size <= 0 || before.st_size > posix.off_t(limit) do return nil, .Bounds
	fd := posix.openat(parent, name, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 do return nil, .IO
	bytes, err := read_open_file(fd, before, allocator)
	after: posix.stat_t
	if err == .None && (posix.fstatat(parent, name, &after, {.SYMLINK_NOFOLLOW}) != .OK ||
	   !same_file(before, after)) {
				err = .Identity
			}
	if posix.close(fd) != .OK do err = .IO
	if err != .None {
		delete(bytes, allocator)
		return nil, err
	}
	return bytes, .None
}

read_open_file :: proc(fd: posix.FD, expected: posix.stat_t, allocator: mem.Allocator) -> ([]u8, dd.Error) {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || !same_file(expected, st) || !no_acl(fd) do return nil, .Identity
	bytes, allocation := make([]u8, int(expected.st_size), allocator)
	if allocation != nil do return nil, .Allocation
	complete := false
	defer if !complete do delete(bytes, allocator)
	for offset := 0; offset < len(bytes); {
		count := posix.pread(fd, raw_data(bytes[offset:]), uint(len(bytes)) - uint(offset), posix.off_t(offset))
		if count < 0 && posix.errno() == .EINTR do continue
		if count <= 0 do return nil, .IO
		offset += int(count)
	}
	if posix.fstat(fd, &st) != .OK || !same_file(expected, st) || !no_acl(fd) do return nil, .Identity
	complete = true
	return bytes, .None
}

open_directory :: proc(parent: posix.FD, name: cstring, mode: u16) -> (posix.FD, dd.Error) {
	before, dir: posix.stat_t
	if posix.fstat(parent, &dir) != .OK ||
	   posix.fstatat(parent, name, &before, {.SYMLINK_NOFOLLOW}) != .OK {
				return -1, .IO
			}
	if transmute(u16)before.st_mode != (0o040000 | mode) || before.st_uid != posix.geteuid() ||
	   before.st_dev != dir.st_dev {
				return -1, .Identity
			}
	fd := posix.openat(parent, name, {.DIRECTORY, .NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 do return -1, .IO
	st, named: posix.stat_t
	if posix.fstat(fd, &st) == .OK && same_file(before, st) && no_acl(fd) &&
	   posix.fstatat(parent, name, &named, {.SYMLINK_NOFOLLOW}) == .OK && same_file(st, named) {
		return fd, .None
	}
	return -1, .Identity if posix.close(fd) == .OK else .IO
}

close_error :: proc(fd: posix.FD) -> dd.Error {
	return .None if fd < 0 || posix.close(fd) == .OK else .IO
}

workspace_file :: proc(s: ^Session, name: cstring, limit: int, allocator: mem.Allocator) -> ([]u8, dd.Error) {
	fd, _, err := local.workspace_descriptor(&s.workspace)
	if err != .None do return nil, err
	bytes, read_error := read_file(fd, name, 0o600, limit, allocator)
	if read_error != .None do return nil, read_error
	if !session_current(s) {
		delete(bytes, allocator)
		return nil, .Identity
	}
	return bytes, .None
}

pinned_build_images :: proc(s: ^Session, pin: dd.Build_Pin) -> dd.Error {
	box, opened := open_generation(&s.workspace, "build-", pin.generation)
	if opened != .None do return opened
	err := verify_build_images(box, pin)
	closed := close_error(box)
	if closed != .None do return closed
	if !session_current(s) do return .Identity
	return err
}

verify_build_images :: proc(box: posix.FD, pin: dd.Build_Pin) -> dd.Error {
	record, err := read_file(box, "build.record", 0o600, dd.MAX_RECORD_BYTES, context.allocator)
	if err != .None do return err
	match := dd.digest_bytes(record) == pin.digest
	delete(record)
	if !match do return .Pin
	// Native stage independently decodes the pin and rechecks each executable
	// digest before running its probes. The launcher excludes other writers
	// throughout both checks. In particular the pathname alone is not a pin.
	roles := [?]cstring{"noko", "noko-app", "noko-storage"}
	for leaf in roles {
		image, read_error := read_file(box, leaf, 0o755, dd.MAX_IMAGE_BYTES, context.allocator)
		if read_error != .None do return read_error
		inspected := dd.inspect_executable(image)
		delete(image)
		if inspected != .None do return inspected
	}
	return .None
}

open_generation :: proc(workspace: ^local.Workspace, prefix: string, generation: dd.ID) -> (posix.FD, dd.Error) {
	parent, _, err := local.workspace_descriptor(workspace)
	if err != .None do return -1, err
	if len(prefix) != 6 || generation == {} do return -1, .Pin
	leaf: [39]u8
	copy(leaf[:], prefix)
	id := generation
	hex_into(leaf[6:38], id[:])
	return open_directory(parent, cstring(raw_data(leaf[:])), 0o700)
}

staged_manifest :: proc(workspace: ^local.Workspace, pin: dd.Bundle_Pin, allocator: mem.Allocator) -> ([]u8, dd.Error) {
	box, err := open_generation(workspace, "stage-", pin.generation)
	if err != .None do return nil, err
	manifest, read_error := read_file(box, "bundle.record", 0o600, dd.MAX_RECORD_BYTES, allocator)
	closed := close_error(box)
	if closed != .None {
		delete(manifest, allocator)
		return nil, closed
	}
	return manifest, read_error
}
