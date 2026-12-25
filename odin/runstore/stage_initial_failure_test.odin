#+test
package runstore

import "core:testing"
import rs "../runstate"

@(private, thread_local) stage_fail_phase: int
@(private, thread_local) stage_failed: bool
@(private, thread_local) stage_after_failure: bool

@(private)
stage_fault_transfer :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 if stage_failed {stage_after_failure = true; return -1, false}
 phase := 1
 if offset >= HEADER_BYTES {phase = 2}
 if !write {phase += 2}
 if phase == stage_fail_phase {stage_failed = true; return -1, false}
 return initial_transfer(fd, data, offset, write)
}

// Each transfer boundary must fail closed and stop before further I/O.
@(test)
stage_initial_rejects_each_transfer_failure :: proc(t: ^testing.T) {
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 initial_limit = len(initial_data); initial_corrupt = false
 for phase in 1..=4 {
  initial_data = {}; stage_fail_phase = phase; stage_failed = false; stage_after_failure = false
  summary, reason := stage_initial(0, h, stage_fault_transfer)
  testing.expect_value(t, reason, Reason.IO)
  testing.expect(t, summary == Summary{})
  testing.expect(t, stage_failed && !stage_after_failure)
 }
 stage_fail_phase = 0; stage_failed = false; stage_after_failure = false
 summary, reason := stage_initial(0, h, stage_fault_transfer)
 testing.expect(t, reason == .None && summary.revision == 1)
}

@(private)
initial_eof_transfer :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 if !write && ((stage_fail_phase == 3 && offset < HEADER_BYTES) || (stage_fail_phase == 4 && offset >= HEADER_BYTES)) {return 0, false}
 return initial_transfer(fd, data, offset, write)
}

@(test)
stage_initial_distinguishes_readback_eof :: proc(t: ^testing.T) {
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 initial_limit = len(initial_data); initial_corrupt = false
 for phase in 3..=4 {
  initial_data = {}; stage_fail_phase = phase
  summary, reason := stage_initial(0, h, initial_eof_transfer)
  testing.expect_value(t, reason, Reason.Corrupt)
  testing.expect(t, summary == (Summary{}))
 }
 stage_fail_phase = 0
}

@(private, thread_local) initial_cut: i64
@(private)
initial_cut_transfer :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 if write {
  if offset >= initial_cut {return 0, false}
  return initial_transfer(fd, data[:min(len(data), int(initial_cut-offset))], offset, write)
 }
 return initial_transfer(fd, data, offset, write)
}

// A short write at any byte must never produce a complete initial image.
@(test)
stage_initial_rejects_every_short_write_cut :: proc(t: ^testing.T) {
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 initial_limit = len(initial_data); initial_corrupt = false
 for cut in 0..<len(initial_data) {
  initial_data = {}; initial_cut = i64(cut)
  summary, reason := stage_initial(0, h, initial_cut_transfer)
  if reason != .IO || summary != (Summary{}) {
   testing.expect_value(t, reason, Reason.IO)
   testing.expect(t, summary == (Summary{}))
   return
  }
  _, _, valid := validate_image_envelope(initial_data[:], 0, {})
  if valid {testing.expect(t, !valid); return}
 }
 initial_data = {}; initial_cut = i64(len(initial_data))
 summary, reason := stage_initial(0, h, initial_cut_transfer)
 _, actual, valid := validate_image_envelope(initial_data[:], 1, summary.digest)
 testing.expect(t, reason == .None && valid && actual == summary)
}

@(private)
initial_read_cut_transfer :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 if !write {
  if offset >= initial_cut {return 0, false}
  return initial_transfer(fd, data[:min(len(data), int(initial_cut-offset))], offset, write)
 }
 return initial_transfer(fd, data, offset, write)
}

// EOF after any partial readback must not publish a successor summary.
@(test)
stage_initial_rejects_every_readback_cut :: proc(t: ^testing.T) {
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 initial_limit = len(initial_data); initial_corrupt = false
 for cut in 0..<len(initial_data) {
  initial_data = {}; initial_cut = i64(cut)
  summary, reason := stage_initial(0, h, initial_read_cut_transfer)
  if reason != .Corrupt || summary != (Summary{}) {
   testing.expect_value(t, reason, Reason.Corrupt)
   testing.expect(t, summary == (Summary{}))
   return
  }
 }
 initial_data = {}; initial_cut = i64(len(initial_data))
 summary, reason := stage_initial(0, h, initial_read_cut_transfer)
 _, actual, valid := validate_image_envelope(initial_data[:], 1, summary.digest)
 testing.expect(t, reason == .None && valid && actual == summary)
}
