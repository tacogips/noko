#+test
package catalog

import "core:testing"
import "core:sys/posix"

@(test)
selection_stale_copy_cannot_close_reused_slot :: proc(t: ^testing.T) {
 fd := i32(posix.open("/dev/null", {}))
 testing.expect(t, fd >= 0)
 if fd < 0 { return }
 first := Selection{pin_fd = fd}
 testing.expect(t, register_selection(&first) == .None)
 stale := first
 moved := first
 testing.expect(t, finish(&moved) == .None)
 next_fd := i32(posix.open("/dev/null", {}))
 testing.expect(t, next_fd >= 0)
 if next_fd < 0 { return }
 next := Selection{pin_fd = next_fd}
 testing.expect(t, register_selection(&next) == .None)
 testing.expect(t, next.slot == stale.slot && next.serial > stale.serial)
 testing.expect(t, finish(&stale) == .Invalid_Input)
 st: posix.stat_t
 testing.expect(t, posix.fstat(posix.FD(next_fd), &st) == {})
 testing.expect(t, finish(&next) == .None)
 testing.expect(t, finish(&next) == .Invalid_Input)
}
