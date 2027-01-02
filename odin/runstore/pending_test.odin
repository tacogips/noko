#+test
package runstore

import "core:sys/posix"
import "core:testing"

@(test)
pending_creation_is_exclusive_and_never_follows_symlinks :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','p','n','d','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "pending", {})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 testing.expect(t, posix.symlinkat("missing", dir, "pending") == .OK)
 fd, reason := create_pending(i32(dir), meta.device, meta.uid)
 testing.expect(t, fd == -1 && reason == .Policy)
 testing.expect(t, posix.unlinkat(dir, "pending", {}) == .OK)
 fd, reason = create_pending(i32(dir), meta.device, meta.uid)
 if !testing.expect(t, fd >= 0 && reason == .None) {return}
 defer posix.close(posix.FD(fd))
 other, collision := create_pending(i32(dir), meta.device, meta.uid)
 testing.expect(t, other == -1 && collision == .Policy)
}

@(test)
pending_collision_preserves_existing_entries :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','p','n','c','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 existing := posix.openat(dir, "pending", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if existing < 0 {testing.expect(t, false); return}
 defer posix.close(existing)
 defer posix.unlinkat(dir, "pending", {})
 contents := [4]u8{1, 2, 3, 4}
 testing.expect(t, io_pwrite(i32(existing), &contents[0], len(contents), 0) == len(contents))
 fd, reason := create_pending(i32(dir), meta.device, meta.uid)
 testing.expect(t, fd == -1 && reason == .Policy)
 actual: [4]u8
 testing.expect(t, io_pread(i32(existing), &actual[0], len(actual), 0) == len(actual))
 testing.expect(t, actual == contents)
 testing.expect(t, posix.unlinkat(dir, "pending", {}) == .OK)
 testing.expect(t, posix.mkdirat(dir, "pending", transmute(posix.mode_t)u16(0o700)) == .OK)
 fd, reason = create_pending(i32(dir), meta.device, meta.uid)
 testing.expect(t, fd == -1 && reason == .Policy)
 testing.expect(t, posix.unlinkat(dir, "pending", {.REMOVEDIR}) == .OK)
}

@(test)
pending_reopen_rejects_lost_binding :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','p','n','r','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 fd, reason := reopen_pending(i32(dir))
 testing.expect(t, fd == -1 && reason == .Ownership_Lost)
 testing.expect(t, posix.symlinkat("missing", dir, "pending") == .OK)
 defer posix.unlinkat(dir, "pending", {})
 fd, reason = reopen_pending(i32(dir))
 testing.expect(t, fd == -1 && reason == .Ownership_Lost)
}

// A valid candidate can be reopened; an invalid directory descriptor is an
// I/O error rather than evidence that the candidate lost its name binding.
@(test)
pending_reopen_distinguishes_success_and_io :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','p','n','i','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "pending", {})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 original, reason := create_pending(i32(dir), meta.device, meta.uid)
 if !testing.expect(t, original >= 0 && reason == .None) {return}
 defer posix.close(posix.FD(original))
 contents := [4]u8{4, 3, 2, 1}
 testing.expect(t, io_pwrite(original, &contents[0], len(contents), 0) == len(contents))
 reopened, reopen_reason := reopen_pending(i32(dir))
 if testing.expect(t, reopened >= 0 && reopen_reason == .None) {
  defer posix.close(posix.FD(reopened))
  actual: [4]u8
  testing.expect(t, io_pread(reopened, &actual[0], len(actual), 0) == len(actual))
  testing.expect(t, actual == contents)
 }
 failed, failure_reason := reopen_pending(-1)
 testing.expect(t, failed == -1 && failure_reason == .IO)
}
