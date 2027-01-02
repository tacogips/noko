#+test
package delegateagent

import delegate "../"
import "../../adapter"
import miko "../../../vendor/miko/agent"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// Written from the route table of docs/migration/noko-full-access.md.
@(test)
test_access_table :: proc(t: ^testing.T) {
	Row :: struct {
		agent:                    delegate.Agent,
		read, write, full: bool,
	}
	rows := []Row {
		{.Claude_Code, true, true, true},
		{.Codex, true, true, true},
		{.Antigravity, false, false, true},
		{.Cursor, true, false, true},
		{.Pi_Rpc, true, false, true},
		{.Cursor_Acp, false, false, true},
		{.Kiro_Acp, false, false, true},
		{.OpenCode_Acp, false, false, true},
		{.Muse_Acp, false, false, true},
	}
	for r in rows {
		testing.expectf(t, (check(r.agent, .Read_Only, "/nope", "", "") != .Access_Unsupported) == r.read, "%v read", r.agent)
		testing.expectf(t, (check(r.agent, .Workspace_Write, "/nope", "", "") != .Access_Unsupported) == r.write, "%v write", r.agent)
		testing.expectf(t, (check(r.agent, .Danger_Full_Access, "/nope", "", "") != .Access_Unsupported) == r.full, "%v full", r.agent)
	}
}

@(private)
folder :: proc(path: string, mode: u16) {
	name := strings.clone_to_cstring(path, context.temp_allocator)
	_ = posix.mkdir(name, transmute(posix.mode_t)mode)
	_ = posix.chmod(name, transmute(posix.mode_t)mode)
}

@(test)
test_path_refusals :: proc(t: ^testing.T) {
	made, err := os.make_directory_temp("", "delegate-agent-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(made)
	defer os.remove_all(made)
	buf: [posix.PATH_MAX]u8
	root := string(posix.realpath(strings.clone_to_cstring(made, context.temp_allocator), raw_data(buf[:])))
	work := strings.concatenate({root, "/work"}, context.temp_allocator)
	open_dir := strings.concatenate({root, "/open"}, context.temp_allocator)
	inner := strings.concatenate({work, "/home"}, context.temp_allocator)
	exe := strings.concatenate({root, "/agy"}, context.temp_allocator)
	other := strings.concatenate({root, "/claude"}, context.temp_allocator)
	link := strings.concatenate({root, "/link"}, context.temp_allocator)
	folder(work, 0o700)
	folder(inner, 0o700)
	folder(open_dir, 0o755)
	for p in ([]string{exe, other}) {
		testing.expect(t, os.write_entire_file(p, "#!/bin/sh\n") == nil)
		_ = posix.chmod(strings.clone_to_cstring(p, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	}
	_ = posix.symlink(strings.clone_to_cstring(other, context.temp_allocator), strings.clone_to_cstring(link, context.temp_allocator))

	testing.expect_value(t, check(.Claude_Code, .Read_Only, other, open_dir, inner), Check.Ok)
	testing.expect_value(t, check(.Claude_Code, .Read_Only, link, open_dir, inner), Check.Executable)
	testing.expect_value(t, check(.Claude_Code, .Read_Only, "claude", open_dir, inner), Check.Executable)
	testing.expect_value(t, check(.Claude_Code, .Read_Only, other, "", inner), Check.Working_Dir)
	testing.expect_value(t, check(.Claude_Code, .Read_Only, other, work, "/nope"), Check.Home)
	testing.expect_value(t, check(.Codex, .Read_Only, other, work, inner), Check.Ok)
	testing.expect_value(t, check(.Codex, .Read_Only, other, open_dir, inner), Check.Working_Dir)
	testing.expect_value(t, check(.Codex, .Read_Only, other, work, open_dir), Check.Home)
	testing.expect_value(t, check(.Antigravity, .Danger_Full_Access, exe, work, ""), Check.Ok)
	testing.expect_value(t, check(.Antigravity, .Danger_Full_Access, other, work, ""), Check.Executable)
	testing.expect_value(t, check(.Antigravity, .Danger_Full_Access, exe, open_dir, ""), Check.Working_Dir)
	for a in ([]delegate.Agent{.Cursor, .Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp}) {
		testing.expect_value(t, check(a, .Danger_Full_Access, other, "", ""), Check.Ok)
		// Not empty.
		testing.expect_value(t, check(a, .Danger_Full_Access, other, work, ""), Check.Working_Dir)
	}
}

@(test)
test_usage_unavailable_keeps_the_answer :: proc(t: ^testing.T) {
	// A report without any field is not turned into a made-up line, and the
	// answer of the same turn is kept.
	for a in delegate.Agent {
		line := usage_line(a, miko.Usage{}, context.allocator)
		testing.expectf(t, line == "", "%v: %q", a, line)
		delete(line)
	}
	turn := Turn{agent = .Claude_Code}
	outcome := adapter.Step_Outcome{reason = .None, result_text = strings.clone("kept"), evidence = adapter.ALL_EVIDENCE}
	settle_outcome(&turn, &outcome, context.allocator)
	defer release(&turn.result, context.allocator)
	testing.expect_value(t, turn.result.answer, "kept")
	testing.expect_value(t, turn.result.usage, "")
	testing.expect(t, turn.result.facts.succeeded && turn.result.facts.full_evidence)
}

// Every allocation fails; frees reach the allocator that made the block.
@(private = "file")
refusing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	backing := (^mem.Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		return nil, .Out_Of_Memory
	}
	return backing.procedure(backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
test_a_failing_allocator_never_loses_a_successful_answer :: proc(t: ^testing.T) {
	Row :: struct {
		bytes: int,
		state: delegate.State,
	}
	rows := []Row{{5, .Completed}, {delegate.MAX_ANSWER_BYTES + 1, .Truncated}}
	for row in rows {
		text, err := make([]u8, row.bytes)
		if !testing.expect(t, err == nil) {return}
		for &c, i in text {c = 'a' + u8(i % 26)}
		backing := context.allocator
		refusing := mem.Allocator{refusing_proc, &backing}
		turn := Turn{agent = .Claude_Code}
		outcome := adapter.Step_Outcome{reason = .None, result_text = string(text), evidence = adapter.ALL_EVIDENCE}
		// The usage line cannot be built either; only it may be missing.
		outcome.usage.present = {.Input}
		settle_outcome(&turn, &outcome, refusing)
		testing.expect_value(t, delegate.result_of(turn.result.facts), row.state)
		testing.expect_value(t, turn.result.facts.answer_bytes, row.bytes)
		testing.expect_value(t, len(turn.result.answer), row.bytes)
		testing.expect(t, raw_data(turn.result.answer) == raw_data(text), "the answer was copied")
		if len(turn.result.answer) == row.bytes {
			testing.expect_value(t, turn.result.answer[0], u8('a'))
			testing.expect_value(t, turn.result.answer[row.bytes - 1], u8('a' + (row.bytes - 1) % 26))
		}
		testing.expect_value(t, turn.result.usage, "")
		testing.expect_value(t, outcome.result_text, "")
		// One release for the one allocation.
		release(&turn.result, backing)
	}
}
