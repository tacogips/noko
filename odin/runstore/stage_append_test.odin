#+test
package runstore

import "core:testing"
import rs "../runstate"

@(private, thread_local) append_buffers: [2][HEADER_BYTES+FRAME_BYTES+SEAL_BYTES]u8
@(private)
append_transfer :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 if fd < 0 || fd > 1 || offset < 0 || offset >= len(append_buffers[0]) {return 0, false}
 n := min(len(data), min(13, len(append_buffers[0])-int(offset)))
 if write {copy(append_buffers[fd][int(offset):int(offset)+n], data[:n])} else {copy(data[:n], append_buffers[fd][int(offset):int(offset)+n])}
 return n, false
}

@(test)
stage_append_copies_and_checks_predecessor :: proc(t: ^testing.T) {
 append_buffers = {}
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 first, reason := stage_initial(0, h, append_transfer)
 testing.expect_value(t, reason, Reason.None)
 record := rs.Record{identity = h.identity, expected = 1, revision = 2}
 second, result := stage_append(0, 1, HEADER_BYTES+SEAL_BYTES, first, record, append_transfer)
 testing.expect(t, result == .None && second.revision == 2)
 _, actual, valid := validate_image_envelope(append_buffers[1][:], 1, first.digest)
 testing.expect(t, valid && actual == second)
 record.expected = 2
 _, result = stage_append(0, 1, HEADER_BYTES+SEAL_BYTES, first, record, append_transfer)
 testing.expect_value(t, result, Reason.Invalid)
 append_buffers[0][0] = 0
 _, result = stage_append(0, 1, HEADER_BYTES+SEAL_BYTES, first, record, append_transfer)
 testing.expect_value(t, result, Reason.Corrupt)
}

@(private, thread_local) append_fail_at: i64
@(private, thread_local) append_corrupt_read: bool
@(private)
append_fault_transfer :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 if fd == 1 && write && offset >= append_fail_at {return 0, false}
 n, interrupted := append_transfer(fd, data, offset, write)
 if fd == 1 && !write && append_corrupt_read && offset == 0 && n > 0 {data[0] ~= 1}
 return n, interrupted
}

@(test)
stage_append_failures_preserve_selected_image :: proc(t: ^testing.T) {
 append_buffers = {}
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 first, reason := stage_initial(0, h, append_transfer)
 testing.expect_value(t, reason, Reason.None)
 original := append_buffers[0]
 record := rs.Record{identity = h.identity, expected = 1, revision = 2}
 // Fail during the copied prefix, the new frame, and the new seal.
 boundaries := [3]i64{0, HEADER_BYTES, HEADER_BYTES+FRAME_BYTES}
 for boundary in boundaries {
  append_buffers[1] = {}
  append_fail_at = boundary
  append_corrupt_read = false
  result, status := stage_append(0, 1, HEADER_BYTES+SEAL_BYTES, first, record, append_fault_transfer)
  testing.expect_value(t, status, Reason.IO)
  testing.expect_value(t, result, Summary{})
  testing.expect(t, append_buffers[0] == original)
 }
 append_buffers[1] = {}
 append_fail_at = max(i64)
 append_corrupt_read = true
 result, status := stage_append(0, 1, HEADER_BYTES+SEAL_BYTES, first, record, append_fault_transfer)
 testing.expect_value(t, status, Reason.None)
 testing.expect(t, result.revision == 2 && append_buffers[0] == original)
 _, staged_actual, staged_valid := validate_image_envelope(append_buffers[1][:], 2, result.digest)
 testing.expect(t, staged_valid && staged_actual == result)
 append_corrupt_read = false
 result, status = stage_append(0, 1, HEADER_BYTES+SEAL_BYTES, first, record, append_fault_transfer)
 testing.expect(t, status == .None && result.revision == 2)
 testing.expect(t, append_buffers[0] == original)
}

@(private, thread_local) append_cut: i64
@(private)
append_cut_transfer :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 if fd == 1 && write {
  if offset >= append_cut {return 0, false}
  return append_transfer(fd, data[:min(len(data), int(append_cut-offset))], offset, write)
 }
 return append_transfer(fd, data, offset, write)
}

// Every byte cut leaves the selected predecessor intact and no complete
// successor. This exercises staging only, not rename or filesystem barriers.
@(test)
stage_append_rejects_every_short_write_cut :: proc(t: ^testing.T) {
 append_buffers = {}
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 first, reason := stage_initial(0, h, append_transfer)
 testing.expect_value(t, reason, Reason.None)
 original := append_buffers[0]
 record := rs.Record{identity = h.identity, expected = 1, revision = 2}
 for cut in 0..<len(append_buffers[1]) {
  append_buffers[1] = {}
  append_cut = i64(cut)
  summary, status := stage_append(0, 1, HEADER_BYTES+SEAL_BYTES, first, record, append_cut_transfer)
  if status != .IO || summary != (Summary{}) || append_buffers[0] != original {
   testing.expect_value(t, status, Reason.IO)
   testing.expect(t, summary == (Summary{}) && append_buffers[0] == original)
   return
  }
  _, _, valid := validate_image_envelope(append_buffers[1][:], 1, first.digest)
  if valid {testing.expect(t, !valid); return}
 }
}

@(private, thread_local) append_read_cut: i64
@(private)
append_read_cut_transfer :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 if fd == 1 && !write {
  if offset >= append_read_cut {return 0, false}
  return append_transfer(fd, data[:min(len(data), int(append_read_cut-offset))], offset, write)
 }
 return append_transfer(fd, data, offset, write)
}

// Staging reads only the source; candidate readback is prepare_pending's single post-sync pass.
@(test)
stage_append_rejects_every_candidate_read_cut :: proc(t: ^testing.T) {
 append_buffers = {}
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 first, reason := stage_initial(0, h, append_transfer)
 if !testing.expect(t, reason == .None) {return}
 original := append_buffers[0]
 record := rs.Record{identity = h.identity, expected = 1, revision = 2}
 for cut in 0..<len(append_buffers[1]) {
  append_buffers[1] = {}; append_read_cut = i64(cut)
  summary, status := stage_append(0, 1, HEADER_BYTES+SEAL_BYTES, first, record, append_read_cut_transfer)
  _, cut_actual, cut_valid := validate_image_envelope(append_buffers[1][:], 2, summary.digest)
  if status != .None || summary.revision != 2 || !cut_valid || cut_actual != summary || append_buffers[0] != original {
   testing.expect_value(t, status, Reason.None)
   testing.expect(t, summary.revision == 2 && cut_valid && append_buffers[0] == original)
   return
  }
 }
 append_buffers[1] = {}; append_read_cut = i64(len(append_buffers[1]))
 summary, status := stage_append(0, 1, HEADER_BYTES+SEAL_BYTES, first, record, append_read_cut_transfer)
 testing.expect(t, status == .None && summary.revision == 2 && append_buffers[0] == original)
}

@(private, thread_local) stage_read_fail_fd: i32
@(private)
stage_read_failure :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 if !write && fd == stage_read_fail_fd {return -1, false}
 return append_transfer(fd, data, offset, write)
}

@(test)
stage_append_reports_read_io_without_publishing :: proc(t: ^testing.T) {
 append_buffers = {}
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 first, reason := stage_initial(0, h, append_transfer)
 if !testing.expect(t, reason == .None) {return}
 original := append_buffers[0]
 record := rs.Record{identity = h.identity, expected = 1, revision = 2}
 fds := [2]i32{0, 1}
 for fd in fds {
  append_buffers[1] = {}
  stage_read_fail_fd = fd
  summary, status := stage_append(0, 1, HEADER_BYTES+SEAL_BYTES, first, record, stage_read_failure)
  if fd == 0 {
   testing.expect_value(t, status, Reason.IO)
   testing.expect(t, summary == (Summary{}) && append_buffers[0] == original)
  } else {
   testing.expect_value(t, status, Reason.None)
   testing.expect(t, summary.revision == 2 && append_buffers[0] == original)
  }
 }
}
