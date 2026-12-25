#+test
package runhost

import "core:sys/posix"
import "core:testing"

@(test)
reservation_needs_authority_and_two_absences :: proc(t: ^testing.T) {
	permitted := 0
	for authority in Reservation_Authority {
		for host_name in Name_State {
			for run_name in Name_State {
				want := authority == .Verified && host_name == .Absent && run_name == .Absent
				testing.expect_value(t, reservation_permitted(authority, host_name, run_name), want)
				if reservation_permitted(authority, host_name, run_name) {permitted += 1}
			}
		}
	}
	testing.expect_value(t, permitted, 1)
	// Zero values refuse.
	testing.expect(t, !reservation_permitted(Reservation_Authority(0), Name_State(0), Name_State(0)))
}

@(private = "file")
open_descriptors :: proc() -> (count: int) {
	for fd in 0 ..< 256 {
		s: posix.stat_t
		if posix.fstat(posix.FD(fd), &s) == .OK {count += 1}
	}
	return
}

@(test)
observe_name_separates_absent_occupied_and_unknown :: proc(t: ^testing.T) {
	before := open_descriptors()
	dir := i32(posix.open(".", {.CLOEXEC}))
	file := i32(posix.open("/dev/null", {.CLOEXEC}))
	testing.expect(t, dir >= 0 && file >= 0)
	testing.expect_value(t, observe_name(dir, "."), Name_State.Occupied)
	testing.expect_value(t, observe_name(dir, "runhost-no-such-reservation"), Name_State.Absent)
	// A lookup below a regular file fails with ENOTDIR, which is not absence.
	testing.expect_value(t, observe_name(file, "0000000000000007"), Name_State.Unknown)
	testing.expect_value(t, observe_name(-1, "0000000000000007"), Name_State.Unknown)
	testing.expect_value(t, observe_name(dir, ""), Name_State.Unknown)
	posix.close(posix.FD(file))
	posix.close(posix.FD(dir))
	testing.expect_value(t, open_descriptors(), before)
}
