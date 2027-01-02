#+test
package runstore

import "core:sys/posix"
import "core:testing"

// A named pipe must be rejected without waiting for a writer or consuming it.
@(test)
open_reservation_rejects_fifo_and_preserves_owner :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','r','s','f','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "owner.lock", {})
 defer posix.unlinkat(dir, "000000000000002a", {})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 owner: Owner
 token, acquired := acquire(&owner, i32(dir), meta.device, meta.inode)
 if !testing.expect(t, acquired.reason == .None) {return}
 defer close(&owner, token)
 if !testing.expect(t, posix.mkfifoat(dir, "000000000000002a", transmute(posix.mode_t)u16(0o600)) == .OK) {return}
 before, exists := named_metadata(i32(dir), "000000000000002a")
 if !testing.expect(t, exists) {return}
 fd, result := open_run_directory(&owner, token, 42)
 if fd >= 0 {posix.close(posix.FD(fd))}
 testing.expect(t, fd == -1 && result.reason == .Policy)
 after, retained := named_metadata(i32(dir), "000000000000002a")
 testing.expect(t, retained && same_inode(before, after))
 testing.expect(t, validate_owner_binding(&owner, token) == .None)
}

@(test)
reservation_fences_existing_and_requires_owner :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','r','s','v','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "owner.lock", {})
 defer posix.unlinkat(dir, "000000000000002a", {.REMOVEDIR})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 owner: Owner
 token, status := acquire(&owner, i32(dir), meta.device, meta.inode)
 if !testing.expect(t, status.reason == .None) {return}
 defer close(&owner, token)
 fd, result := reserve_directory(&owner, token, 0)
 testing.expect(t, fd == -1 && result.reason == .Invalid)
 fd, result = reserve_directory(&owner, token + 1, 42)
 testing.expect(t, fd == -1 && result.reason == .Ownership_Lost)
 fd, result = reserve_directory(&owner, token, 42)
 testing.expect(t, fd >= 0 && result.reason == .None)
 if fd >= 0 {posix.close(posix.FD(fd))}
 fd, result = reserve_directory(&owner, token, 42)
 testing.expect(t, fd == -1 && result.reason == .Stale)
}

// An empty reservation survives owner turnover and fences reuse by the next owner.
@(test)
reservation_survives_owner_reacquisition :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','r','s','2','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "owner.lock", {})
 defer posix.unlinkat(dir, "000000000000002a", {.REMOVEDIR})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 first: Owner
 token, status := acquire(&first, i32(dir), meta.device, meta.inode)
 if !testing.expect(t, status.reason == .None) {return}
 fd, reserved := reserve_directory(&first, token, 42)
 if fd >= 0 {posix.close(posix.FD(fd))}
 testing.expect(t, fd >= 0 && reserved.reason == .None)
 testing.expect(t, close(&first, token).reason == .None)
 second: Owner
 next, reopened := acquire(&second, i32(dir), meta.device, meta.inode)
 if !testing.expect(t, reopened.reason == .None) {return}
 defer close(&second, next)
 conflict: Status
 fd, conflict = reserve_directory(&second, next, 42)
 if fd >= 0 {posix.close(posix.FD(fd))}
 testing.expect(t, fd == -1 && conflict.reason == .Stale)
 entry, exists := named_metadata(i32(dir), "000000000000002a")
 testing.expect(t, exists && private_metadata(entry, .Directory, meta.device, meta.uid, true))
}

@(test)
open_reservation_rejects_missing_and_symlink :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','r','s','3','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "owner.lock", {})
 defer posix.unlinkat(dir, "000000000000002a", {.REMOVEDIR})
 defer posix.unlinkat(dir, "000000000000002b", {})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 owner: Owner
 token, status := acquire(&owner, i32(dir), meta.device, meta.inode)
 if !testing.expect(t, status.reason == .None) {return}
 defer close(&owner, token)
 fd, result := open_run_directory(&owner, token, 42)
 testing.expect(t, fd == -1 && result.reason == .Missing)
 fd, result = reserve_directory(&owner, token, 42)
 if fd >= 0 {posix.close(posix.FD(fd))}
 testing.expect(t, result.reason == .None)
 fd, result = open_run_directory(&owner, token, 42)
 testing.expect(t, fd >= 0 && result.reason == .None)
 if fd >= 0 {posix.close(posix.FD(fd))}
 testing.expect(t, posix.symlinkat("000000000000002a", dir, "000000000000002b") == .OK)
 fd, result = open_run_directory(&owner, token, 43)
 testing.expect(t, fd == -1 && result.reason == .Policy)
 fd, result = open_run_directory(&owner, token + 1, 42)
 testing.expect(t, fd == -1 && result.reason == .Ownership_Lost)
}

// Reopening must reject unsafe reservation entries without changing them.
@(test)
open_reservation_rejects_unsafe_entries_and_recovers :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','r','s','4','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "owner.lock", {})
 defer posix.unlinkat(dir, "000000000000002a", {.REMOVEDIR})
 defer posix.unlinkat(dir, "000000000000002b", {})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 owner: Owner
 token, acquired := acquire(&owner, i32(dir), meta.device, meta.inode)
 if !testing.expect(t, acquired.reason == .None) {return}
 defer close(&owner, token)
 fd, reserved := reserve_directory(&owner, token, 42)
 if !testing.expect(t, fd >= 0 && reserved.reason == .None) {return}
 defer posix.close(posix.FD(fd))
 before, valid := fd_metadata(fd)
 if !testing.expect(t, valid) {return}
 testing.expect(t, posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o755)) == .OK)
 rejected, result := open_run_directory(&owner, token, 42)
 if rejected >= 0 {posix.close(posix.FD(rejected))}
 testing.expect(t, rejected == -1 && result.reason == .Policy)
 testing.expect(t, posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o700)) == .OK)
 reopened: i32
 reopened, result = open_run_directory(&owner, token, 42)
 if reopened >= 0 {
  after, found := fd_metadata(reopened)
  testing.expect(t, found && same_inode(before, after))
  posix.close(posix.FD(reopened))
 }
 testing.expect(t, reopened >= 0 && result.reason == .None)
 file := posix.openat(dir, "000000000000002b", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, file >= 0) {return}
 posix.close(file)
 rejected, result = open_run_directory(&owner, token, 43)
 if rejected >= 0 {posix.close(posix.FD(rejected))}
 testing.expect(t, rejected == -1 && result.reason == .Policy)
 entry, exists := named_metadata(i32(dir), "000000000000002b")
 testing.expect(t, exists && entry.inode != 0)
}
