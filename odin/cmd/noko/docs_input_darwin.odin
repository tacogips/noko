#+build darwin
package main

import "core:mem"
import "core:strings"
import "core:sys/posix"

import gd "../../connectors/googledocs"
import spec "../../connectors/googledocs/spec"
import tr "../../connectors/transport"

@(private)
docs_file_identity :: proc(st: ^posix.stat_t) -> gd.File_Identity {
	return {u64(st.st_dev), u64(st.st_ino), u64(st.st_uid)}
}

@(private)
docs_path_matches :: proc(fd: posix.FD, want: string) -> bool {
	path: [1024]u8
	if posix.fcntl(fd, posix.FCNTL_Cmd(50), &path) != 0 {return false} // F_GETPATH
	end := strings.index_byte(string(path[:]), 0)
	return end >= 0 && string(path[:end]) == want
}

@(private)
docs_directory_safe :: proc(fd: posix.FD, final: bool) -> bool {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || !posix.S_ISDIR(st.st_mode) ||
	   !ees_remote_no_acl(i32(fd)) {return false}
	mode := u32(transmute(posix._mode_t)st.st_mode)
	if final {return st.st_uid == posix.geteuid() && mode & 0o022 == 0}
	if st.st_uid != posix.geteuid() && st.st_uid != 0 {return false}
	// A root-owned sticky ancestor (e.g. /private/tmp) cannot replace
	// another owner's entry. Every entered child is separately checked.
	return mode & 0o022 == 0 || st.st_uid == 0 && mode & 0o1000 != 0
}

@(private)
docs_input_parent :: proc(path: string) -> (posix.FD, bool) {
	dir := posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {return -1, false}
	published := false
	defer if !published {_ = posix.close(dir)}
	rest := path[1:]
	for part in strings.split_iterator(&rest, "/") {
		name: [256]u8
		copy(name[:], part)
		next := posix.openat(dir, cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if next < 0 {return -1, false}
		closed := posix.close(dir) == .OK
		dir = next
		if !closed || !docs_directory_safe(dir, rest == "") {return -1, false}
	}
	if !docs_directory_safe(dir, true) || !docs_path_matches(dir, path) {return -1, false}
	published = true
	return dir, true
}

@(private)
docs_input_stable :: proc(before, current: ^posix.stat_t) -> bool {
	return docs_file_identity(before) == docs_file_identity(current) &&
	       before.st_size == current.st_size && before.st_nlink == current.st_nlink &&
	       before.st_mode == current.st_mode && before.st_mtim == current.st_mtim && before.st_ctim == current.st_ctim
}

@(private)
docs_bytes_destroy :: proc(bytes: []u8, a: mem.Allocator) {
	if len(bytes) != 0 {mem.zero_explicit(raw_data(bytes), len(bytes))}
	delete(bytes, a)
}

// Returns owned bytes. The caller supplies only a path matched against the
// explicit input grant and always clears the bytes with docs_bytes_destroy.
@(private)
docs_input_read :: proc(path, want_sha: string, a: mem.Allocator,
                       ctx: rawptr = nil, active: proc(rawptr) -> bool = nil) -> (gd.Inputs, bool) {
	if path == "" {return {}, want_sha == ""}
	if !spec.docs_input_path_valid(path) || !spec.docs_hex_valid(want_sha, 64) ||
	   active != nil && !active(ctx) {return {}, false}
	slash := strings.last_index_byte(path, '/')
	if slash <= 0 {return {}, false}
	parent_path := path[:slash]
	parent, opened := docs_input_parent(parent_path)
	if !opened {return {}, false}
	parent_open := true
	defer if parent_open {_ = posix.close(parent)}
	name: [256]u8
	copy(name[:], path[slash+1:])
	leaf := cstring(&name[0])
	parent_info, named: posix.stat_t
	if posix.fstat(parent, &parent_info) != .OK ||
	   posix.fstatat(parent, leaf, &named, {.SYMLINK_NOFOLLOW}) != .OK ||
	   !posix.S_ISREG(named.st_mode) || named.st_nlink != 1 || named.st_uid != posix.geteuid() ||
	   u32(transmute(posix._mode_t)named.st_mode) & 0o022 != 0 ||
	   named.st_size <= 0 || named.st_size > spec.DOCS_BODY_LIMIT {return {}, false}
	fd := posix.openat(parent, leaf, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 {return {}, false}
	file_open := true
	defer if file_open {_ = posix.close(fd)}
	before: posix.stat_t
	if posix.fstat(fd, &before) != .OK || !docs_input_stable(&named, &before) ||
	   !docs_path_matches(fd, path) || !ees_remote_no_acl(i32(fd)) {return {}, false}
	bytes, err := make([]u8, int(before.st_size), a)
	if err != nil {return {}, false}
	keep := false
	defer if !keep {docs_bytes_destroy(bytes, a)}
	// lifetime: the active callback and its context are borrowed synchronously
	// through read_exact. Reads are checked at each bounded piece.
	control := Docs_Input_Control{ctx, active}
	source := tr.Source{docs_input_piece, &control}
	if tr.read_exact(i32(fd), bytes, source) != .Ok {return {}, false}
	after: posix.stat_t
	if posix.fstat(fd, &after) != .OK || !docs_input_stable(&before, &after) ||
	   posix.fstatat(parent, leaf, &named, {.SYMLINK_NOFOLLOW}) != .OK || !docs_input_stable(&before, &named) ||
	   !docs_path_matches(fd, path) || !docs_path_matches(parent, parent_path) ||
	   !docs_directory_safe(parent, true) || !ees_remote_no_acl(i32(fd)) {return {}, false}
	current_parent, parent_linked := docs_input_parent(parent_path)
	if !parent_linked {return {}, false}
	current_info, current_file: posix.stat_t
	still_linked := posix.fstat(current_parent, &current_info) == .OK &&
	                docs_file_identity(&current_info) == docs_file_identity(&parent_info) &&
	                posix.fstatat(current_parent, leaf, &current_file, {.SYMLINK_NOFOLLOW}) == .OK &&
	                docs_input_stable(&before, &current_file)
	link_closed := posix.close(current_parent) == .OK
	if !still_linked || !link_closed {return {}, false}
	file_closed := posix.close(fd) == .OK
	file_open = false
	parent_closed := posix.close(parent) == .OK
	parent_open = false
	digest := docs_hash(bytes)
	var_hex: [64]u8
	if !file_closed || !parent_closed || docs_hex(digest[:], var_hex[:]) != want_sha ||
	   active != nil && !active(ctx) {return {}, false}
	keep = true
	return {bytes = bytes, input = {docs_file_identity(&before), docs_file_identity(&parent_info)}}, true
}

@(private)
Docs_Input_Control :: struct {
	ctx: rawptr,
	active: proc(rawptr) -> bool,
}

@(private)
docs_input_piece :: proc(raw: rawptr, fd: i32, bytes: []u8) -> int {
	control := (^Docs_Input_Control)(raw)
	if control.active != nil && !control.active(control.ctx) {return 0}
	return int(posix.read(posix.FD(fd), raw_data(bytes), uint(min(len(bytes), 64*1024))))
}
