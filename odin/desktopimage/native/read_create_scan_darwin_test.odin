#+test

package imagenative

import "core:sys/posix"
import "core:testing"

@(private = "file")
create_test_readdir_eintr :: proc "c"(_: posix.DIR) -> ^posix.dirent {
	posix.set_errno(.EINTR)
	return nil
}

@(private = "file")
create_test_readdir_malformed :: proc "c"(stream: posix.DIR) -> ^posix.dirent {
	entry := posix.readdir(stream)
	if entry != nil do entry.d_namelen = 0
	return entry
}

@(private = "file")
create_test_closedir_failure :: proc "c"(stream: posix.DIR) -> posix.result {
	_ = posix.closedir(stream)
	return .FAIL
}

@(test)
read_create_native_scan_errno_membership_and_teardown :: proc(t: ^testing.T) {
	f: Create_Test_Fixture
	opened := create_test_open(t, &f)
	defer create_test_close(t, &f)
	if !opened do return
	s: Create_Test_Script
	c: Read_Checks
	for flavor in 0..<3 {
		create_test_init(&f, &s, &c)
		// Sample 5 precedes the first readdir; sample 6 is eligible only
		// after a successful entry. IO and malformed membership win.
		s.stop_at = 6
		failure: Held_Metadata_Failure
		switch flavor {
		case 0:
			failure = held_metadata_test_scan(&c, f.parent, "target", 42,
				create_test_readdir_eintr, create_test_closedir_failure)
			testing.expect_value(t, failure, Held_Metadata_Failure{.IO, .IO})
		case 1:
			failure = held_metadata_test_scan(&c, f.parent, "target", 42,
				create_test_readdir_malformed, posix.closedir)
			testing.expect_value(t, failure, Held_Metadata_Failure{primary = .Membership})
		case 2:
			s.stop_at = 5
			failure = held_metadata_test_scan(&c, f.parent, "target", 42,
				posix.readdir, create_test_closedir_failure)
			testing.expect_value(t, failure, Held_Metadata_Failure{.Invalid, .IO})
		}
		testing.expect_value(t, s.samples, 5)
		testing.expect_value(t, c.stopped, flavor == 2)
		expected := Engine_Outcome{.Unknown, .Authority, .None} if flavor == 2 else engine_ok()
		testing.expect_value(t, s.latch, expected)
	}
	create_test_init(&f, &s, &c)
	missing := held_metadata_scan(f.parent, "target", 42, nil, true, &c)
	testing.expect_value(t, missing, Held_Metadata_Failure{primary = .Membership})
	// Open and fdopendir, four real entries (including dots), then EOF.
	testing.expect_value(t, c.units, u64(7))
	testing.expect_value(t, s.samples, 13)
	testing.expect_value(t, s.latch, engine_ok())
}
