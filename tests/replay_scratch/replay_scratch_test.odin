package main

import "core:os"
import "core:sys/posix"
import "core:testing"

@(test)
scratch_isolates_replays_and_cleans_up_after_failure :: proc(t: ^testing.T) {
	allocator := context.allocator
	parent, err := os.make_directory_temp("", "noko-replay-test.*", allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(parent, allocator)
	defer testing.expect(t, os.remove_all(parent) == nil)

	sibling := os.join_path({parent, "existing"}, allocator) or_else ""
	defer delete(sibling, allocator)
	if !testing.expect(t, sibling != "" && os.write_entire_file_from_string(sibling, "keep") == nil) {return}

	replay := proc() -> int {
		root := string(cstring(context.user_ptr))
		if root == "" {return 1}
		when RAVEN_SCRATCH {
			if string(replay_base()) != root {return 2}
		}
		outer_allocator := context.allocator
		info, stat_err := os.stat(root, outer_allocator)
		if stat_err != nil {return 3}
		defer os.file_info_delete(info, outer_allocator)
		if info.mode != os.perm(0o700) {return 4}
		entries, err := os.read_all_directory_by_path(root, outer_allocator)
		if err != nil {return 5}
		defer os.file_info_slice_delete(entries, outer_allocator)
		if len(entries) != 0 {return 6}
		child := os.join_path({root, "owned"}, outer_allocator) or_else ""
		defer delete(child, outer_allocator)
		if child == "" || os.make_directory(child) != nil {return 7}

		parent, _ := os.split_path(root)
		sibling := os.join_path({parent, "existing"}, outer_allocator) or_else ""
		defer delete(sibling, outer_allocator)
		if sibling == "" || !os.exists(sibling) {return 8}

		inner := proc() -> int {
			root := string(cstring(context.user_ptr))
			if root == "" {return 9}
			entries, err := os.read_all_directory_by_path(root, context.allocator)
			if err != nil {return 10}
			defer os.file_info_slice_delete(entries, context.allocator)
			return 0 if len(entries) == 0 else 11
		}
		if run_in_replay_scratch(parent, inner) != 0 || !os.exists(child) {return 12}
		return 23
	}
	testing.expect(t, run_in_replay_scratch(parent, replay) == 23)
	entries, read_err := os.read_all_directory_by_path(parent, allocator)
	if !testing.expect(t, read_err == nil) {return}
	defer os.file_info_slice_delete(entries, allocator)
	testing.expect(t, len(entries) == 1 && entries[0].name == "existing")
	content, read_file_err := os.read_entire_file(sibling, allocator)
	if !testing.expect(t, read_file_err == nil) {return}
	defer delete(content, allocator)
	testing.expect(t, string(content) == "keep")
}

@(test)
scratch_lookup_respects_build_mode :: proc(t: ^testing.T) {
	canary := cstring("/not-a-replay-root")
	context.user_ptr = rawptr(canary)
	named := posix.getenv("RAVEN_RUN_DIR")
	expected := canary if RAVEN_SCRATCH else named
	actual := replay_base()
	testing.expect(t, (actual == nil) == (expected == nil) && string(actual) == string(expected))
}
