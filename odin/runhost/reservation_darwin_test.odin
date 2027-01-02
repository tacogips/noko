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

// Scripted lookups: `script` answers in order, then ENOENT.
@(private = "file")
Probe_Script :: struct {
	script: []i32, // errno per lookup, 0 for a found entry
	calls:  int,
}

@(private = "file")
scripted_probe :: proc(ctx: rawptr, dir: i32, name: cstring) -> (found: bool, err: i32) {
	s := (^Probe_Script)(ctx)
	i := s.calls
	s.calls += 1
	code := s.script[i] if i < len(s.script) else ENOENT
	return code == 0, code
}

@(test)
a_cancel_marker_sample_is_one_lookup :: proc(t: ^testing.T) {
	Row :: struct {name: string, script: []i32, blocked: bool, calls: int}
	EIO :: i32(5)
	found := [?]i32{0}
	hard := [?]i32{EIO}
	transient := [?]i32{EINTR, EINTR}
	stuck: [32]i32
	for &code in stuck {code = EINTR}
	rows := [?]Row{
		{"absent", nil, false, 1},
		{"an entry", found[:], true, 1},
		// The lookup after it would say absent; it is never made.
		{"a hard error", hard[:], true, 1},
		{"interrupted twice", transient[:], false, 3},
		{"always interrupted", stuck[:], true, 17},
	}
	for row in rows {
		s := Probe_Script{script = row.script}
		got := marker_present(3, 1, scripted_probe, &s)
		testing.expectf(t, got == row.blocked && s.calls == row.calls, "%s: %v after %d lookups", row.name, got, s.calls)
	}
	s := Probe_Script{}
	testing.expect(t, !marker_present(-1, 1, scripted_probe, &s) && s.calls == 0)

	// Native lookups: an invalid marker, here a dangling link, blocks.
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-marker-XXXXXX")
	dir := i32(posix.open(cstring(raw_data(tmpl[:])), {.DIRECTORY, .CLOEXEC}))
	if !testing.expectf(t, dir >= 0, "open %s", root) {return}
	defer {
		posix.unlinkat(posix.FD(dir), "cancel", {})
		posix.close(posix.FD(dir))
		posix.rmdir(cstring(raw_data(tmpl[:])))
	}
	testing.expect(t, !marker_present(dir, 1))
	testing.expect(t, posix.symlinkat("nowhere", posix.FD(dir), "cancel") == .OK)
	testing.expect(t, marker_present(dir, 1))
}
