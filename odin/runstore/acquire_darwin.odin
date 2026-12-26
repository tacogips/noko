package runstore

import "core:sys/posix"

// A successful acquire owns independent descriptors until close. The caller
// supplies a trusted root capability and the identity established by its host.
acquire :: proc(out: ^Owner, trusted_root_fd: i32, device, inode: u64) -> (token: u64, status: Status) {
 return acquire_owner_lock(out, trusted_root_fd, device, inode, true)
}

// The same ownership as acquire, for readers that must not create owner.lock.
// An absent lock is Missing and leaves the root untouched.
acquire_existing :: proc(out: ^Owner, trusted_root_fd: i32, device, inode: u64) -> (token: u64, status: Status) {
 return acquire_owner_lock(out, trusted_root_fd, device, inode, false)
}

@(private)
acquire_owner_lock :: proc(out: ^Owner, trusted_root_fd: i32, device, inode: u64, create: bool) -> (token: u64, status: Status) {
 status.phase = .Acquire
 if out == nil || out^ != (Owner{}) || trusted_root_fd < 0 || inode == 0 {status.reason = .Invalid; return}
 root := sys_openat(posix.FD(trusted_root_fd), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
 if root < 0 {status.reason = .IO; return}
 keep_root := false
 defer if !keep_root {posix.close(root)}
 uid := u32(posix.geteuid())
 meta, ok := fd_metadata(i32(root))
 if !ok {status.reason = .IO; return}
 if meta.inode != inode || !private_metadata(meta, .Directory, device, uid, fd_acl_private(i32(root))) {
  status.reason = .Policy; return
 }
 // Reject non-local storage before taking the lock: only a local volume can
 // be expected to honor rename, fsync and F_FULLFSYNC barriers.
 local, statfs_ok := statfs_local(i32(root))
 if !statfs_ok {status.reason = .IO; return}
 if !local {status.reason = .Unsupported; return}
 lock, created, reason := open_lock_entry(i32(root), device, uid, create)
 if reason != .None {status.reason = reason; return}
 keep_lock := false
 defer if !keep_lock {posix.close(posix.FD(lock))}
 reason = lock_bound_entry(i32(root), lock, device, uid)
 if reason != .None {status.reason = reason; return}
 after, valid := fd_metadata(i32(root))
 if !valid || !same_inode(meta, after) || !private_metadata(after, .Directory, device, uid, fd_acl_private(i32(root))) {
  status.reason = .Ownership_Lost; return
 }
 if created && (posix.fsync(posix.FD(lock)) != .OK || posix.fsync(root) != .OK) {status.reason = .IO; return}
 if !private_named_binding(i32(root), lock, "owner.lock", .Lock, device, uid) {status.reason = .Ownership_Lost; return}
 generation, available := next_generation()
 if !available {status.reason = .Limit; return}
 out^ = Owner{self = out, pid = i32(posix.getpid()), generation = generation, root_fd = i32(root), lock_fd = lock, root_device = device, root_inode = inode, root_uid = uid, live = true}
 keep_root = true
 keep_lock = true
 return generation, status
}

// Recheck the pinned root and the locked name at each future mutation and
// publication boundary. Losing either binding permanently revokes the cursor.
@(private)
validate_owner_binding :: proc(owner: ^Owner, token: u64) -> Reason {
 if !owner_valid(owner, token, i32(posix.getpid())) {return .Ownership_Lost}
 root, ok := fd_metadata(owner.root_fd)
 if !ok || root.inode != owner.root_inode || u32(posix.geteuid()) != owner.root_uid ||
    !private_metadata(root, .Directory, owner.root_device, owner.root_uid, fd_acl_private(owner.root_fd)) ||
    !private_named_binding(owner.root_fd, owner.lock_fd, "owner.lock", .Lock, owner.root_device, owner.root_uid) {
  owner.poisoned = true
  invalidate_cursor(owner)
  return .Ownership_Lost
 }
 return .None
}

// Revoke before closing, and never retry close: a descriptor may be recycled.
close :: proc(owner: ^Owner, token: u64) -> Status {
 status := Status{phase = .Acquire}
 if owner != nil && owner.self == owner && owner.live && owner.pid != i32(posix.getpid()) {
  // A forked child must drop its inherited references without LOCK_UN.
  lock, root := owner.lock_fd, owner.root_fd
  owner.live = false
  invalidate_cursor(owner)
  owner.lock_fd = -1
  owner.root_fd = -1
  posix.close(posix.FD(lock))
  posix.close(posix.FD(root))
  status.reason = .Ownership_Lost
  return status
 }
 // A poisoned owner still owns descriptors and must be closable exactly once.
 if owner == nil || owner.self != owner || !owner.live || owner.pid != i32(posix.getpid()) || token == 0 || owner.generation != token {status.reason = .Ownership_Lost; return status}
 lock, root := owner.lock_fd, owner.root_fd
 owner.live = false
 invalidate_cursor(owner)
 owner.lock_fd = -1
 owner.root_fd = -1
 if !owner_close_fd(owner, lock) {status.reason = .IO}
 if !owner_close_fd(owner, root) {status.reason = .IO}
 // A late close of an earlier publication on this owner.
 if owner.cleanup_failed {status.reason = .IO}
 return status
}
