package runstore

// Darwin reports ENOENT for a descriptor with no extended ACL. Any ACL,
// including a deny-only ACL, is conservatively rejected; an error other than
// absence is never treated as evidence of privacy.
foreign import acl_libc "system:c"
foreign acl_libc {
 @(link_name="acl_get_fd_np") acl_get_fd_extended :: proc "c" (fd: i32, kind: i32) -> rawptr ---
 @(link_name="acl_free") acl_free_native :: proc "c" (acl: rawptr) -> i32 ---
}

@(private)
fd_acl_private :: proc "contextless" (fd: i32) -> bool {
 if fd < 0 {return false}
 for attempt in 0..=16 {
  acl := acl_get_fd_extended(fd, 0x100) // ACL_TYPE_EXTENDED
  if acl != nil {
   acl_free_native(acl)
   return false
  }
  error := io_errno()^
  if error == 2 {return true} // ENOENT: no extended ACL
  if error != 4 || attempt == 16 {return false}
 }
 return false
}
