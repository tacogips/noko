package runstore

import "core:testing"
import "core:sys/posix"

@(test)
native_acl_absence_and_invalid_descriptor :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','a','c','l','-','X','X','X','X','X','X',0}
 fd := posix.mkstemp(cstring(&path[0]))
 testing.expect(t, fd >= 0)
 if fd < 0 {return}
 defer posix.unlink(cstring(&path[0]))
 testing.expect(t, fd_acl_private(i32(fd)))
 posix.close(fd)
 testing.expect(t, !fd_acl_private(i32(fd)))
 testing.expect(t, !fd_acl_private(-1))
}

foreign import acl_test_libc "system:c"
foreign acl_test_libc {
 acl_init :: proc "c" (count: i32) -> rawptr ---
 acl_create_entry :: proc "c" (acl: ^rawptr, entry: ^rawptr) -> i32 ---
 acl_set_tag_type :: proc "c" (entry: rawptr, tag: i32) -> i32 ---
 acl_set_qualifier :: proc "c" (entry: rawptr, qualifier: rawptr) -> i32 ---
 acl_get_permset :: proc "c" (entry: rawptr, perms: ^rawptr) -> i32 ---
 acl_add_perm :: proc "c" (perms: rawptr, permission: i32) -> i32 ---
 acl_set_fd_np :: proc "c" (fd: i32, acl: rawptr, kind: i32) -> i32 ---
 mbr_uid_to_uuid :: proc "c" (uid: u32, uuid: ^[16]u8) -> i32 ---
}

@(test)
native_extended_acl_is_rejected :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','a','c','l','-','X','X','X','X','X','X',0}
 fd := posix.mkstemp(cstring(&path[0]))
 testing.expect(t, fd >= 0)
 if fd < 0 {return}
 defer posix.unlink(cstring(&path[0]))
 defer posix.close(fd)
 testing.expect(t, fd_acl_private(i32(fd)))
 acl := acl_init(1)
 testing.expect(t, acl != nil)
 if acl == nil {return}
 defer acl_free_native(acl)
 entry: rawptr
 if !testing.expect(t, acl_create_entry(&acl, &entry) == 0) {return}
 if !testing.expect(t, acl_set_tag_type(entry, 1) == 0) {return}
 uuid: [16]u8
 if !testing.expect(t, mbr_uid_to_uuid(u32(posix.getuid()), &uuid) == 0) {return}
 if !testing.expect(t, acl_set_qualifier(entry, &uuid) == 0) {return}
 perms: rawptr
 if !testing.expect(t, acl_get_permset(entry, &perms) == 0) {return}
 if !testing.expect(t, acl_add_perm(perms, 2) == 0) {return}
 if !testing.expect(t, acl_set_fd_np(i32(fd), acl, 0x100) == 0) {return}
 testing.expect(t, !fd_acl_private(i32(fd)))
}
