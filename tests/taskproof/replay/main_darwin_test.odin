#+test
package main

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// The reviewed History first witness through its committed admission.
FIRST_ADMISSION :: `{
  "#meta":{"format":"ITF","format-description":"https://apalache-mc.org/docs/adr/015adr-trace.html","source":"tests/taskproof/History.qnt","status":"ok","description":"Created by Quint on Thu Dec 31 2026 15:38:11 GMT+0900 (Japan Standard Time)","timestamp":1798699091718},
  "vars":["baseline","durable","fixture","input","phase","result","rows"],
  "states":[
    {
      "#meta":{"index":0},
      "baseline":{"fence":{"#bigint":"0"},"output":{"clear":false,"missing":[],"refusal":"","roundsG":{"#bigint":"0"},"roundsH":{"#bigint":"0"},"rows":[],"state":"","stop":false,"violations":[],"visitsG":{"#bigint":"0"},"visitsH":{"#bigint":"0"}},"phase":"ready","version":{"#bigint":"1"}},
      "durable":{"fence":{"#bigint":"0"},"output":{"clear":false,"missing":[],"refusal":"","roundsG":{"#bigint":"0"},"roundsH":{"#bigint":"0"},"rows":[],"state":"","stop":false,"violations":[],"visitsG":{"#bigint":"0"},"visitsH":{"#bigint":"0"}},"phase":"ready","version":{"#bigint":"1"}},
      "fixture":"",
      "input":{"edge":"","fixture":"","kind":"","op":"init","row":{"execution":"","finding":"","gate":"","stepId":"","verdict":""}},
      "phase":"init",
      "result":{"clear":false,"missing":[],"refusal":"","roundsG":{"#bigint":"0"},"roundsH":{"#bigint":"0"},"rows":[],"state":"","stop":false,"violations":[],"visitsG":{"#bigint":"0"},"visitsH":{"#bigint":"0"}},
      "rows":[]
    },
    {
      "#meta":{"index":1},
      "baseline":{"fence":{"#bigint":"0"},"output":{"clear":false,"missing":[],"refusal":"","roundsG":{"#bigint":"0"},"roundsH":{"#bigint":"0"},"rows":[],"state":"","stop":false,"violations":[],"visitsG":{"#bigint":"0"},"visitsH":{"#bigint":"0"}},"phase":"ready","version":{"#bigint":"1"}},
      "durable":{"fence":{"#bigint":"0"},"output":{"clear":false,"missing":[],"refusal":"","roundsG":{"#bigint":"0"},"roundsH":{"#bigint":"0"},"rows":[],"state":"","stop":false,"violations":[],"visitsG":{"#bigint":"0"},"visitsH":{"#bigint":"0"}},"phase":"ready","version":{"#bigint":"1"}},
      "fixture":"first",
      "input":{"edge":"","fixture":"first","kind":"","op":"select","row":{"execution":"","finding":"","gate":"","stepId":"","verdict":""}},
      "phase":"append",
      "result":{"clear":false,"missing":[],"refusal":"","roundsG":{"#bigint":"0"},"roundsH":{"#bigint":"0"},"rows":[],"state":"","stop":false,"violations":[],"visitsG":{"#bigint":"0"},"visitsH":{"#bigint":"0"}},
      "rows":[]
    },
    {
      "#meta":{"index":2},
      "baseline":{"fence":{"#bigint":"0"},"output":{"clear":false,"missing":[],"refusal":"","roundsG":{"#bigint":"0"},"roundsH":{"#bigint":"0"},"rows":[],"state":"","stop":false,"violations":[],"visitsG":{"#bigint":"0"},"visitsH":{"#bigint":"0"}},"phase":"ready","version":{"#bigint":"1"}},
      "durable":{"fence":{"#bigint":"0"},"output":{"clear":false,"missing":[],"refusal":"","roundsG":{"#bigint":"0"},"roundsH":{"#bigint":"0"},"rows":[],"state":"","stop":false,"violations":[],"visitsG":{"#bigint":"0"},"visitsH":{"#bigint":"0"}},"phase":"ready","version":{"#bigint":"1"}},
      "fixture":"first",
      "input":{"edge":"","fixture":"","kind":"","op":"assess","row":{"execution":"","finding":"","gate":"","stepId":"","verdict":""}},
      "phase":"assessed",
      "result":{"clear":false,"missing":[],"refusal":"","roundsG":{"#bigint":"0"},"roundsH":{"#bigint":"0"},"rows":[],"state":"running","stop":false,"violations":[],"visitsG":{"#bigint":"0"},"visitsH":{"#bigint":"0"}},
      "rows":[]
    },
    {
      "#meta":{"index":3},
      "baseline":{"fence":{"#bigint":"0"},"output":{"clear":false,"missing":[],"refusal":"","roundsG":{"#bigint":"0"},"roundsH":{"#bigint":"0"},"rows":[],"state":"","stop":false,"violations":[],"visitsG":{"#bigint":"0"},"visitsH":{"#bigint":"0"}},"phase":"ready","version":{"#bigint":"1"}},
      "durable":{"fence":{"#bigint":"1"},"output":{"clear":false,"missing":[],"refusal":"","roundsG":{"#bigint":"0"},"roundsH":{"#bigint":"0"},"rows":[],"state":"running","stop":false,"violations":[],"visitsG":{"#bigint":"0"},"visitsH":{"#bigint":"0"}},"phase":"running","version":{"#bigint":"2"}},
      "fixture":"first",
      "input":{"edge":"","fixture":"","kind":"","op":"commit","row":{"execution":"","finding":"","gate":"","stepId":"","verdict":""}},
      "phase":"first_running",
      "result":{"clear":false,"missing":[],"refusal":"","roundsG":{"#bigint":"0"},"roundsH":{"#bigint":"0"},"rows":[],"state":"running","stop":false,"violations":[],"visitsG":{"#bigint":"0"},"visitsH":{"#bigint":"0"}},
      "rows":[]
    }
  ]
}`

@(test)
taskproof_main_one_admits_through_native_history :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	dir, ok := test_directory(t, a)
	if !ok do return
	defer testing.expect_value(t, os.remove_all(dir), os.Error(nil))
	path, alloc := strings.concatenate({dir, "/first.itf.json"}, a)
	if !testing.expect(t, alloc == nil) do return

	if !write_witness(t, path, FIRST_ADMISSION) do return
	testing.expect_value(t, run_cli({"one", "History", path}), 0)

	// Preserve every input and perturb the final expected phase. The same
	// production admission must run and the comparator must return exit 1.
	changed, replaced := strings.replace_all(FIRST_ADMISSION, `"phase":"first_running"`, `"phase":"terminal"`, a)
	if !testing.expect(t, replaced) || !write_witness(t, path, changed) do return
	testing.expect_value(t, run_cli({"one", "History", path}), 1)

	// The last operation is unsupported. Reject the entire file at preflight.
	changed, replaced = strings.replace_all(FIRST_ADMISSION, `"op":"commit"`, `"op":"refactor"`, a)
	if !testing.expect(t, replaced) || !write_witness(t, path, changed) do return
	testing.expect_value(t, run_cli({"one", "History", path}), 2)
}

@(test)
taskproof_main_preflight_rejects_malformed_envelopes_and_rows :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	for change in ([?][2]string{
		{`"states":[`, `"loop":0,"states":[`},
		{`"format":"ITF"`, `"format":"ITF","seed":12346`},
		{`"source":"tests/taskproof/History.qnt"`, `"source":"tests/taskproof/Authority.qnt"`},
		{`"index":3`, `"index":2`},
		{`"op":"commit"`, `"op":"init"`},
		{`"op":"commit"`, `"op":"commit","op":"rollback"`},
		{`"visitsG":{"#bigint":"0"}`, `"visitsG":{"#bigint":"18446744073709551616"}`},
		{`"visitsG":{"#bigint":"0"}`, `"visitsG":0`},
		{`"finding":""`, `"finding":[]`},
	}) {
		changed, replaced := strings.replace_all(FIRST_ADMISSION, change[0], change[1], a)
		if !testing.expectf(t, replaced, "missing test operand %s", change[0]) do continue
		_, ok := preflight(.History, "malformed.itf.json", transmute([]byte)changed, 4)
		testing.expectf(t, !ok, "accepted %s", change[1])
	}
	changed, replaced := strings.replace_all(FIRST_ADMISSION, `"format":"ITF"`, `"format":"ITF","seed":12345`, a)
	if !testing.expect(t, replaced) do return
	rows, ok := preflight(.History, "matching-seed.itf.json", transmute([]byte)changed, 4)
	testing.expect(t, ok)
	testing.expect_value(t, rows, 4)
}

@(test)
taskproof_main_traces_rejects_missing_and_extra_inventory :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	dir, ok := test_directory(t, a)
	if !ok do return
	defer testing.expect_value(t, os.remove_all(dir), os.Error(nil))
	testing.expect_value(t, run_cli({"traces", "History", dir, dir}), 2)
	path, alloc := strings.concatenate({dir, "/unexpected.itf.json"}, a)
	if !testing.expect(t, alloc == nil) || !write_witness(t, path, FIRST_ADMISSION) do return
	testing.expect_value(t, run_cli({"traces", "History", dir, dir}), 2)
}

// TMPDIR is private per the coordinator's test invocation.
test_directory :: proc(t: ^testing.T, a: mem.Allocator) -> (string, bool) {
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil && string(tmp) != "") do return "", false
	path, alloc := strings.concatenate({string(tmp), "/taskproof-main.XXXXXX"}, a)
	if !testing.expect(t, alloc == nil) do return "", false
	template, alloc_error := strings.clone_to_cstring(path, a)
	if !testing.expect(t, alloc_error == nil) do return "", false
	dir := posix.mkdtemp(cast([^]u8)template)
	if !testing.expect(t, dir != nil) do return "", false
	return string(dir), true
}

write_witness :: proc(t: ^testing.T, path, value: string) -> bool {
	file, open_error := os.open(path, os.O_WRONLY | os.O_CREATE | os.O_TRUNC, {.Read_User, .Write_User})
	if !testing.expect_value(t, open_error, os.Error(nil)) do return false
	written, write_error := os.write(file, transmute([]byte)value)
	closed := os.close(file)
	ok := testing.expect_value(t, closed, os.Error(nil))
	complete := testing.expect(t, write_error == nil && written == len(value))
	return ok && complete
}
