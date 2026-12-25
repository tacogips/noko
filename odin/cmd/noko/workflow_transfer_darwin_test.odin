#+test
#+build darwin
package main

import "core:c"
import "core:fmt"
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

	refused_import_arrays_change_nothing(t, directory)
}

@(private = "file")
IMPORT_SOURCE :: `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"one"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

// Refuses the make at `refuse` among those of workflow_import_run: the entries,
// then the records.
@(private = "file")
Array_Fail :: struct {
	backing:      mem.Allocator,
	seen, refuse: int,
}

@(private = "file")
array_fail_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	self := (^Array_Fail)(data)
	if mode == .Alloc && loc.procedure == "workflow_import_run" {
		self.seen += 1
		if self.seen - 1 == self.refuse {return nil, .Out_Of_Memory}
	}
	return self.backing.procedure(self.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// The import reads HOME and writes to the process descriptors, so each case runs
// in a child with its own HOME and private output files. A refused array leaves
// that HOME without any catalog. The last case is the healthy control.
@(private = "file")
refused_import_arrays_change_nothing :: proc(t: ^testing.T, directory: string) {
	source := strings.concatenate({directory, "/demo.json"}, context.temp_allocator)
	if !testing.expect(t, os.write_entire_file(source, IMPORT_SOURCE) == nil) {return}
	for refuse, i in ([?]int{0, 1, -1}) {
		home := fmt.tprintf("%s/home-%d", directory, i)
		if !testing.expect(t, os.make_directory(home) == nil) {return}
		out_path := fmt.tprintf("%s/out-%d", directory, i)
		err_path := fmt.tprintf("%s/err-%d", directory, i)
		mode := transmute(posix.mode_t)u16(0o600)
		out := posix.open(strings.clone_to_cstring(out_path, context.temp_allocator), {.WRONLY, .CREAT, .TRUNC}, mode)
		err := posix.open(strings.clone_to_cstring(err_path, context.temp_allocator), {.WRONLY, .CREAT, .TRUNC}, mode)
		if !testing.expect(t, out >= 0 && err >= 0) {return}
		home_text := strings.clone_to_cstring(home, context.temp_allocator)

		pid := posix.fork()
		if !testing.expect(t, pid >= 0) {return}
		if pid == 0 {
			if posix.dup2(out, 1) < 0 || posix.dup2(err, 2) < 0 || posix.setenv("HOME", home_text, true) != .OK {
				posix._exit(126)
			}
			for name in ([?]cstring{
				"NOKO_CATALOG_CONFIG", "NOKO_CATALOG_CONFIG_FD", "NOKO_CATALOG_STORE",
				"NOKO_CATALOG_STORE_FD", "NOKO_CATALOG_PROJECT", "NOKO_CATALOG_PROJECT_FD",
			}) {
				_ = posix.unsetenv(name)
			}
			paths := [1]string{source}
			fail := Array_Fail{backing = context.temp_allocator, refuse = refuse}
			code := workflow_import_run(
				{verb = .Import, paths = paths[:], output = .Json},
				mem.Allocator{procedure = array_fail_proc, data = &fail},
			)
			posix._exit(c.int(code))
		}
		status: c.int
		testing.expect_value(t, posix.waitpid(pid, &status, {}), pid)
		posix.close(out)
		posix.close(err)
		testing.expect(t, posix.WIFEXITED(status))

		printed, printed_error := os.read_entire_file(out_path, context.temp_allocator)
		said, said_error := os.read_entire_file(err_path, context.temp_allocator)
		if !testing.expect(t, printed_error == nil && said_error == nil) {return}
		stored := os.exists(fmt.tprintf("%s/.noko", home))
		if refuse < 0 {
			testing.expectf(t, posix.WEXITSTATUS(status) == 0, "control: %s", string(said))
			testing.expect(t, strings.contains(string(printed), `"demo"`))
			testing.expect(t, stored)
		} else {
			testing.expect_value(t, posix.WEXITSTATUS(status), 1)
			testing.expect_value(t, string(printed), "")
			testing.expect_value(t, string(said), "cannot hold the import sources\n")
			testing.expectf(t, !stored, "refusal %d opened a catalog", refuse)
		}
	}
}
