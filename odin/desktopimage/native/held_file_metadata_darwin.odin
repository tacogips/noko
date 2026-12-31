package imagenative

import dd "../../desktopdelivery"
import image ".."
import "core:crypto/sha2"
import "core:sys/posix"

@(private)
HELD_FILE_TICKET_NAME_MAX :: image.MAX_TICKET_ATTRIBUTE_NAME

@(private)
HELD_XATTR_SHOW_COMPRESSION :: 0x0020
@(private)
HELD_ACL_EXTENDED :: 0x100
@(private)
HELD_ACL_FIRST_ENTRY :: 0
@(private)
HELD_ENOATTR :: posix.Errno(93) // Darwin ENOATTR

foreign import held_file_libc "system:c"
@(default_calling_convention = "c")
foreign held_file_libc {
	@(private, link_name = "acl_get_fd_np")
	held_acl_get :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_get_entry")
	held_acl_entry :: proc(acl: rawptr, selector: i32, entry: ^rawptr) -> i32 ---
	@(private, link_name = "acl_free")
	held_acl_free :: proc(acl: rawptr) -> i32 ---
	@(private, link_name = "flistxattr")
	held_listxattr :: proc(fd: i32, buffer: rawptr, size: uint, flags: i32) -> int ---
	@(private, link_name = "fgetxattr")
	held_getxattr :: proc(fd: i32, name: cstring, buffer: rawptr, size: uint, position: u32, flags: i32) -> int ---
}

@(private)
held_file_no_acl :: proc(fd: posix.FD) -> Held_File_Error {
	acl: rawptr
	for {
		acl = held_acl_get(i32(fd), HELD_ACL_EXTENDED)
		if acl != nil do break
		#partial switch posix.errno() {
		case .EINTR: continue
		case .ENOENT: return .None
		case: return .IO
		}
	}
	entry: rawptr
	status := held_acl_entry(acl, HELD_ACL_FIRST_ENTRY, &entry)
	why := posix.errno()
	if held_acl_free(acl) != 0 do return .Cleanup
	if status == 0 do return .Metadata
	if status == -1 && why == .EINVAL && entry == nil do return .None
	return .IO
}

// A fixed list buffer refuses extra names and oversize lists. Expose compression
// attributes as well as ordinary attributes. Compare the whole NUL-terminated list.
@(private)
held_file_xattrs_exact :: proc(fd: posix.FD, ticket: string) -> Held_File_Error {
	list: [HELD_FILE_TICKET_NAME_MAX + 1]u8
	for {
		n := held_listxattr(i32(fd), raw_data(list[:]), uint(len(list)), HELD_XATTR_SHOW_COMPRESSION)
		if n >= 0 {
			if ticket == "" && n == 0 do return .None
			if n != len(ticket) + 1 || ticket == "" do return .Metadata
			if list[n - 1] != 0 || string(list[:n - 1]) != ticket do return .Metadata
			return .None
		}
		#partial switch posix.errno() {
		case .EINTR: continue
		case .ERANGE: return .Metadata
		case: return .IO
		}
	}
}

@(private)
held_file_attr_read :: proc(fd: posix.FD, name: cstring, bytes: []u8) -> (int, Held_File_Error) {
	for {
		n := held_getxattr(i32(fd), name, raw_data(bytes), uint(len(bytes)), 0, HELD_XATTR_SHOW_COMPRESSION)
		if n >= 0 do return n, .None
		#partial switch posix.errno() {
		case .EINTR: continue
		case .ERANGE, HELD_ENOATTR: return 0, .Metadata
		case: return 0, .IO
		}
	}
}

@(private)
held_file_metadata :: proc(fd: posix.FD, ticket: string) -> (Held_File_Content, Held_File_Error) {
	if acl := held_file_no_acl(fd); acl != .None do return {}, acl
	if list := held_file_xattrs_exact(fd, ticket); list != .None do return {}, list
	if ticket == "" do return {}, .None
	c_name: [HELD_FILE_TICKET_NAME_MAX + 1]u8
	copy(c_name[:], ticket)
	name := cstring(raw_data(c_name[:]))
	size, sized := held_file_attr_read(fd, name, nil)
	if sized != .None do return {}, sized
	if size <= 0 || size > dd.MAX_RECORD_BYTES do return {}, .Metadata
	bytes: [dd.MAX_RECORD_BYTES]u8
	n, read := held_file_attr_read(fd, name, bytes[:size])
	if read != .None do return {}, read
	if n != size do return {}, .Metadata
	last, checked := held_file_attr_read(fd, name, nil)
	if checked != .None do return {}, checked
	if last != size do return {}, .Metadata
	if list := held_file_xattrs_exact(fd, ticket); list != .None do return {}, list
	result := Held_File_Content{length = u64(n)}
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, bytes[:n])
	sha2.final(&hash, result.digest[:])
	return result, .None
}
