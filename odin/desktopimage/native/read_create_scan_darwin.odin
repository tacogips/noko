package imagenative

import "core:strings"
import "core:sys/posix"
import image ".."

@(private)
held_metadata_scan :: proc(
	fd: posix.FD, leaf: string, inode: u64, siblings: ^Held_Metadata_Siblings,
	$checked: bool, c: ^Read_Checks,
) -> Held_Metadata_Failure {
	return held_metadata_scan_impl(fd, leaf, inode, siblings, checked, c, posix.readdir, posix.closedir)
}

// The two static procedures are fixed to Darwin in production. Tests can
// supply a failing read or close while still exercising real stream custody.
@(private = "file")
held_metadata_scan_impl :: proc(
	fd: posix.FD, leaf: string, inode: u64, siblings: ^Held_Metadata_Siblings,
	$checked: bool, c: ^Read_Checks, $read: type_of(posix.readdir), $close: type_of(posix.closedir),
) -> Held_Metadata_Failure {
	if !read_create_progress(checked, c, 1) do return {primary = .Invalid}
	scan := posix.openat(fd, ".", HELD_METADATA_OPEN_DIR)
	if scan < 0 do return {primary = .IO}
	if !read_create_progress(checked, c, 0) || !read_create_progress(checked, c, 1) {
		return {primary = .Invalid, cleanup = .IO if posix.close(scan) != .OK else .None}
	}
	stream := posix.fdopendir(scan)
	if stream == nil {
		return {primary = .IO, cleanup = .IO if posix.close(scan) != .OK else .None}
	}

	failure: Held_Metadata_Failure
	if !read_create_progress(checked, c, 0) {
		failure.primary = .Invalid
	} else {
		failure = held_metadata_scan_entries(fd, stream, leaf, inode, siblings, checked, c, read)
	}
	// fdopendir transferred scan to the stream. Teardown cannot be vetoed.
	if close(stream) != .OK && failure.cleanup == .None do failure.cleanup = .IO
	if failure == {} && !read_create_progress(checked, c, 0) do failure.primary = .Invalid
	return failure
}

@(private = "file")
held_metadata_scan_entries :: proc(
	fd: posix.FD, stream: posix.DIR, leaf: string, inode: u64, siblings: ^Held_Metadata_Siblings,
	$checked: bool, c: ^Read_Checks, $read: type_of(posix.readdir),
) -> Held_Metadata_Failure {
	found := false
	for {
		if !read_create_progress(checked, c, 1) do return {primary = .Invalid}
		posix.set_errno(.NONE)
		entry := read(stream)
		why := posix.errno()
		if entry == nil {
			if why != .NONE do return {primary = .IO}
			if leaf != "" && !found do return {primary = .Membership}
			return {}
		}
		n := int(entry.d_namelen)
		if n == 0 || n > 255 || int(entry.d_reclen) <= int(offset_of(posix.dirent, d_name)) + n ||
		   entry.d_name[n] != 0 {
			return {primary = .Membership}
		}
		// lifetime: only this iteration borrows the dirent from the stream.
		name := string(entry.d_name[:n])
		entry_inode := u64(entry.d_ino)
		if name == "." || name == ".." {
			if !read_create_progress(checked, c, 0) do return {primary = .Invalid}
			continue
		}
		if leaf != "" && (name == leaf || entry_inode == inode) {
			if found || name != leaf || entry_inode != inode do return {primary = .Identity}
			found = true
			if !read_create_progress(checked, c, 0) do return {primary = .Invalid}
			continue
		}
		if siblings == nil {
			if leaf == "" do return {primary = .Membership}
			if !read_create_progress(checked, c, 0) do return {primary = .Invalid}
			continue
		}

		row: Held_Metadata_Sibling
		copy(row.name[:], name)
		if !read_create_progress(checked, c, 0) || !read_create_progress(checked, c, 1) do return {primary = .Invalid}
		if posix.fstatat(fd, cstring(raw_data(row.name[:])), &row.stat, {.SYMLINK_NOFOLLOW}) != .OK {
			return {primary = .IO}
		}
		if u64(row.stat.st_ino) != entry_inode do return {primary = .Identity}
		if !read_create_progress(checked, c, 0) do return {primary = .Invalid}
		if failure := held_metadata_append_sibling(siblings, row, checked, c); failure != {} do return failure
	}
}

// Verify the exact route to the parent from the pinned root. The caller keeps
// the ancestor namespace under custody for the whole creation operation.
@(private)
held_metadata_parent_route :: proc(
	root_fd: posix.FD, scope: Held_Metadata_Scope, parent: posix.stat_t,
	$checked: bool, c: ^Read_Checks,
) -> Held_Metadata_Failure {
	path := scope.slot
	current := root_fd
	owned := false
	failure: Held_Metadata_Failure
	for {
		if !read_create_progress(checked, c, 1) {
			failure.primary = .Invalid
			break
		}
		slash := strings.index_byte(path, '/')
		if !read_create_progress(checked, c, 0) || !read_create_progress(checked, c, 1) {
			failure.primary = .Invalid
			break
		}
		if slash < 0 {
			st: posix.stat_t
			if posix.fstat(current, &st) != .OK {
				failure.primary = .IO
			} else if !held_metadata_stable(st, parent) {
				failure.primary = .Identity
			}
			break
		}
		part := path[:slash]
		z: [image.MAX_INVENTORY_PATH + 1]u8
		copy(z[:], part)
		name := cstring(raw_data(z[:]))
		before: posix.stat_t
		if posix.fstatat(current, name, &before, {.SYMLINK_NOFOLLOW}) != .OK {
			failure.primary = .IO
			break
		}
		if !held_metadata_type_valid(before, .Directory) {
			failure.primary = .Identity
			break
		}
		if !read_create_progress(checked, c, 0) || !read_create_progress(checked, c, 1) {
			failure.primary = .Invalid
			break
		}
		if before.st_uid != posix.geteuid() || transmute(u16)before.st_mode & 0o022 != 0 ||
		   held_metadata_identity(before).id.device != scope.root.device {
			failure.primary = .Identity
			break
		}
		if !read_create_progress(checked, c, 0) || !read_create_progress(checked, c, 1) {
			failure.primary = .Invalid
			break
		}
		next := posix.openat(current, name, HELD_METADATA_OPEN_DIR)
		if next < 0 {
			failure.primary = .IO
			break
		}

		failure = held_metadata_route_edge(current, next, name, part, before, checked, c)
		when checked {
			if failure != {} {
				if posix.close(next) != .OK && failure.cleanup == .None do failure.cleanup = .IO
				break
			}
		}
		if owned && posix.close(current) != .OK && failure.cleanup == .None do failure.cleanup = .IO
		current, owned = next, true
		if failure != {} do break
		path = path[slash + 1:]
	}
	if owned && posix.close(current) != .OK && failure.cleanup == .None do failure.cleanup = .IO
	if failure == {} && !read_create_progress(checked, c, 0) do failure.primary = .Invalid
	return failure
}

@(private = "file")
held_metadata_route_edge :: proc(
	current, next: posix.FD, name: cstring, part: string, before: posix.stat_t,
	$checked: bool, c: ^Read_Checks,
) -> Held_Metadata_Failure {
	if !read_create_progress(checked, c, 0) || !read_create_progress(checked, c, 1) do return {primary = .Invalid}
	held, after: posix.stat_t
	if posix.fstat(next, &held) != .OK do return {primary = .IO}
	if !held_metadata_stable(before, held) do return {primary = .Identity}
	if !read_create_progress(checked, c, 0) do return {primary = .Invalid}
	if failure := held_metadata_creation_no_acl(next, checked, c); failure != {} do return failure
	if failure := held_metadata_scan(current, part, u64(held.st_ino), nil, checked, c); failure != {} do return failure
	if !read_create_progress(checked, c, 1) do return {primary = .Invalid}
	if posix.fstatat(current, name, &after, {.SYMLINK_NOFOLLOW}) != .OK do return {primary = .IO}
	if !held_metadata_stable(held, after) do return {primary = .Identity}
	if !read_create_progress(checked, c, 0) do return {primary = .Invalid}
	return {}
}


when ODIN_TEST {
	@(private)
	held_metadata_test_scan :: proc(
		c: ^Read_Checks, fd: posix.FD, leaf: string, inode: u64,
		$read: type_of(posix.readdir), $close: type_of(posix.closedir),
	) -> Held_Metadata_Failure {
		return held_metadata_scan_impl(fd, leaf, inode, nil, true, c, read, close)
	}
}
