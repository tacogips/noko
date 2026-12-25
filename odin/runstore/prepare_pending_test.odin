#+test
package runstore

import rs "../runstate"
import "core:sys/posix"
import "core:testing"

@(test)
pending_candidate_must_match_complete_image :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','p','r','p','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "pending", {})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 fd, reason := create_pending(i32(dir), meta.device, meta.uid)
 if !testing.expect(t, reason == .None) {return}
 defer posix.close(posix.FD(fd))
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 summary, staged := stage_initial(fd, h, native_transfer)
 testing.expect(t, staged == .None)
 testing.expect_value(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, summary), Reason.None)
 wrong := summary
 wrong.digest[0] ~= 1
 testing.expect_value(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, wrong), Reason.Corrupt)
 // A valid expected summary must not authorize a damaged staged image.
 // Restore the original byte and require the same candidate to pass again.
 original: [1]u8
 if !testing.expect(t, io_pread(fd, &original[0], 1, 0) == 1) {return}
 damaged := original
 damaged[0] ~= 1
 if !testing.expect(t, io_pwrite(fd, &damaged[0], 1, 0) == 1) {return}
 testing.expect_value(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, summary), Reason.Corrupt)
 if !testing.expect(t, io_pwrite(fd, &original[0], 1, 0) == 1) {return}
 testing.expect_value(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, summary), Reason.None)
 extra := [1]u8{1}
 testing.expect(t, io_pwrite(fd, &extra[0], 1, HEADER_BYTES+SEAL_BYTES) == 1)
 testing.expect_value(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, summary), Reason.Corrupt)
}

@(test)
pending_preparation_rejects_replaced_name :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','p','r','n','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "pending", {})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 fd, reason := create_pending(i32(dir), meta.device, meta.uid)
 if !testing.expect(t, reason == .None) {return}
 defer posix.close(posix.FD(fd))
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 summary, staged := stage_initial(fd, h, native_transfer)
 if !testing.expect(t, staged == .None) {return}
 testing.expect_value(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, summary), Reason.None)
 if !testing.expect(t, posix.unlinkat(dir, "pending", {}) == .OK) {return}
 if !testing.expect(t, posix.symlinkat("missing", dir, "pending") == .OK) {return}
 testing.expect_value(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, summary), Reason.Ownership_Lost)
 // Refusal must leave the pinned candidate intact.
 header, actual, valid := validate_stream_envelope(fd, HEADER_BYTES+SEAL_BYTES, 0, {}, native_transfer)
 testing.expect(t, valid && header == h && actual == summary)
}

@(test)
pending_preparation_rejects_distinct_regular_replacement :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','p','r','r','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "pending", {})
 defer posix.unlinkat(dir, "held", {})
 meta, ok := fd_metadata(i32(dir))
 if !testing.expect(t, ok) {return}
 fd, reason := create_pending(i32(dir), meta.device, meta.uid)
 if !testing.expect(t, reason == .None) {return}
 defer posix.close(posix.FD(fd))
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 summary, staged := stage_initial(fd, h, native_transfer)
 if !testing.expect(t, staged == .None) {return}
 if !testing.expect(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, summary) == .None) {return}
 if !testing.expect(t, posix.renameat(dir, "pending", dir, "held") == .OK) {return}
 replacement, replacement_reason := create_pending(i32(dir), meta.device, meta.uid)
 if !testing.expect(t, replacement_reason == .None) {return}
 defer posix.close(posix.FD(replacement))
 other_summary, other_staged := stage_initial(replacement, h, native_transfer)
 if !testing.expect(t, other_staged == .None && other_summary == summary) {return}
 testing.expect_value(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, summary), Reason.Ownership_Lost)
 header, actual, valid := validate_stream_envelope(fd, HEADER_BYTES+SEAL_BYTES, 0, {}, native_transfer)
 testing.expect(t, valid && header == h && actual == summary)
 if !testing.expect(t, posix.unlinkat(dir, "pending", {}) == .OK) {return}
 if !testing.expect(t, posix.renameat(dir, "held", dir, "pending") == .OK) {return}
 testing.expect_value(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, summary), Reason.None)
}
