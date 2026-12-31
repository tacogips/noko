#+build darwin
package main

import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import office "../../connectors/googledocs/spec"
import gd "../../connectors/googledocs"
import files "../../connectors/intentstore"
import transport "../../connectors/transport"

foreign import drive_file_system "system:System"

@(private, default_calling_convention = "c")
foreign drive_file_system {
	@(link_name = "flock")
	drive_file_flock :: proc(fd, flags: i32) -> i32 ---
}

@(private)
Drive_Path :: struct {
	fd: posix.FD,
	id: gd.File_Identity,
	leaf: [256]u8,
}

@(private)
drive_file_id :: proc(st: ^posix.stat_t) -> gd.File_Identity {
	return {u64(st.st_dev), u64(st.st_ino), u64(st.st_uid)}
}

@(private)
drive_private_regular :: proc(st: ^posix.stat_t) -> bool {
	return posix.S_ISREG(st.st_mode) && st.st_uid == posix.geteuid() && st.st_nlink == 1 &&
	       st.st_mode & {.IWGRP, .IWOTH} == {}
}

@(private)
drive_file_parent :: proc(path: string, live: transport.Live_Admission) -> (Drive_Path, bool) {
	if !office.drive_path(path) || !(live.allowed == nil || live.allowed(live.ctx)) {return {}, false}
	dir := posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {})
	if dir < 0 {return {}, false}
	keep := false
	defer if !keep {_ = posix.close(dir)}
	rest := path[1:]
	part: [256]u8
	for {
		if !(live.allowed == nil || live.allowed(live.ctx)) {return {}, false}
		ancestor: posix.stat_t
		if posix.fstat(dir, &ancestor) != .OK || ancestor.st_uid != 0 && ancestor.st_uid != posix.geteuid() ||
		   ancestor.st_mode & {.IWGRP, .IWOTH} != {} && .ISVXT not_in ancestor.st_mode {return {}, false}
		end := strings.index_byte(rest, '/')
		if end < 0 {break}
		part = {}
		copy(part[:], rest[:end])
		next := posix.openat(dir, cstring(&part[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {})
		if next < 0 {return {}, false}
		closed := posix.close(dir)
		dir = next
		if closed != .OK {return {}, false}
		rest = rest[end+1:]
	}
	stat: posix.stat_t
	actual_buf: [CATALOG_PATH_BUF]u8
	actual, named := catalog_run_fd_path(i32(dir), &actual_buf)
	if !named || actual != path[:len(path)-len(rest)-1] ||
	   !files.private_directory(dir) || posix.fstat(dir, &stat) != .OK {return {}, false}
	result := Drive_Path{fd = dir, id = drive_file_id(&stat)}
	copy(result.leaf[:], rest)
	keep = true
	return result, true
}

@(private)
drive_path_linked :: proc(path: string, parent: gd.File_Identity, live: transport.Live_Admission) -> bool {
	current, ok := drive_file_parent(path, live)
	if !ok {return false}
	closed := posix.close(current.fd) == .OK
	return closed && current.id == parent
}

@(private)
drive_read_file :: proc(path, digest: string, limit: u64, live: transport.Live_Admission,
                        a: mem.Allocator) -> ([]u8, gd.Input_Identity, bool) {
	parent, opened := drive_file_parent(path, live)
	if !opened {return nil, {}, false}
	parent_open := true
	defer if parent_open {_ = posix.close(parent.fd)}
	leaf := cstring(&parent.leaf[0])
	before: posix.stat_t
	if !(live.allowed == nil || live.allowed(live.ctx)) || posix.fstatat(parent.fd, leaf, &before, {.SYMLINK_NOFOLLOW}) != .OK ||
	   !drive_private_regular(&before) || before.st_size <= 0 || u64(before.st_size) > limit {return nil, {}, false}
	fd := posix.openat(parent.fd, leaf, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 {return nil, {}, false}
	file_open := true
	defer if file_open {_ = posix.close(fd)}
	opened_info: posix.stat_t
	actual_buf: [CATALOG_PATH_BUF]u8
	actual_path, named := catalog_run_fd_path(i32(fd), &actual_buf)
	id := drive_file_id(&before)
	if !named || actual_path != path || posix.fstat(fd, &opened_info) != .OK || !drive_private_regular(&opened_info) ||
	   drive_file_id(&opened_info) != id || opened_info.st_size != before.st_size {return nil, {}, false}
	bytes, err := make([]u8, int(before.st_size), a)
	if err != nil {return nil, {}, false}
	keep := false
	defer if !keep {drive_wipe(bytes, a)}
	remaining := bytes
	for len(remaining) != 0 {
		if !(live.allowed == nil || live.allowed(live.ctx)) {return nil, {}, false}
		batch := min(len(remaining), 64 * 1024)
		n := posix.read(fd, raw_data(remaining), uint(batch))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 || n > batch {return nil, {}, false}
		remaining = remaining[n:]
	}
	after, linked: posix.stat_t
	actual := drive_hash(bytes)
	hex: [64]u8
	valid := string(drive_hex(actual[:], hex[:])) == digest &&
	         posix.fstat(fd, &after) == .OK && drive_private_regular(&after) && drive_file_id(&after) == id &&
	         after.st_size == before.st_size &&
	         posix.fstatat(parent.fd, leaf, &linked, {.SYMLINK_NOFOLLOW}) == .OK &&
	         drive_private_regular(&linked) && drive_file_id(&linked) == id && linked.st_size == before.st_size &&
	         drive_path_linked(path, parent.id, live)
	close_file := posix.close(fd) == .OK
	file_open = false
	close_parent := posix.close(parent.fd) == .OK
	parent_open = false
	if !valid || !close_file || !close_parent {return nil, {}, false}
	keep = true
	return bytes, {id, parent.id}, true
}

@(private)
drive_check_sink :: proc(parent: ^Drive_Path, replace: bool) -> (gd.File_Identity, bool) {
	info: posix.stat_t
	if posix.fstatat(parent.fd, cstring(&parent.leaf[0]), &info, {.SYMLINK_NOFOLLOW}) == .OK {
		return drive_file_id(&info), replace && drive_private_regular(&info)
	}
	return {}, !replace && posix.errno() == .ENOENT
}

// Keep the replacement inode allocated until publication finishes. A target
// that disappears cannot be substituted by another inode reusing its number.
@(private)
drive_pin_target :: proc(parent: ^Drive_Path, sink: gd.Sink) -> (posix.FD, bool) {
	fd := posix.openat(parent.fd, cstring(&parent.leaf[0]), {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 {return -1, false}
	stat: posix.stat_t
	canonical: [CATALOG_PATH_BUF]u8
	path, named := catalog_run_fd_path(i32(fd), &canonical)
	if named && path == sink.path && posix.fstat(fd, &stat) == .OK &&
	   drive_private_regular(&stat) && drive_file_id(&stat) == sink.previous {return fd, true}
	_ = posix.close(fd)
	return -1, false
}

@(private)
drive_sink_current :: proc(work: ^Drive_Work, sink: gd.Sink) -> bool {
	if !drive_work_live(work) || sink != work.prepared.sink || sink.path == "" || !work.sink_open ||
	   work.parent.id != sink.parent || !drive_path_linked(sink.path, sink.parent, {work, drive_work_active}) {return false}
	previous, checked := drive_check_sink(&work.parent, sink.replace)
	if !checked || previous != sink.previous {return false}
	if !sink.replace {return true}
	if !work.previous_open {return false}
	stat: posix.stat_t
	return posix.fstat(work.previous_fd, &stat) == .OK && drive_private_regular(&stat) && drive_file_id(&stat) == previous
}

@(private)
drive_sink_live :: proc(ctx: rawptr, sink: gd.Sink) -> bool {
	return drive_sink_current((^Drive_Work)(ctx), sink)
}

@(private)
drive_sink_commit :: proc(ctx: rawptr, sink: gd.Sink, bytes: []u8) -> transport.Save_Result {
	work := (^Drive_Work)(ctx)
	if !drive_sink_current(work, sink) {return .Failed}
	// The worker holds an exclusive lease on this private directory. Staged
	// files and durable fences live below its descriptor and on its device.
	stage, opened := private_dir_open(i32(work.parent.fd), ".noko-drive-stage-")
	if !opened {return .Failed}
	// lifetime: the staging callback borrows the physical worker through
	// create_new_file and stops output progress after ticket revocation.
	file, complete := create_new_file(stage.fd, PRIVATE_STAGE, bytes, {
		data = work,
		write = proc(ctx: rawptr, fd: posix.FD, data: []u8) -> int {
			if !drive_work_active(ctx) {return 0}
			part := data[:min(64 * 1024, len(data))]
			return int(posix.write(fd, raw_data(part), uint(len(part))))
		},
	})
	published := false
	defer {
		if !published && file.owned {_ = remove_new_file(stage.fd, PRIVATE_STAGE, file)}
		_ = private_dir_close(&stage)
	}
	if !complete || !drive_sink_current(work, sink) {return .Failed}
	physical := drive_physical(work.dispatch)
	fence: [len(".noko-drive-save-") + 64 + len(".done") + 1]u8
	n := copy(fence[:], ".noko-drive-save-")
	fingerprint := drive_hash(mem.ptr_to_bytes(&physical))
	drive_hex(fingerprint[:], fence[n:n+64])
	// Stage is closed and synced before the fence. A possible rename is
	// fenced forever, even if power is lost before the host publishes.
	if files.create_once(work.parent.fd, cstring(&fence[0]), mem.ptr_to_bytes(&physical)) != .Durable ||
	   !drive_sink_current(work, sink) || !still_at(stage.fd, PRIVATE_STAGE, file) {return .Failed}
	leaf := cstring(&work.parent.leaf[0])
	if sink.replace {
		if posix.renameat(posix.FD(stage.fd), PRIVATE_STAGE, work.parent.fd, leaf) != .OK {return .Failed}
	} else if dc_renameatx(stage.fd, PRIVATE_STAGE, i32(work.parent.fd), leaf, RENAME_EXCL_FLAG) != 0 {
		return .Exists if posix.errno() == .EEXIST else .Failed
	}
	published = true
	work.published = true
	if posix.fsync(work.parent.fd) != .OK {return .Unsynced}
	copy(fence[n+64:], ".done")
	evidence := struct #packed {size: u64be, digest: [32]u8}{u64be(len(bytes)), drive_hash(bytes)}
	if files.create_once(work.parent.fd, cstring(&fence[0]), mem.ptr_to_bytes(&evidence)) != .Durable {
		return .Unsynced
	}
	return .Ok
}

@(private)
drive_hash :: proc(bytes: []u8) -> [32]u8 {
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, bytes)
	digest: [32]u8
	sha2.final(&h, digest[:])
	return digest
}

@(private)
drive_hex :: proc(bytes, dest: []u8) -> []u8 {
	if len(bytes) > len(dest)/2 {return nil}
	alphabet := "0123456789abcdef"
	for b, i in bytes {
		dest[i*2] = alphabet[b >> 4]
		dest[i*2+1] = alphabet[b & 15]
	}
	return dest[:len(bytes)*2]
}

@(private)
drive_wipe :: proc(bytes: []u8, a: mem.Allocator) {
	if len(bytes) == 0 {return}
	mem.zero_explicit(raw_data(bytes), len(bytes))
	delete(bytes, a)
}
