#+test
package runstore

import "core:sys/posix"
import "core:testing"
import rs "../runstate"

@(test)
selected_validation_checks_image_and_checkpoint :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','s','e','l','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if !testing.expect(t, dir >= 0) {return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "journal", {})
 file := posix.openat(dir, "journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, file >= 0) {return}
 defer posix.close(file)
 meta, ok := fd_metadata(i32(dir))
 if !testing.expect(t, ok) {return}
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 10}
 bytes, valid := encode_header(h)
 if !testing.expect(t, valid) {return}
 digest: Digest
 copy(digest[:], bytes[112:])
 seal, _ := encode_seal(1, digest)
 _, written := transfer_all(i32(file), bytes[:], 0, true, native_transfer)
 testing.expect(t, written)
 _, written = transfer_all(i32(file), seal[:], HEADER_BYTES, true, native_transfer)
 testing.expect(t, written)
 got, summary, reason := validate_selected(i32(dir), i32(file), meta.device, meta.uid, 1, digest)
 testing.expect(t, reason == .None && got == h && summary.revision == 1 && summary.digest == digest)
 digest[0] ~= 1
 _, summary, reason = validate_selected(i32(dir), i32(file), meta.device, meta.uid, 1, digest)
 testing.expect(t, reason == .Corrupt && summary.revision == 0)
}

// A damaged selected image must not publish metadata, and restoring the bytes
// must permit the same pinned descriptor to validate again.
@(test)
selected_validation_rejects_corruption_and_removed_name :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','s','e','l','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if !testing.expect(t, dir >= 0) {return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "journal", {})
 file := posix.openat(dir, "journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, file >= 0) {return}
 defer posix.close(file)
 meta, ok := fd_metadata(i32(dir))
 if !testing.expect(t, ok) {return}
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 10}
 bytes, valid := encode_header(h)
 if !testing.expect(t, valid) {return}
 digest: Digest
 copy(digest[:], bytes[112:])
 seal, _ := encode_seal(1, digest)
 _, written := transfer_all(i32(file), bytes[:], 0, true, native_transfer)
 if !testing.expect(t, written) {return}
 _, written = transfer_all(i32(file), seal[:], HEADER_BYTES, true, native_transfer)
 if !testing.expect(t, written) {return}
 bytes[0] ~= 1
 _, written = transfer_all(i32(file), bytes[:], 0, true, native_transfer)
 if !testing.expect(t, written) {return}
 got, summary, reason := validate_selected(i32(dir), i32(file), meta.device, meta.uid, 1, digest)
 testing.expect(t, reason == .Corrupt && got == (rs.Header{}) && summary == (Summary{}))
 bytes[0] ~= 1
 _, written = transfer_all(i32(file), bytes[:], 0, true, native_transfer)
 if !testing.expect(t, written) {return}
 got, summary, reason = validate_selected(i32(dir), i32(file), meta.device, meta.uid, 1, digest)
 testing.expect(t, reason == .None && got == h && summary.revision == 1 && summary.digest == digest)
 // A valid-looking replacement must not authorize the original pinned file.
 if !testing.expect(t, posix.renameat(dir, "journal", dir, "held") == .OK) {return}
 defer posix.unlinkat(dir, "held", {})
 replacement := posix.openat(dir, "journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, replacement >= 0) {return}
 defer posix.close(replacement)
 _, written = transfer_all(i32(replacement), bytes[:], 0, true, native_transfer)
 if !testing.expect(t, written) {return}
 _, written = transfer_all(i32(replacement), seal[:], HEADER_BYTES, true, native_transfer)
 if !testing.expect(t, written) {return}
 got, summary, reason = validate_selected(i32(dir), i32(file), meta.device, meta.uid, 1, digest)
 testing.expect(t, reason == .Ownership_Lost && got == (rs.Header{}) && summary == (Summary{}))
 if !testing.expect(t, posix.unlinkat(dir, "journal", {}) == .OK) {return}
 if !testing.expect(t, posix.renameat(dir, "held", dir, "journal") == .OK) {return}
 got, summary, reason = validate_selected(i32(dir), i32(file), meta.device, meta.uid, 1, digest)
 testing.expect(t, reason == .None && got == h && summary.revision == 1 && summary.digest == digest)
 testing.expect(t, posix.unlinkat(dir, "journal", {}) == {})
 got, summary, reason = validate_selected(i32(dir), i32(file), meta.device, meta.uid, 1, digest)
 testing.expect(t, reason == .Ownership_Lost && got == (rs.Header{}) && summary == (Summary{}))
}
