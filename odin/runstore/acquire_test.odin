package runstore

import "core:sys/posix"
import "core:testing"
import rs "../runstate"

// Separate open descriptions exercise the actual nonblocking flock boundary.
@(test)
bound_lock_excludes_second_description :: proc(t: ^testing.T) {
 // Use a private directory; fixed owner.lock is created only inside it.
 dir_path := [19]u8{'.','r','a','v','e','n','/','l','o','c','k','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&dir_path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&dir_path[0]))
 dir := posix.open(cstring(&dir_path[0]), {}, {})
 testing.expect(t, dir >= 0)
 if dir < 0 {return}
 defer posix.close(dir)
 // Use openat via libc so the test follows the same pinned directory capability.
 first := posix.openat(dir, "owner.lock", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 testing.expect(t, first >= 0)
 if first < 0 {return}
 defer posix.close(posix.FD(first))
 defer posix.unlinkat(dir, "owner.lock", {})
 second := posix.openat(dir, "owner.lock", {.RDWR})
 testing.expect(t, second >= 0)
 if second < 0 {return}
 defer posix.close(posix.FD(second))
 meta, ok := fd_metadata(i32(first))
 testing.expect(t, ok)
 testing.expect(t, lock_bound_entry(i32(dir), i32(first), meta.device, meta.uid) == .None)
 testing.expect(t, lock_bound_entry(i32(dir), i32(second), meta.device, meta.uid) == .Busy)
}

// A stale open descriptor must not lock a replacement inode, and closing the
// winning descriptor must release its advisory lock for another contender.
@(test)
bound_lock_rejects_replaced_name_and_releases_on_close :: proc(t: ^testing.T) {
 dir_path := [19]u8{'.','r','a','v','e','n','/','l','c','k','2','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&dir_path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&dir_path[0]))
 dir := posix.open(cstring(&dir_path[0]), {}, {})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 old := posix.openat(dir, "owner.lock", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if old < 0 {testing.expect(t, false); return}
 defer posix.close(posix.FD(old))
 defer posix.unlinkat(dir, "owner.lock", {})
 meta, ok := fd_metadata(i32(old))
 if !ok {testing.expect(t, false); return}
 testing.expect(t, posix.unlinkat(dir, "owner.lock", {}) == .OK)
 winner := posix.openat(dir, "owner.lock", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if winner < 0 {testing.expect(t, false); return}
 contender := posix.openat(dir, "owner.lock", {.RDWR})
 if contender < 0 {posix.close(posix.FD(winner)); testing.expect(t, false); return}
 defer posix.close(posix.FD(contender))
 testing.expect(t, lock_bound_entry(i32(dir), i32(old), meta.device, meta.uid) == .Policy)
 testing.expect(t, lock_bound_entry(i32(dir), i32(winner), meta.device, meta.uid) == .None)
 testing.expect(t, lock_bound_entry(i32(dir), i32(contender), meta.device, meta.uid) == .Busy)
 testing.expect(t, posix.close(posix.FD(winner)) == .OK)
 testing.expect(t, lock_bound_entry(i32(dir), i32(contender), meta.device, meta.uid) == .None)
}


@(test)
open_lock_creates_reopens_and_rejects_symlink :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','o','p','n','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {}, {})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "owner.lock", {})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 fd, created, reason := open_lock_entry(i32(dir), meta.device, meta.uid)
 testing.expect(t, reason == .None && created && fd >= 0)
 if fd < 0 {return}
 posix.close(posix.FD(fd))
 fd, created, reason = open_lock_entry(i32(dir), meta.device, meta.uid)
 testing.expect(t, reason == .None && !created && fd >= 0)
 if fd >= 0 {posix.close(posix.FD(fd))}
 testing.expect(t, posix.unlinkat(dir, "owner.lock", {}) == .OK)
 testing.expect(t, posix.symlinkat("missing", dir, "owner.lock") == .OK)
 fd, _, reason = open_lock_entry(i32(dir), meta.device, meta.uid)
 testing.expect(t, fd < 0 && reason == .Policy)
}

// Unsafe existing lock entries must remain untouched and never yield a handle.
@(test)
open_lock_rejects_unsafe_existing_file :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','o','p','2','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {}, {})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "owner.lock", {})
 defer posix.unlinkat(dir, "alias", {})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 file := posix.openat(dir, "owner.lock", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if file < 0 {testing.expect(t, false); return}
 defer posix.close(file)
 testing.expect(t, posix.fchmod(file, transmute(posix.mode_t)u16(0o644)) == .OK)
 fd, _, reason := open_lock_entry(i32(dir), meta.device, meta.uid)
 testing.expect(t, fd < 0 && reason == .Policy)
 if fd >= 0 {posix.close(posix.FD(fd))}
 testing.expect(t, posix.fchmod(file, transmute(posix.mode_t)u16(0o600)) == .OK)
 testing.expect(t, posix.ftruncate(file, 1) == .OK)
 fd, _, reason = open_lock_entry(i32(dir), meta.device, meta.uid)
 testing.expect(t, fd < 0 && reason == .Policy)
 if fd >= 0 {posix.close(posix.FD(fd))}
 snapshot, valid := fd_metadata(i32(file))
 testing.expect(t, valid && snapshot.size == 1)
 testing.expect(t, posix.ftruncate(file, 0) == .OK)
 testing.expect(t, posix.linkat(dir, "owner.lock", dir, "alias", {}) == .OK)
 fd, _, reason = open_lock_entry(i32(dir), meta.device, meta.uid)
 testing.expect(t, fd < 0 && reason == .Policy)
 if fd >= 0 {posix.close(posix.FD(fd))}
 testing.expect(t, posix.unlinkat(dir, "alias", {}) == .OK)
 created: bool
 fd, created, reason = open_lock_entry(i32(dir), meta.device, meta.uid)
 testing.expect(t, fd >= 0 && !created && reason == .None)
 if fd >= 0 {posix.close(posix.FD(fd))}
}

@(test)
acquire_pins_identity_and_releases_ownership :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','a','c','q','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "owner.lock", {})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 first, second: Owner
 _, bad := acquire(&first, i32(dir), meta.device, meta.inode + 1)
 testing.expect(t, bad.reason == .Policy && first == (Owner{}))
 token, acquired := acquire(&first, i32(dir), meta.device, meta.inode)
 if !testing.expect(t, acquired.reason == .None && token != 0) {return}
 _, busy := acquire(&second, i32(dir), meta.device, meta.inode)
 testing.expect(t, busy.reason == .Busy && second == (Owner{}))
 testing.expect(t, close(&first, token+1).reason == .Ownership_Lost)
 testing.expect(t, close(&first, token).reason == .None)
 testing.expect(t, close(&first, token).reason == .Ownership_Lost)
 next, reopened := acquire(&second, i32(dir), meta.device, meta.inode)
 testing.expect(t, reopened.reason == .None && next > token)
 if reopened.reason == .None {testing.expect(t, close(&second, next).reason == .None)}
}

// Acquisition must reject unsafe root and lock metadata without retaining ownership.
@(test)
acquire_rejects_unsafe_root_and_symlink_lock :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','a','c','3','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "owner.lock", {})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 owner: Owner
 testing.expect(t, posix.fchmod(dir, transmute(posix.mode_t)u16(0o755)) == .OK)
 token, denied := acquire(&owner, i32(dir), meta.device, meta.inode)
 testing.expect(t, token == 0 && denied.reason == .Policy && owner == (Owner{}))
 testing.expect(t, posix.fchmod(dir, transmute(posix.mode_t)u16(0o700)) == .OK)
 testing.expect(t, posix.symlinkat("missing", dir, "owner.lock") == .OK)
 token, denied = acquire(&owner, i32(dir), meta.device, meta.inode)
 testing.expect(t, token == 0 && denied.reason == .Policy && owner == (Owner{}))
 testing.expect(t, posix.unlinkat(dir, "owner.lock", {}) == .OK)
 token, denied = acquire(&owner, i32(dir), meta.device, meta.inode)
 testing.expect(t, token != 0 && denied.reason == .None)
 if denied.reason == .None {testing.expect(t, close(&owner, token).reason == .None)}
}

@(test)
owner_binding_loss_poisoned_but_closable :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','a','c','4','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "owner.lock", {})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 owner: Owner
 token, status := acquire(&owner, i32(dir), meta.device, meta.inode)
 if !testing.expect(t, status.reason == .None) {return}
 testing.expect(t, validate_owner_binding(&owner, token) == .None)
 testing.expect(t, posix.unlinkat(dir, "owner.lock", {}) == .OK)
 replacement := posix.openat(dir, "owner.lock", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if replacement >= 0 {posix.close(replacement)}
 testing.expect(t, replacement >= 0)
 testing.expect(t, validate_owner_binding(&owner, token) == .Ownership_Lost && owner.poisoned)
 testing.expect(t, validate_owner_binding(&owner, token) == .Ownership_Lost)
 testing.expect(t, close(&owner, token).reason == .None)
 testing.expect(t, close(&owner, token).reason == .Ownership_Lost)
}

// Restoring root permissions cannot revive a cursor after ownership was lost.
@(test)
owner_root_privacy_loss_revokes_cursor_permanently :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','a','c','5','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "owner.lock", {})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 owner: Owner
 token, status := acquire(&owner, i32(dir), meta.device, meta.inode)
 if !testing.expect(t, status.reason == .None) {return}
 defer close(&owner, token)
 workspace: rs.Workspace
 workspace.revision = 1
 summary := Summary{identity = workspace.header.identity, revision = 1}
 stamp, reason := install_cursor(&owner, token, i32(posix.getpid()), &workspace, summary)
 if !testing.expect(t, reason == .None) {return}
 testing.expect(t, cursor_valid(&owner, token, i32(posix.getpid()), stamp, &workspace))
 testing.expect(t, posix.fchmod(dir, transmute(posix.mode_t)u16(0o755)) == .OK)
 testing.expect(t, validate_owner_binding(&owner, token) == .Ownership_Lost)
 testing.expect(t, owner.poisoned && owner.workspace == nil && owner.active_stamp == (Stamp{}))
 testing.expect(t, posix.fchmod(dir, transmute(posix.mode_t)u16(0o700)) == .OK)
 testing.expect(t, validate_owner_binding(&owner, token) == .Ownership_Lost)
 testing.expect(t, !cursor_valid(&owner, token, i32(posix.getpid()), stamp, &workspace))
 testing.expect(t, close(&owner, token).reason == .None)
 testing.expect(t, close(&owner, token).reason == .Ownership_Lost)
}

// The child drops inherited ownership without unlocking the parent.
@(test)
acquire_contends_across_processes :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','a','c','6','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "owner.lock", {})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 owner: Owner
 token, status := acquire(&owner, i32(dir), meta.device, meta.inode)
 if !testing.expect(t, status.reason == .None) {return}
 child := posix.fork()
 if child == 0 {
  if close(&owner, token).reason != .Ownership_Lost {posix._exit(1)}
  contender: Owner
  _, busy := acquire(&contender, i32(dir), meta.device, meta.inode)
  if busy.reason != .Busy || contender != (Owner{}) {posix._exit(2)}
  posix._exit(0)
 }
 if child < 0 {close(&owner, token); testing.expect(t, false); return}
 child_status: i32
 waited := posix.waitpid(child, &child_status, {})
 testing.expect(t, waited == child && posix.WIFEXITED(child_status) && posix.WEXITSTATUS(child_status) == 0)
 testing.expect(t, validate_owner_binding(&owner, token) == .None)
 testing.expect(t, close(&owner, token).reason == .None)
 child = posix.fork()
 if child == 0 {
  contender: Owner
  next, acquired := acquire(&contender, i32(dir), meta.device, meta.inode)
  if acquired.reason != .None || next == 0 {posix._exit(3)}
  if close(&contender, next).reason != .None {posix._exit(4)}
  posix._exit(0)
 }
 if child < 0 {testing.expect(t, false); return}
 waited = posix.waitpid(child, &child_status, {})
 testing.expect(t, waited == child && posix.WIFEXITED(child_status) && posix.WEXITSTATUS(child_status) == 0)
}
