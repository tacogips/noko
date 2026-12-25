#+test
package runstore
import "core:testing"
import rs "../runstate"
import "core:sys/posix"
@(test)
committed_rejects_invalid_capability :: proc(t: ^testing.T) {
 header, summary, status := committed(-1, 1)
 testing.expect(t, status.reason == .Invalid && status.revision == 0 && header == (rs.Header{}) && summary == (Summary{}))
}

@(test)
committed_rejects_non_directory_run_names :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','c','m','t','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 root := posix.open(cstring(&path[0]), {.DIRECTORY})
 if root < 0 {testing.expect(t, false); return}
 defer posix.close(root)
 name: cstring = "000000000000002a"
 if !testing.expect(t, posix.symlinkat("missing", root, name) == .OK) {return}
 header, summary, status := committed(i32(root), 42)
 testing.expect(t, status.reason == .Policy && status.revision == 0 && header == (rs.Header{}) && summary == (Summary{}))
 posix.unlinkat(root, name, {})
 file := posix.openat(root, name, {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, file >= 0) {return}
 defer posix.unlinkat(root, name, {})
 posix.close(file)
 header, summary, status = committed(i32(root), 42)
 testing.expect(t, status.reason == .Policy && status.revision == 0 && header == (rs.Header{}) && summary == (Summary{}))
 posix.unlinkat(root, name, {})
 if !testing.expect(t, posix.mkfifoat(root, name, transmute(posix.mode_t)u16(0o600)) == .OK) {return}
 header, summary, status = committed(i32(root), 42)
 testing.expect(t, status.reason == .Policy && status.revision == 0 && header == (rs.Header{}) && summary == (Summary{}))
 posix.unlinkat(root, name, {})
 if !testing.expect(t, posix.mkdirat(root, name, transmute(posix.mode_t)u16(0o700)) == .OK) {return}
 defer posix.unlinkat(root, name, {.REMOVEDIR})
 dir := posix.openat(root, name, {.DIRECTORY})
 if !testing.expect(t, dir >= 0) {return}
 defer posix.close(dir)
 if !testing.expect(t, posix.fchmod(dir, transmute(posix.mode_t)u16(0o777)) == .OK) {return}
 header, summary, status = committed(i32(root), 42)
 testing.expect(t, status.reason == .Policy && status.revision == 0 && header == (rs.Header{}) && summary == (Summary{}))
}
