#+test
package runstore

import "core:testing"
import rs "../runstate"

@(private, thread_local) initial_data: [HEADER_BYTES+SEAL_BYTES]u8
@(private, thread_local) initial_limit: int
@(private, thread_local) initial_corrupt: bool
@(private)
initial_transfer :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 if offset < 0 || offset >= i64(initial_limit) {return 0, false}
 n := min(len(data), min(7, initial_limit-int(offset)))
 if write {copy(initial_data[int(offset):int(offset)+n], data[:n])} else {
  copy(data[:n], initial_data[int(offset):int(offset)+n])
  if initial_corrupt && offset == 0 {data[0] ~= 1}
 }
 return n, false
}

@(test)
stage_initial_checks_short_transfers_and_readback :: proc(t: ^testing.T) {
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 initial_data = {}; initial_limit = len(initial_data); initial_corrupt = false
 summary, reason := stage_initial(0, h, initial_transfer)
 testing.expect(t, reason == .None && summary.revision == 1 && summary.identity == h.identity)
 _, actual, valid := validate_image_envelope(initial_data[:], 1, summary.digest)
 testing.expect(t, valid && actual == summary)
 initial_limit = HEADER_BYTES+10
 _, reason = stage_initial(0, h, initial_transfer)
 testing.expect_value(t, reason, Reason.IO)
 initial_limit = len(initial_data); initial_corrupt = true
 _, reason = stage_initial(0, h, initial_transfer)
 testing.expect_value(t, reason, Reason.Corrupt)
 initial_corrupt = false
 h.identity.run_id = 0
 _, reason = stage_initial(0, h, initial_transfer)
 testing.expect_value(t, reason, Reason.Invalid)
}
