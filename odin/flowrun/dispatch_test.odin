#+test
#+build darwin
package flowrun

import "core:fmt"
import "core:os"
import "core:testing"

@(test)
child_names_are_keyed_by_run_step_and_attempt :: proc(t: ^testing.T) {
	buf: [512]u8
	p1, ok1 := child_path(buf[:], "/root", Ticket{run_id = 7, serial = 3, step = 2})
	testing.expect(t, ok1, "path")
	testing.expect_value(t, p1, "/root/c-7-2-3-0-0")
	buf2: [512]u8
	p2, _ := child_path(buf2[:], "/root", Ticket{run_id = 7, serial = 4, step = 2})
	testing.expect(t, p1 != p2, "attempts differ")
	buf3: [512]u8
	p3, _ := child_path(buf3[:], "/root", Ticket{run_id = 7, serial = 3, step = 2, wave = 3, item = 1})
	testing.expect(t, p1 != p3, "fanout items differ")
	tiny: [8]u8
	_, ok := child_path(tiny[:], "/root", Ticket{run_id = 1})
	testing.expect(t, !ok, "buffer too small fails closed")
}

@(test)
child_is_exclusive_never_reused_and_removed_whole :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "flowrun-child-", context.temp_allocator)
	if !testing.expect(t, err == nil) { return }
	defer os.remove_all(root)
	buf: [1024]u8
	path, ok := child_path(buf[:], root, Ticket{run_id = 9, serial = 1, step = 1})
	if !testing.expect(t, ok) { return }
	testing.expect(t, create_child(path), "first create succeeds")
	// A crash leftover (the existing name) is never reused.
	testing.expect(t, !create_child(path), "second create of the same name fails")
	nested := fmt.tprintf("%s/sub", path)
	testing.expect(t, os.make_directory(nested) == nil, "nested directory")
	testing.expect(t, os.write_entire_file_from_string(fmt.tprintf("%s/file", nested), "x") == nil, "nested file")
	// A sibling this turn did not create is untouched by teardown.
	sibling := fmt.tprintf("%s/other", root)
	testing.expect(t, os.make_directory(sibling) == nil, "sibling")
	testing.expect(t, remove_child(path), "teardown removes the whole child")
	testing.expect(t, !os.exists(path), "child is gone")
	testing.expect(t, os.exists(sibling), "sibling remains")
}

@(test)
profile_grants_require_a_model_and_a_child_per_dispatch :: proc(t: ^testing.T) {
	legacy := Grant{executable = "/e", working_dir = "/w", home = "/h"}
	testing.expect(t, grant_valid(&legacy), "legacy grant unchanged")
	codex := Grant{executable = "/e", working_dir = "/w", home = "/w/r", model = "fixture-route-a", route = .Codex, child_per_dispatch = true, effort_medium = true}
	testing.expect(t, grant_valid(&codex), "codex profile grant")
	bad := codex
	bad.child_per_dispatch = false
	testing.expect(t, !grant_valid(&bad), "non-claude routes need per-dispatch children")
	bad = codex
	bad.model = ""
	testing.expect(t, !grant_valid(&bad), "profile grants need a model")
	agy := Grant{executable = "/e", working_dir = "/w", home = "/r", model = "fixture-route-b", route = .Antigravity, child_per_dispatch = true}
	testing.expect(t, grant_valid(&agy), "agy profile grant")
	agy.effort_medium = true
	testing.expect(t, !grant_valid(&agy), "agy has no supported effort")
	bad = codex
	bad.route = Grant_Route(9)
	testing.expect(t, !grant_valid(&bad), "unknown route")
}
