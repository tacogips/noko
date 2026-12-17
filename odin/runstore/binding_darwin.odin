package runstore

// Revalidate both the descriptor and its no-follow directory entry. This is
// only a point-in-time check; the private namespace and lock remain required.
// No caller may treat this helper alone as ownership or commit authority.
@(private)
private_named_binding :: proc "contextless" (dir, fd: i32, name: cstring, kind: Entry_Kind, device: u64, uid: u32) -> bool {
 if dir < 0 || fd < 0 || name == nil {return false}
 expected := string(name)
 if len(expected) == 0 || !verified_basename(fd, expected) {return false}
 opened, ok := fd_metadata(fd)
 if !ok || !private_metadata(opened, kind, device, uid, fd_acl_private(fd)) {return false}
 named, found := named_metadata(dir, name)
 if !found || !same_inode(named, opened) {return false}
 // The ACL belongs to the matching inode. Check both metadata snapshots so a
 // mode, link-count or size change between the two observations fails closed.
 return private_metadata(named, kind, device, uid, true)
}

// The caller owns both descriptors and must close the lock descriptor on every
// failure. Only an already opened, private, bound lock may reach flock. The
// second validation detects replacement while acquiring the advisory lock.
@(private)
lock_bound_entry :: proc "contextless" (dir, fd: i32, device: u64, uid: u32) -> Reason {
 if !private_named_binding(dir, fd, "owner.lock", .Lock, device, uid) {return .Policy}
 result := try_lock(fd, native_lock_attempt)
 if result != .None {return result}
 if !private_named_binding(dir, fd, "owner.lock", .Lock, device, uid) {return .Ownership_Lost}
 return .None
}
