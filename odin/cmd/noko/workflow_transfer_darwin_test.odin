#+test
#+build darwin
package main

import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import catalog "../../catalog"
import workflowcli "../../workflowcli"

@(private = "file")
SOURCE :: `{"id":"demo","題":{"い":["日本\u8a9e",1.50,3,4,5,6,7,8,9],"あ9":9,"あ8":8,"あ7":7,"あ6":6,"あ5":5,"あ4":4,"あ3":3,"あ2":2,"あ1":"改\n行"}}`
@(private = "file")
COMPACT :: `{"id":"demo","題":{"あ1":"改\n行","あ2":2,"あ3":3,"あ4":4,"あ5":5,"あ6":6,"あ7":7,"あ8":8,"あ9":9,"い":["日本語",1.50,3,4,5,6,7,8,9]}}`
@(private = "file")
PRETTY :: `{
  "id": "demo",
  "題": {
    "あ1": "改\n行",
    "あ2": 2,
    "あ3": 3,
    "あ4": 4,
    "あ5": 5,
    "あ6": 6,
    "あ7": 7,
    "あ8": 8,
    "あ9": 9,
    "い": [
      "日本語",
      1.50,
      3,
      4,
      5,
      6,
      7,
      8,
      9
    ]
  }
}`

// Each allocation of one export fails in turn. A refusal prints nothing, leaves
// no stage and keeps the old destination. The clean run has the exact bytes.
@(private = "file")
export_sweep :: proc(t: ^testing.T, directory: string, request: workflowcli.Request, reply, written: string) {
	target := strings.concatenate({directory, "/out.json"}, context.temp_allocator)
	if !testing.expect(t, os.write_entire_file(target, "old") == nil) {
		return
	}
	for fail_at in 0 ..< 4096 {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {
			return
		}
		defer virtual.arena_destroy(&arena)
		fail := Typed_Fail{backing = virtual.arena_allocator(&arena), fail_at = fail_at}
		output, diagnostic := workflow_export_reply({}, directory, SOURCE, request, mem.Allocator{procedure = typed_fail_proc, data = &fail})
		clean := fail.seen <= fail_at

		held, read_error := os.read_entire_file(target, context.temp_allocator)
		entries, list_error := os.read_all_directory_by_path(directory, context.temp_allocator)
		if !testing.expect(t, read_error == nil && list_error == nil) ||
		   !testing.expectf(t, len(entries) == 1, "allocation %d left %d entries", fail_at, len(entries)) {
			return
		}
		if clean {
			testing.expect_value(t, diagnostic, "")
			testing.expect_value(t, output, reply)
			testing.expect_value(t, string(held), written)
			testing.expect(t, fail_at > 0)
			return
		}
		if !testing.expectf(t, diagnostic != "" && output == "" && string(held) == "old", "allocation %d: %q %q %q", fail_at, diagnostic, output, string(held)) {
			return
		}
	}
	testing.expect(t, false, "the sweep did not reach a clean run")
}

@(test)
workflow_export_refuses_before_placement :: proc(t: ^testing.T) {
	base, have_base := os.lookup_env("TMPDIR", context.temp_allocator)
	if !have_base || base == "" {
		base = "/tmp"
	}
	made, made_error := os.make_directory_temp(base, "noko-export-test-*", context.temp_allocator)
	if !testing.expect(t, made_error == nil) {
		return
	}
	defer os.remove_all(made)
	resolved: [1024]u8 // PATH_MAX on Darwin
	if !testing.expect(t, posix.realpath(strings.clone_to_cstring(made, context.temp_allocator), raw_data(resolved[:])) != nil) {
		return
	}
	directory := string(cstring(raw_data(resolved[:])))

	file := workflowcli.Request{id = "demo", file = "out.json", has_file = true, output = .Json}
	reply := strings.concatenate({`{"file":"`, directory, `/out.json","id":"demo"}`, "\n"}, context.temp_allocator)
	export_sweep(t, directory, file, reply, PRETTY)

	compact := file
	compact.compact, compact.output = true, .Text
	export_sweep(t, directory, compact, strings.concatenate({directory, "/out.json\n"}, context.temp_allocator), COMPACT)

	// Without a destination nothing is placed and the reply is the definition.
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {
		return
	}
	defer virtual.arena_destroy(&arena)
	output, diagnostic := workflow_export_reply(catalog.Verified_Root{}, "", SOURCE, {id = "demo"}, virtual.arena_allocator(&arena))
	testing.expect_value(t, diagnostic, "")
	testing.expect_value(t, output, PRETTY + "\n")
}
