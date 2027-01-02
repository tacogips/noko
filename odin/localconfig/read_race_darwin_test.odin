#+test
#+build darwin
package localconfig

import "core:sys/posix"
import "core:testing"

// A second writer that publishes from inside the reader's own steps. Every value
// names the revision that wrote it, so mixed bytes cannot pass for one revision.

@(private = "file")
Rival :: struct {
	loc:      Locator,
	at:       Read_Point,
	writes:   int, // publications still to make
	revision: u64,
	failed:   bool,
}

@(private = "file", thread_local)
rival: Rival

@(private = "file")
rival_value :: proc(revision: u64) -> string {
	values := [?]string{"r1", "r2", "r3", "r4", "r5", "r6", "r7", "r8", "r9", "r10"}
	return values[(revision - 1) % len(values)]
}

@(private = "file")
publish_at_step :: proc(point: Read_Point) {
	if point != rival.at || rival.writes == 0 {return}
	rival.writes -= 1
	// The writer reads through the same procedure.
	read_seam = nil
	defer read_seam = publish_at_step
	_, r := set(&rival.loc, .Run_Store, rival_value(rival.revision + 1), rival.revision)
	if r != .None {rival.failed = true}
	rival.revision += 1
}

@(private = "file")
rival_profile :: proc(t: ^testing.T, root: string) -> Locator {
	loc := must_loc(t, root, "p")
	_, r := init(&loc)
	testing.expect_value(t, r, Reason.None)
	_, r = set(&loc, .Run_Store, rival_value(2), 1)
	testing.expect_value(t, r, Reason.None)
	return loc
}

@(test)
inspect_admits_one_revision_past_a_writer_at_every_step :: proc(t: ^testing.T) {
	for point in Read_Point {
		buf: [posix.PATH_MAX + 1]u8
		root := fixture(t, &buf, "/race.XXXXXX")
		loc := rival_profile(t, root)
		rival = {loc = loc, at = point, writes = 1, revision = 2}
		defer rival = {}
		read_seam = publish_at_step
		s, r := inspect(&loc)
		read_seam = nil
		testing.expectf(t, !rival.failed && rival.writes == 0, "%v: the writer did not publish", point)
		testing.expectf(t, r == .None, "%v: %v", point, r)
		testing.expect_value(t, s.revision, u64(3))
		value, _ := effective(&s, .Run_Store)
		testing.expect_value(t, value, rival_value(3))
	}
}

@(test)
inspect_reports_busy_under_continuous_replacement :: proc(t: ^testing.T) {
	for point in ([]Read_Point{.Opened, .Before_Read, .After_Read}) {
		buf: [posix.PATH_MAX + 1]u8
		root := fixture(t, &buf, "/churn.XXXXXX")
		loc := rival_profile(t, root)
		rival = {loc = loc, at = point, writes = SETTINGS_READS + 4, revision = 2}
		defer rival = {}
		read_seam = publish_at_step
		_, r := inspect(&loc)
		read_seam = nil
		testing.expectf(t, !rival.failed, "%v: the writer did not publish", point)
		testing.expectf(t, r == .Busy, "%v: %v", point, r)
		testing.expect_value(t, rival.writes, 4)
	}
}

@(private = "file")
Tamper :: enum {
	Second_Link,
	Wide_Mode,
	Wide_Replacement,
}

@(private = "file")
Tampering :: struct {
	kind:   Tamper,
	root:   string,
	armed:  bool,
	failed: bool,
}

@(private = "file", thread_local)
tampering: Tampering

@(private = "file")
tamper_at_open :: proc(point: Read_Point) {
	if point != .Opened || !tampering.armed {return}
	tampering.armed = false
	a, b: [posix.PATH_MAX + 1]u8
	settings := path_in(&a, tampering.root, "/p/settings")
	switch tampering.kind {
	case .Second_Link:
		tampering.failed = posix.link(settings, path_in(&b, tampering.root, "/p/alias")) != .OK
	case .Wide_Mode:
		tampering.failed = posix.chmod(settings, transmute(posix.mode_t)u16(0o644)) != .OK
	case .Wide_Replacement:
		other := path_in(&b, tampering.root, "/p/other")
		tampering.failed = !write_raw(other, "format=1\nrevision=9\n", 0o644) || posix.rename(other, settings) != 0
	}
}

@(test)
inspect_still_refuses_unsafe_files_and_creates_nothing :: proc(t: ^testing.T) {
	for kind in Tamper {
		buf: [posix.PATH_MAX + 1]u8
		root := fixture(t, &buf, "/unsafe.XXXXXX")
		loc := rival_profile(t, root)
		tampering = {kind = kind, root = root, armed = true}
		defer tampering = {}
		read_seam = tamper_at_open
		_, r := inspect(&loc)
		read_seam = nil
		testing.expectf(t, !tampering.armed && !tampering.failed, "%v: not arranged", kind)
		testing.expectf(t, r == .Unsafe, "%v: %v", kind, r)
	}
	buf: [posix.PATH_MAX + 1]u8
	root := fixture(t, &buf, "/absent.XXXXXX")
	loc := must_loc(t, root, "p")
	_, r := inspect(&loc)
	testing.expect_value(t, r, Reason.Missing)
	name: [posix.PATH_MAX + 1]u8
	found: posix.stat_t
	testing.expect(t, posix.stat(path_in(&name, root, "/p"), &found) != .OK)
}
