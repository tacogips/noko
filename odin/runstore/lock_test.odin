#+test
package runstore

import "core:testing"
import "core:sys/posix"

@(private, thread_local) lock_calls: int
@(private, thread_local) lock_error: i32
@(private)
fixture_lock :: proc "contextless" (fd: i32) -> (i32, i32) {
 lock_calls += 1
 if fd != 17 {return -1, 9}
 if lock_error == 0 && lock_calls == 17 {return 0, 0}
 if lock_error == 0 {return -1, 4}
 return -1, lock_error
}

@(test)
lock_retries_interruptions_but_never_contention :: proc(t: ^testing.T) {
 lock_calls = 0; lock_error = 0
 testing.expect_value(t, try_lock(17, fixture_lock), Reason.None)
 testing.expect_value(t, lock_calls, 17)
 lock_calls = 0; lock_error = 4
 testing.expect_value(t, try_lock(17, fixture_lock), Reason.IO)
 testing.expect_value(t, lock_calls, 17)
 lock_calls = 0; lock_error = 35
 testing.expect_value(t, try_lock(17, fixture_lock), Reason.Busy)
 testing.expect_value(t, lock_calls, 1)
 lock_calls = 0; lock_error = 9
 testing.expect_value(t, try_lock(17, fixture_lock), Reason.IO)
 testing.expect_value(t, lock_calls, 1)
 testing.expect_value(t, try_lock(-1, fixture_lock), Reason.Invalid)
 testing.expect_value(t, try_lock(17, nil), Reason.Invalid)
}

// Distinct open file descriptions must contend, and closing the holder must
// release the native lock. This does not exercise runstore owner acquisition.
@(test)
native_lock_contends_and_releases :: proc(t: ^testing.T) {
 path := [19]u8{'.','r','a','v','e','n','/','l','o','c','k','-','X','X','X','X','X','X',0}
 first := posix.mkstemp(cstring(&path[0]))
 testing.expect(t, first >= 0)
 if first < 0 {return}
 defer posix.unlink(cstring(&path[0]))
 second := posix.open(cstring(&path[0]), {.RDWR})
 testing.expect(t, second >= 0)
 if second < 0 {posix.close(first); return}
 defer posix.close(second)
 testing.expect_value(t, try_lock(i32(first), native_lock_attempt), Reason.None)
 testing.expect_value(t, try_lock(i32(second), native_lock_attempt), Reason.Busy)
 testing.expect_value(t, posix.close(first), posix.result(0))
 testing.expect_value(t, try_lock(i32(second), native_lock_attempt), Reason.None)
}
