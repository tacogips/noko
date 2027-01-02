#+test
#+build darwin
package localconfig

import "core:sys/posix"
import "core:testing"

// Netstring records: version 1 with assistance "one" or "two" and nothing else.
@(private = "file")
RECORD_ONE :: "1:13:one0:0:0:0:0:1:01:0"
@(private = "file")
RECORD_TWO :: "1:13:two0:0:0:0:0:1:01:0"

@(private = "file")
admin_fixture :: proc(t: ^testing.T, buf: ^[posix.PATH_MAX + 1]u8) -> Locator {
	root := fixture(t, buf, "/admin.XXXXXX")
	loc := must_loc(t, root, "p")
	_, r := init(&loc)
	testing.expect_value(t, r, Reason.None)
	return loc
}

@(test)
admin_publish_is_conditional_and_preserving :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	loc := admin_fixture(t, &buf)
	_, r := set(&loc, .Run_Store, "kept runs", 1)
	testing.expect_value(t, r, Reason.None)
	base: Admin_Base
	base, r = admin_snapshot(&loc)
	testing.expect_value(t, r, Reason.None)
	s: Settings
	s, r = admin_publish(&loc, &base, RECORD_ONE, nil)
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, s.revision, u64(3))
	// The same base can never publish again.
	_, r = admin_publish(&loc, &base, RECORD_TWO, nil)
	testing.expect_value(t, r, Reason.Stale)
	// An ordinary writer preserves the record and the record preserves leaves.
	s, r = set(&loc, .Artifact_Root, "art", 3)
	testing.expect_value(t, r, Reason.None)
	s, r = inspect(&loc)
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, admin_string(&s.admin), RECORD_ONE)
	testing.expect_value(t, leaf_string(&s.run_store), "kept runs")
	testing.expect_value(t, leaf_string(&s.artifact_root), "art")
}

@(test)
admin_publish_refuses_bad_records_pins_and_capacity :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	loc := admin_fixture(t, &buf)
	base, r := admin_snapshot(&loc)
	testing.expect_value(t, r, Reason.None)
	_, r = admin_publish(&loc, &base, "1:2", nil)
	testing.expect_value(t, r, Reason.Bad_Value)
	gone := [1]Dir_Pin{{path = locator_root(&loc), device = 0, inode = 0}}
	_, r = admin_publish(&loc, &base, RECORD_ONE, gone[:])
	testing.expect_value(t, r, Reason.Unsafe)
	s: Settings
	s, r = inspect(&loc)
	testing.expect_value(t, s.revision, u64(1))
	testing.expect_value(t, int(s.admin.n), 0)

	pbuf: [posix.PATH_MAX + 1]u8
	path := path_in(&pbuf, locator_root(&loc), "/p/settings")
	testing.expect(t, posix.unlink(path) == .OK)
	testing.expect(t, write_raw(path, "format=1\nrevision=2147483647\n", 0o600))
	base, r = admin_snapshot(&loc)
	testing.expect_value(t, r, Reason.None)
	_, r = admin_publish(&loc, &base, RECORD_ONE, nil)
	testing.expect_value(t, r, Reason.Exhausted)
}

// A lock held through another open file description makes both entries fail.
@(test)
admin_publish_refuses_while_locked :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	loc := admin_fixture(t, &buf)
	base, r := admin_snapshot(&loc)
	testing.expect_value(t, r, Reason.None)

	pbuf: [posix.PATH_MAX + 1]u8
	dir := path_in(&pbuf, locator_root(&loc), "/p")
	holder := posix.open(dir, {.DIRECTORY, .CLOEXEC})
	testing.expect(t, holder >= 0)
	testing.expect(t, lc_flock(i32(holder), 2 | 4) == 0) // LOCK_EX | LOCK_NB
	_, r = admin_publish(&loc, &base, RECORD_ONE, nil)
	testing.expect_value(t, r, Reason.Busy)
	_, r = admin_snapshot(&loc)
	testing.expect_value(t, r, Reason.Busy)
	posix.close(holder)

	after: Admin_Base
	after, r = admin_snapshot(&loc)
	testing.expect_value(t, r, Reason.None)
	testing.expect(t, after == base, "a locked profile is unchanged")
	_, r = admin_publish(&loc, &base, RECORD_ONE, nil)
	testing.expect_value(t, r, Reason.None)
}

@(test)
admin_publish_faults_are_transparent :: proc(t: ^testing.T) {
	when FAULTS {
		for fault in ([]Fault{.Create, .Write, .File_Sync, .Rename, .Dir_Sync}) {
			buf: [posix.PATH_MAX + 1]u8
			loc := admin_fixture(t, &buf)
			base, r := admin_snapshot(&loc)
			testing.expect_value(t, r, Reason.None)
			inject_fault(fault)
			_, r = admin_publish(&loc, &base, RECORD_ONE, nil)
			after, ar := admin_snapshot(&loc)
			testing.expect_value(t, ar, Reason.None)
			if fault == .Dir_Sync {
				testing.expect_value(t, r, Reason.Uncertain)
				testing.expect_value(t, after.settings.revision, u64(2))
			} else {
				testing.expect_value(t, r, Reason.IO)
				testing.expect(t, after == base, "a refused publication changes nothing")
				_, r = admin_publish(&loc, &base, RECORD_ONE, nil)
				testing.expect_value(t, r, Reason.None)
			}
		}
	}
}
