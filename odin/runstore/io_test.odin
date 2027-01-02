#+test
package runstore

import "core:testing"

@(test)
checked_open_distinguishes_lost_binding_from_io :: proc(t: ^testing.T) {
 errors := [2]i32{2, 62}
 for err in errors {
  testing.expect_value(t, checked_open_error(err, false), Reason.Ownership_Lost)
  testing.expect_value(t, checked_open_error(err, true), Reason.Ownership_Lost)
 }
 testing.expect_value(t, checked_open_error(20, true), Reason.Ownership_Lost)
 testing.expect_value(t, checked_open_error(20, false), Reason.IO)
 testing.expect_value(t, checked_open_error(5, true), Reason.IO)
}

@(private, thread_local) io_calls: int
@(private, thread_local) io_mode: int
@(private)
fixture_transfer :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 io_calls += 1
 if io_mode == 1 {return -1, true}
 if io_mode == 2 {return 0, false}
 if io_mode == 3 {return len(data)+1, false}
 if io_calls == 1 {return -1, true}
 if offset != i64(io_calls-2) {return -1, false}
 return 1, false
}

// Check the retry budget resets after progress and the remaining window is exact.
@(private)
progress_transfer :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 io_calls += 1
 if fd != 37 || !write {return -1, false}
 if io_calls <= 16 {
  if offset != 91 || len(data) != 2 {return -1, false}
  return -1, true
 }
 if io_calls == 17 {
  if offset != 91 || len(data) != 2 {return -1, false}
  return 1, false
 }
 if offset != 92 || len(data) != 1 {return -1, false}
 if io_calls <= 33 {return -1, true}
 if io_mode == 1 {return -1, false}
 return 1, false
}

@(test)
positioned_transfer_resets_interrupt_budget_after_progress :: proc(t: ^testing.T) {
 data := [2]u8{7, 9}
 io_calls = 0; io_mode = 0
 n, ok := transfer_all(37, data[:], 91, true, progress_transfer)
 testing.expect(t, ok && n == 2 && io_calls == 34)
 io_calls = 0; io_mode = 1
 n, ok = transfer_all(37, data[:], 91, true, progress_transfer)
 testing.expect(t, !ok && n == 1 && io_calls == 34)
 io_calls = 0
 n, ok = transfer_all(37, data[:0], u64(max(i64)), true, progress_transfer)
 testing.expect(t, ok && n == 0 && io_calls == 0)
 n, ok = transfer_all(37, data[:], 0, true, nil)
 testing.expect(t, !ok && n == 0 && io_calls == 0)
}

@(test)
positioned_transfer_bounds :: proc(t: ^testing.T) {
 data: [3]u8
 io_mode = 0; io_calls = 0
 n, ok := transfer_all(0, data[:], 0, true, fixture_transfer)
 testing.expect(t, ok && n == 3 && io_calls == 4)
 io_mode = 1; io_calls = 0
 n, ok = transfer_all(0, data[:], 0, false, fixture_transfer)
 testing.expect(t, !ok && n == 0 && io_calls == 17)
 for mode in 2..=3 {
  io_mode = mode; io_calls = 0
  n, ok = transfer_all(0, data[:], 0, false, fixture_transfer)
  testing.expect(t, !ok && n == 0 && io_calls == 1)
 }
 io_calls = 0
 n, ok = transfer_all(0, data[:], u64(max(i64)), true, fixture_transfer)
 testing.expect(t, !ok && n == 0 && io_calls == 0)
}

@(test)
zero_progress_distinguishes_truncation_from_write_failure :: proc(t: ^testing.T) {
 data: [1]u8
 io_mode = 2; io_calls = 0
 n, reason := transfer_all_checked(0, data[:], 0, false, fixture_transfer)
 testing.expect(t, n == 0 && reason == .Corrupt && io_calls == 1)
 io_calls = 0
 n, reason = transfer_all_checked(0, data[:], 0, true, fixture_transfer)
 testing.expect(t, n == 0 && reason == .IO && io_calls == 1)
}

@(private)
partial_zero_transfer :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 io_calls += 1
 if fd != 37 {return -1, false}
 if io_calls == 1 && offset == 91 && len(data) == 3 {return 1, false}
 if io_calls == 2 && offset == 92 && len(data) == 2 {return 0, false}
 return -1, false
}

@(test)
zero_progress_after_partial_transfer_preserves_count :: proc(t: ^testing.T) {
 data := [3]u8{7, 9, 11}
 io_calls = 0
 n, reason := transfer_all_checked(37, data[:], 91, false, partial_zero_transfer)
 testing.expect(t, n == 1 && reason == .Corrupt && io_calls == 2)
 io_calls = 0
 n, reason = transfer_all_checked(37, data[:], 91, true, partial_zero_transfer)
 testing.expect(t, n == 1 && reason == .IO && io_calls == 2)
}
