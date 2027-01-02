package runstore

// Revalidate both the descriptor and its no-follow directory entry. This is
// only a point-in-time check; the private namespace and lock remain required.
// No caller may treat this helper alone as ownership or commit authority.
@(private)
private_named_binding :: proc "contextless" (dir, fd: i32, name: cstring, kind: Entry_Kind, device: u64, uid: u32) -> bool {
 return named_binding_reason(dir, fd, name, kind, device, uid) == .None
}

@(private)
private_named_binding_size :: proc "contextless" (dir, fd: i32, name: cstring, kind: Entry_Kind, device: u64, uid: u32, size: u64) -> bool {
 if !private_named_binding(dir, fd, name, kind, device, uid) {return false}
 opened, ok := fd_metadata(fd)
 named, found := named_metadata(dir, name)
 return ok && found && same_inode(opened, named) && private_metadata(opened, kind, device, uid, fd_acl_private(fd)) && private_metadata(named, kind, device, uid, true) && opened.size == size && named.size == size
}

// Distinguish a pre-existing policy violation (extended ACL, wrong mode or
// case-spelling) and a transient descriptor failure from an actual loss of
// the pinned name binding. Only the last revokes a live owner; callers at
// initial open boundaries must act on this reason instead of a bare bool.
@(private)
named_binding_reason :: proc "contextless" (dir, fd: i32, name: cstring, kind: Entry_Kind, device: u64, uid: u32) -> Reason {
 if dir < 0 || fd < 0 || name == nil {return .Invalid}
 expected := string(name)
 if len(expected) == 0 {return .Invalid}
 if !verified_basename(fd, expected) {return .Policy}
 opened, ok := fd_metadata(fd)
 if !ok {return .IO}
 if !private_metadata(opened, kind, device, uid, fd_acl_private(fd)) {return .Policy}
 named, found := named_metadata(dir, name)
 if !found {return .Ownership_Lost}
 if !same_inode(named, opened) {return .Ownership_Lost}
 // The ACL belongs to the matching inode. Check both metadata snapshots so a
 // mode, link-count or size change between the two observations fails closed.
 if !private_metadata(named, kind, device, uid, true) {return .Policy}
 return .None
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
