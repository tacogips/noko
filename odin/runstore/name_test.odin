#+test
package runstore

import "core:testing"
import "core:sys/posix"

@(test)
test_exact_basename :: proc(t: ^testing.T) {
 testing.expect(t, exact_basename(("/private/owner.lock\x00"), "owner.lock"))
 testing.expect(t, !exact_basename(("/private/Owner.lock\x00"), "owner.lock"))
 testing.expect(t, !exact_basename(("/private/owner.lock"), "owner.lock"))
 testing.expect(t, !exact_basename(("owner.lock\x00"), "owner.lock"))
 testing.expect(t, !exact_basename(("/private/owner.lock\x00"), "private/owner.lock"))
 testing.expect(t, !exact_basename(("/private/\x00"), ""))
}

@(test)
test_run_name :: proc(t: ^testing.T) {
 zero, ok := run_name(0)
 testing.expect(t, !ok && zero == [16]u8{})
 one, one_ok := run_name(1)
 testing.expect(t, one_ok && string(one[:]) == "0000000000000001")
 high, high_ok := run_name(max(u64))
 testing.expect(t, high_ok && string(high[:]) == "ffffffffffffffff")
}

// Exercise F_GETPATH on an actual descriptor; this alone does not establish
// inode identity or prevent a path replacement race.
@(test)
native_basename_checks_open_descriptor :: proc(t: ^testing.T) {
 path := [19]u8{'.','r','a','v','e','n','/','n','a','m','e','-','X','X','X','X','X','X',0}
 fd := posix.mkstemp(cstring(&path[0]))
 testing.expect(t, fd >= 0)
 if fd < 0 {return}
 defer posix.unlink(cstring(&path[0]))
 name := string(path[7:18])
 testing.expect(t, verified_basename(i32(fd), name))
 testing.expect(t, !verified_basename(i32(fd), "NAME-incorrect"))
 testing.expect(t, !verified_basename(-1, name))
 testing.expect_value(t, posix.close(fd), posix.result(0))
 testing.expect(t, !verified_basename(i32(fd), name))
}
