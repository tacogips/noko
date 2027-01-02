#+build darwin
package main

import "core:sys/posix"

@(private)
EES_ACL_TYPE_EXTENDED :: 0x100
@(private)
EES_ACL_FIRST :: 0
@(private)
EES_ACL_NEXT :: -1
@(private)
EES_ACL_DENY :: 2
@(private)
EES_ACL_DELETE :: 1 << 4
@(private)
EES_ACL_EVERYONE :: [16]u8{0xab, 0xcd, 0xef, 0xab, 0xcd, 0xef, 0xab, 0xcd, 0xef, 0xab, 0xcd, 0xef, 0, 0, 0, 0x0c}

// Big-endian kauth_filesec and one kauth_ace, from sys/kauth.h. The
// filesec owner and group fields carry no ACEs. Read all flag and right
// bits from the external image, including those that have no ACL API name.
@(private)
Ees_Acl_External :: struct #packed {
	magic: u32be,
	owner, group: [16]u8,
	count, acl_flags: u32be,
	subject: [16]u8,
	entry_flags, rights: u32be,
}
#assert(size_of(Ees_Acl_External) == 68)

foreign import event_acl "system:c"
@(default_calling_convention = "c")
foreign event_acl {
	@(private = "file", link_name = "acl_get_fd_np")
	ees_acl_get :: proc(fd, kind: i32) -> rawptr ---
	@(private = "file", link_name = "acl_get_entry")
	ees_acl_entry :: proc(acl: rawptr, id: i32, entry: ^rawptr) -> i32 ---
	@(private = "file", link_name = "acl_get_tag_type")
	ees_acl_tag :: proc(entry: rawptr, tag: ^u32) -> i32 ---
	@(private = "file", link_name = "acl_get_permset_mask_np")
	ees_acl_permissions :: proc(entry: rawptr, mask: ^u64) -> i32 ---
	@(private = "file", link_name = "acl_get_qualifier")
	ees_acl_qualifier :: proc(entry: rawptr) -> ^[16]u8 ---
	@(private = "file", link_name = "acl_size")
	ees_acl_size :: proc(acl: rawptr) -> int ---
	@(private = "file", link_name = "acl_copy_ext")
	ees_acl_export :: proc(out, acl: rawptr, size: int) -> int ---
	@(private = "file", link_name = "acl_free")
	ees_acl_free :: proc(owned: rawptr) -> i32 ---
	@(private = "file", link_name = "__error")
	ees_acl_errno :: proc() -> ^i32 ---
}

@(private)
Ees_Acl_Kind :: enum { Unsafe, Absent, Delete_Deny }

@(private)
ees_acl_end :: proc(status: i32, why: posix.Errno, entry: rawptr) -> bool {
	return status == -1 && why == .EINVAL && entry == nil
}

@(private)
ees_acl_singleton_entry :: proc(tag: u32, rights: u64, subject: [16]u8, released: i32) -> bool {
	return released == 0 && tag == EES_ACL_DENY && rights == EES_ACL_DELETE && subject == EES_ACL_EVERYONE
}

@(private)
ees_acl_singleton_image :: proc(image: Ees_Acl_External, written: int) -> bool {
	return written == size_of(Ees_Acl_External) && image.magic == 0x012cc16d &&
		image.count == 1 && image.acl_flags == 0 && image.entry_flags == EES_ACL_DENY &&
		image.rights == EES_ACL_DELETE && image.subject == EES_ACL_EVERYONE
}

@(private = "file")
ees_acl_singleton :: proc(acl, first: rawptr, errno: ^i32) -> bool {
	tag: u32
	rights: u64
	if ees_acl_tag(first, &tag) != 0 || ees_acl_permissions(first, &rights) != 0 do return false
	subject := ees_acl_qualifier(first)
	if subject == nil do return false
	uuid := subject^
	if !ees_acl_singleton_entry(tag, rights, uuid, ees_acl_free(subject)) do return false

	second: rawptr
	errno^ = 0
	status := ees_acl_entry(acl, EES_ACL_NEXT, &second)
	if !ees_acl_end(status, posix.errno(), second) do return false

	image: Ees_Acl_External
	size := ees_acl_size(acl)
	if size != size_of(image) do return false
	written := ees_acl_export(&image, acl, size)
	return ees_acl_singleton_image(image, written)
}

@(private)
ees_acl_before_release :: proc(acl: rawptr, inspect_singleton: bool, errno: ^i32) -> Ees_Acl_Kind {
	first: rawptr
	errno^ = 0
	status := ees_acl_entry(acl, EES_ACL_FIRST, &first)
	why := posix.errno()
	if ees_acl_end(status, why, first) do return .Absent
	if status == 0 && first != nil && inspect_singleton && ees_acl_singleton(acl, first, errno) do return .Delete_Deny
	return .Unsafe
}

// Neither the owned ACL nor borrowed entries outlive this observation.
@(private)
ees_acl_read :: proc(fd: i32, inspect_singleton: bool) -> Ees_Acl_Kind {
	errno := ees_acl_errno()
	errno^ = 0
	acl := ees_acl_get(fd, EES_ACL_TYPE_EXTENDED)
	if acl == nil do return .Absent if posix.errno() == .ENOENT else .Unsafe
	observed := ees_acl_before_release(acl, inspect_singleton, errno)
	return ees_acl_after_release(observed, ees_acl_free(acl))
}

@(private)
ees_acl_after_release :: proc(observed: Ees_Acl_Kind, status: i32) -> Ees_Acl_Kind {
	return observed if status == 0 else .Unsafe
}

ees_remote_no_acl :: proc(fd: i32) -> bool {
	return ees_acl_read(fd, false) == .Absent
}
