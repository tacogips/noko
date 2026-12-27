#+build darwin
#+private
package knowledgecli

import "core:mem"
import "core:sys/posix"

SOURCE_LEAF :: cstring("knowledge.sources")
SOURCE_STAGE :: cstring("knowledge.sources.stage")

Source_Store :: struct {
	dir: i32,
	path: string,
	binding: Source_Binding,
	a: mem.Allocator,
}

// A private image owns its bytes. Decoded rows borrow those bytes.
Source_Image :: struct {
	id: Identity, // zero inode denotes absence
	bytes: []u8,
	cat: Source_Catalogue,
}

Source_Boundary :: enum u8 {
	After_Scan, Before_Delivery, Stage_Created, Short_Write, Stage_Sync,
	Before_Rename, After_Rename, Directory_Sync, Final_Sync, Readback, Acknowledgement,
}

Source_Hook :: struct {
	data: rawptr, // lifetime: borrowed synchronously from run_with_source_hook's caller
	call: proc(data: rawptr, at: Source_Boundary) -> bool,
}

SOURCE_REPLAY :: #config(KNOWLEDGECLI_SOURCE_REPLAY, false)

source_continue :: proc(hook: ^Source_Hook, at: Source_Boundary) -> bool {
	when ODIN_TEST || SOURCE_REPLAY {
		if hook != nil && hook.call != nil {return hook.call(hook.data, at)}
	}
	return true
}

source_acl_private :: proc(fd: i32) -> bool {
	for _ in 0 ..= EINTR_RETRIES {
		acl := kc_acl_get(fd, 0x100) // ACL_TYPE_EXTENDED
		if acl != nil {
			_ = kc_acl_free(acl)
			return false
		}
		switch kc_errno()^ {
		case 2: return true // ENOENT
		case EINTR:
		case: return false
		}
	}
	return false
}

source_binding :: proc(fd: i32) -> (Source_Binding, Source_Error) {
	id, ok := fd_identity(fd)
	if !ok || id.device == 0 || id.inode == 0 || id.mode != 0o040700 ||
	   id.uid != u32(posix.geteuid()) || !source_acl_private(fd) {return {}, .Unsafe}
	return Source_Binding{id.uid, id.device, id.inode}, .None
}

source_root_matches :: proc(s: ^Source_Store) -> Source_Error {
	pinned, pin_error := source_binding(s.dir)
	if pin_error != .None || pinned != s.binding {return .Unsafe}
	fd, reason := open_store_dir(s.path)
	if reason != .None {return .Unsafe}
	binding, why := source_binding(fd)
	if posix.close(posix.FD(fd)) != .OK {return .IO}
	if why != .None {return why}
	if binding != s.binding {return .Foreign}
	return .None
}

source_lock :: proc(s: ^Source_Store, write: bool) -> Source_Error {
	mode: i32 = write ? 2 : 1 // LOCK_EX or LOCK_SH
	for _ in 0 ..= EINTR_RETRIES {
		if kc_flock(s.dir, mode | 4) == 0 {return .None} // LOCK_NB
		switch kc_errno()^ {
		case EAGAIN: return .Busy
		case EINTR:
		case: return .IO
		}
	}
	return .IO
}

source_unlock :: proc(s: ^Source_Store) -> bool {
	for _ in 0 ..= EINTR_RETRIES {
		if kc_flock(s.dir, 8) == 0 {return true} // LOCK_UN
		if kc_errno()^ != EINTR {break}
	}
	return false
}

source_file_ok :: proc(s: ^Source_Store, id: Identity) -> bool {
	return id.mode == 0o100600 && id.uid == s.binding.uid && id.device == s.binding.device &&
		id.links == 1 && id.inode != 0
}

source_leaf_id :: proc(s: ^Source_Store, leaf: cstring) -> (Identity, Source_Error) {
	id, ok := leaf_identity(s.dir, leaf)
	if ok {
		if id.inode == 0 {return {}, .Unsafe}
		return id, .None
	}
	if kc_errno()^ == 2 {return {}, .None} // ENOENT and only ENOENT
	return {}, .IO
}

source_open_leaf :: proc(s: ^Source_Store, leaf: cstring, flags: posix.O_Flags) -> i32 {
	for _ in 0 ..= EINTR_RETRIES {
		fd := i32(posix.openat(posix.FD(s.dir), leaf, flags + {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
		if fd >= 0 || kc_errno()^ != EINTR {return fd}
	}
	return -1
}

source_eof :: proc(fd: i32) -> bool {
	probe: u8
	for _ in 0 ..= EINTR_RETRIES {
		count := posix.read(posix.FD(fd), &probe, 1)
		if count == 0 {return true}
		if count > 0 || kc_errno()^ != EINTR {break}
	}
	return false
}

source_owned_leaf :: proc(s: ^Source_Store, leaf: cstring, fd: i32, expected: Identity) -> bool {
	held, ok := fd_identity(fd)
	named, why := source_leaf_id(s, leaf)
	return ok && why == .None && held == expected && named == held &&
		source_file_ok(s, held) && source_acl_private(fd)
}

source_release :: proc(image: ^Source_Image, a: mem.Allocator) {
	delete(image.bytes, a)
	image^ = {}
}

source_read_image :: proc(s: ^Source_Store, leaf: cstring, image: ^Source_Image) -> Source_Error {
	before, why := source_leaf_id(s, leaf)
	if why != .None || before.inode == 0 {return why}
	if !source_file_ok(s, before) {return .Unsafe}
	if before.size > SOURCE_BYTES {return .Capacity}
	fd := source_open_leaf(s, leaf, {})
	if fd < 0 {return .Unsafe}
	result := source_read_fd(s, leaf, fd, before, image)
	if posix.close(posix.FD(fd)) != .OK {return .IO}
	return result
}

source_read_fd :: proc(s: ^Source_Store, leaf: cstring, fd: i32, before: Identity, image: ^Source_Image) -> Source_Error {
	if !source_owned_leaf(s, leaf, fd, before) {return .Unsafe}
	data, err := make([]u8, int(before.size), s.a)
	if err != .None {return .Memory}
	if !read_exact(fd, data) || !source_eof(fd) || !source_owned_leaf(s, leaf, fd, before) {
		delete(data, s.a)
		return .Unsafe
	}
	image.id, image.bytes = before, data
	return .None
}

source_load :: proc(s: ^Source_Store, image: ^Source_Image) -> Source_Error {
	if why := source_read_image(s, SOURCE_LEAF, image); why != .None {return why}
	if image.id.inode == 0 {return .None}
	return source_decode(image.bytes, s.binding, &image.cat)
}

source_remove_stage :: proc(s: ^Source_Store, fd: i32, id: Identity) -> bool {
	return source_owned_leaf(s, SOURCE_STAGE, fd, id) &&
		posix.unlinkat(posix.FD(s.dir), SOURCE_STAGE, {}) == .OK
}

source_clear_stage :: proc(s: ^Source_Store) -> Source_Error {
	id, why := source_leaf_id(s, SOURCE_STAGE)
	if why != .None || id.inode == 0 {return why}
	if !source_file_ok(s, id) {return .Unsafe}
	fd := source_open_leaf(s, SOURCE_STAGE, {})
	if fd < 0 {return .Unsafe}
	removed := source_remove_stage(s, fd, id)
	if posix.close(posix.FD(fd)) != .OK {return .IO}
	return removed ? .None : .Unsafe
}

source_sync :: proc(fd: i32, full: bool) -> bool {
	for _ in 0 ..= EINTR_RETRIES {
		if full {
			if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(51)) == 0 {return true} // F_FULLFSYNC
		} else if posix.fsync(posix.FD(fd)) == .OK {
			return true
		}
		if kc_errno()^ != EINTR {break}
	}
	return false
}

// Compare the entire image, including entries unrelated to this write.
source_matches :: proc(s: ^Source_Store, leaf: cstring, id: Identity, data: []u8) -> Source_Error {
	image: Source_Image
	defer source_release(&image, s.a)
	if e := source_read_image(s, leaf, &image); e != .None {return e}
	if image.id != id || string(image.bytes) != string(data) {return .Unsafe}
	return .None
}

source_prepare_stage :: proc(s: ^Source_Store, fd: i32, id: Identity, old: ^Source_Image, candidate: []u8, hook: ^Source_Hook) -> (Identity, Source_Error) {
	if !source_owned_leaf(s, SOURCE_STAGE, fd, id) {return id, .Unsafe}
	if !source_continue(hook, .Stage_Created) {return id, .IO}
	short := !source_continue(hook, .Short_Write)
	data := candidate
	if short {data = candidate[:len(candidate) / 2]}
	written := write_all(fd, data)
	updated, ok := fd_identity(fd)
	if !ok || updated.inode != id.inode || !source_file_ok(s, updated) {return id, .Unsafe}
	if short || !written || !source_continue(hook, .Stage_Sync) ||
	   !source_sync(fd, false) || !source_sync(fd, true) {return updated, .IO}
	if !source_continue(hook, .Before_Rename) {return updated, .IO}
	if e := source_matches(s, SOURCE_LEAF, old.id, old.bytes); e != .None {return updated, e}
	if e := source_matches(s, SOURCE_STAGE, updated, candidate); e != .None {return updated, e}
	return updated, source_root_matches(s)
}

source_publish :: proc(s: ^Source_Store, old: ^Source_Image, candidate: []u8, hook: ^Source_Hook) -> Source_Error {
	if why := source_clear_stage(s); why != .None {return why}
	fd := source_open_leaf(s, SOURCE_STAGE, {.CREAT, .EXCL, .WRONLY})
	if fd < 0 {return .IO}
	id, ok := fd_identity(fd)
	if !ok {
		if posix.close(posix.FD(fd)) != .OK {return .IO}
		return .Unsafe
	}
	staged, why := source_prepare_stage(s, fd, id, old, candidate, hook)
	if why != .None {
		removed := source_remove_stage(s, fd, staged)
		if posix.close(posix.FD(fd)) != .OK {
			_ = source_matches(s, SOURCE_LEAF, old.id, old.bytes)
			return .Indeterminate
		}
		if !removed {return .Unsafe}
		return why
	}
	renamed := posix.renameat(posix.FD(s.dir), SOURCE_STAGE, posix.FD(s.dir), SOURCE_LEAF) == .OK
	durable := renamed && source_continue(hook, .After_Rename) &&
		source_continue(hook, .Directory_Sync) && source_sync(s.dir, false) &&
		source_continue(hook, .Final_Sync) && source_sync(fd, true)
	closed := posix.close(posix.FD(fd)) == .OK
	can_read := source_continue(hook, .Readback)
	matches := source_matches(s, SOURCE_LEAF, staged, candidate) == .None
	readback := matches && source_root_matches(s) == .None
	if !matches {
		// Classify the predecessor as well when publication was uncertain.
		// A match does not give permission to retry or skip barriers.
		_ = source_matches(s, SOURCE_LEAF, old.id, old.bytes)
	}
	if !durable || !closed || !can_read || !readback || !source_continue(hook, .Acknowledgement) {return .Indeterminate}
	return .None
}
