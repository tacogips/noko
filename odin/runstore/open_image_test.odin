#+test
package runstore

import "core:sys/posix"
import "core:testing"

@(test)
selected_image_rejects_missing_symlink_and_wrong_permissions :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','i','m','g','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "journal", {})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 fd, reason := open_selected_image(i32(dir), meta.device, meta.uid)
 testing.expect(t, fd == -1 && reason == .Incomplete)
 testing.expect(t, posix.symlinkat("missing", dir, "journal") == .OK)
 fd, reason = open_selected_image(i32(dir), meta.device, meta.uid)
 testing.expect(t, fd == -1 && reason == .Policy)
 testing.expect(t, posix.unlinkat(dir, "journal", {}) == .OK)
 created := posix.openat(dir, "journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, created >= 0) {return}
 defer posix.close(created)
 fd, reason = open_selected_image(i32(dir), meta.device, meta.uid)
 testing.expect(t, fd >= 0 && reason == .None)
 if fd >= 0 {posix.close(posix.FD(fd))}
 testing.expect(t, posix.fchmod(created, transmute(posix.mode_t)u16(0o644)) == .OK)
 fd, reason = open_selected_image(i32(dir), meta.device, meta.uid)
 testing.expect(t, fd == -1 && reason == .Policy)
}

@(test)
selected_image_rejects_hard_links_and_oversize_then_recovers :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','i','m','t','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "journal", {})
 defer posix.unlinkat(dir, "alias", {})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 file := posix.openat(dir, "journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, file >= 0) {return}
 defer posix.close(file)
 testing.expect(t, posix.linkat(dir, "journal", dir, "alias", {}) == .OK)
 fd, reason := open_selected_image(i32(dir), meta.device, meta.uid)
 testing.expect(t, fd == -1 && reason == .Policy)
 testing.expect(t, posix.unlinkat(dir, "alias", {}) == .OK)
 testing.expect(t, posix.ftruncate(file, posix.off_t(MAX_IMAGE_BYTES + 1)) == .OK)
 fd, reason = open_selected_image(i32(dir), meta.device, meta.uid)
 testing.expect(t, fd == -1 && reason == .Policy)
 testing.expect(t, posix.ftruncate(file, 0) == .OK)
 fd, reason = open_selected_image(i32(dir), meta.device, meta.uid)
 testing.expect(t, fd >= 0 && reason == .None)
 if fd >= 0 {posix.close(posix.FD(fd))}
}
