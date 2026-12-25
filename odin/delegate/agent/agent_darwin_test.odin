#+test
package delegateagent

import delegate "../"
import "../../adapter"
import miko "../../../vendor/miko/agent"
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
