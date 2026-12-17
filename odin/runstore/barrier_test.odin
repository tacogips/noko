package runstore

import "core:sys/posix"
import "core:testing"

@(test)
selected_barrier_requires_live_descriptors :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','s','y','n','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if !testing.expect(t, dir >= 0) {return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "journal", {})
 file := posix.openat(dir, "journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, file >= 0) {return}
 defer posix.close(file)
 testing.expect_value(t, sync_selected(-1, i32(dir)), Reason.Invalid)
 testing.expect_value(t, sync_selected(i32(file), -1), Reason.Invalid)
 testing.expect_value(t, sync_selected(i32(file), i32(dir)), Reason.None)
 stale_file := posix.openat(dir, "journal", {.RDWR})
 if !testing.expect(t, stale_file >= 0) {return}
 posix.close(stale_file)
 testing.expect_value(t, sync_selected(i32(stale_file), i32(dir)), Reason.IO)
 stale_dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if !testing.expect(t, stale_dir >= 0) {return}
 posix.close(stale_dir)
 testing.expect_value(t, sync_selected(i32(file), i32(stale_dir)), Reason.IO)
 testing.expect_value(t, sync_selected(i32(file), i32(dir)), Reason.None)
}
