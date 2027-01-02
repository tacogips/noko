#+test
package researchcli

import rs "../research"
import store "../research/store"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(test)
tool_requires_one_exact_typed_request :: proc(t: ^testing.T) {
	valid :: `{"operation":"askRun","run":"18446744073709551615","question":"which steps","topic":"ops"}`
	parsed, ok := decode_tool(valid, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, parsed.run_id, max(u64))
	invalid := []string{
		`{"operation":"askRun","run":"7","\u0072un":"7","question":"x"}`,
		`{"operation":"askRun","run":"7","question":"x","grant":"allow"}`,
		`{"operation":"askRun","run":"7","question":"x"} {}`,
		`{"operation":"askRun","run":"7","question":"x",}`,
		`{"operation":"askRun","run":7,"question":"x"}`,
		`{"operation":"askRun","run":"07","question":"x"}`,
		`{"operation":"askRun","run":"18446744073709551616","question":"x"}`,
		`{"operation":"askRun","run":"7","question":"\u0000"}`,
		"{\"operation\":\"askRun\",\"run\":\"7\",\"question\":\"\xff\"}",
	}
	for wire in invalid {
		_, accepted := decode_tool(wire, context.temp_allocator)
		testing.expect(t, !accepted)
	}
	succeeded := false
	for budget in 0..<32 {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
		defer virtual.arena_destroy(&arena)
		fault := Tool_Alloc_Cut{backing = virtual.arena_allocator(&arena), remaining = budget}
		allocator := mem.Allocator{procedure = tool_cut_allocate, data = &fault}
		_, decoded := decode_tool(valid, allocator)
		if decoded {
			testing.expect(t, !fault.refused)
			succeeded = true
			break
		}
		testing.expect(t, fault.refused)
	}
	testing.expect(t, succeeded)
}

@(private = "file")
Tool_Alloc_Cut :: struct {
	backing: mem.Allocator,
	remaining: int,
	refused: bool,
}

@(private = "file")
tool_cut_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                         old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	cut := cast(^Tool_Alloc_Cut)data
	if size > 0 && (mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed) {
		if cut.remaining == 0 {
			cut.refused = true
			return nil, .Out_Of_Memory
		}
		cut.remaining -= 1
	}
	return cut.backing.procedure(cut.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
run_source_requires_one_exact_key :: proc(t: ^testing.T) {
	stamp := rs.Run_Stamp{id = 7, inode = 12, revision = 3, size = 2}
	buffer: [rs.RUN_KEY_BYTES]u8
	key := rs.run_key(1, "topic:ops", {7, 42}, stamp, "{}", &buffer)
	testing.expect(t, rs.run_key_valid(key))
	testing.expect(t, rs.run_publication_allowed(true, true, true, key, {key}))
	testing.expect(t, !rs.run_publication_allowed(true, false, true, key, {key}))
	testing.expect(t, !rs.run_publication_allowed(true, true, false, key, {key}))
	testing.expect(t, !rs.run_publication_allowed(true, true, true, key, {key, key}))
	testing.expect(t, !rs.run_publication_allowed(true, true, true, key, {}))
	_, _, note := rs.doc_key_parse(key)
	testing.expect(t, !note)
}

@(test)
run_reply_with_plan_cannot_publish :: proc(t: ^testing.T) {
	replies := [2]string{
		`{"answer_markdown":"text","cited_doc_keys":[],"needs_research_drone":false,"research_plan":"investigate"}`,
		`{"answer_markdown":"text","cited_doc_keys":[],"needs_research_drone":true,"research_plan":"investigate"}`,
	}
	for reply in replies {
		answer, plan, problem := decode_answer(reply, {}, run_only = true)
		defer answer_release(&answer)
		defer delete(plan)
		testing.expect(t, problem != "" && answer.markdown == "" && plan == "")
	}
}

@(test)
run_cancel_callback_observes_terminal_attempt :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "research-callback-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(root)
	defer os.remove_all(root)
	dir, copied := strings.clone_to_cstring(root, context.temp_allocator)
	if !testing.expect(t, copied == nil && posix.chmod(dir, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	thread := new_ref()
	id := new_ref()
	run := Run{thread = thread, id = id, tracked = true}
	digest := input_digest({"ask", "q", "topic:ops", ""}, &run.digest)
	run.request = {id = string(run.id.bytes[:]), owner = 7, op = .Ask, input = digest}
	if !testing.expect_value(t, store.begin_attempt(root, run.request, thread, "topic:ops", 0, true, ""), store.Error.None) {return}
	// lifetime: the synchronous callback borrows bound and run only during this test.
	bound := Binding{active = &run}
	bound.dirs[.Store].path = root
	testing.expect(t, !cancel_requested(&bound))
	_, cancelled := store.cancel_attempt(root, 7, thread, id, new_ref())
	testing.expect_value(t, cancelled, store.Error.None)
	testing.expect(t, cancel_requested(&bound))
	testing.expect_value(t, attempt_problem(&bound), "cancelled")
}

when #config(RESEARCH_TURN_CLI_ASAN_SHIM, false) && .Address in ODIN_SANITIZER_FLAGS {
	@(export, link_name = "__asan_version_mismatch_check_v8")
	turn_asan_version_check :: proc "c" () {}
}
