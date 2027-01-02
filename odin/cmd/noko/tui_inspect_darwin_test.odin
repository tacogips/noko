#+test
#+build darwin
package main

import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import catalog "../../catalog"
import dc "../../definitioncli"
import tc "../../tuicontrol"

@(test)
inspection_options_refuse_partial_and_mutating_requests :: proc(t: ^testing.T) {
	cases := [][]string{
		{"--help", "--help"}, {"--profile-dir", "relative"}, {"--board", "/x"},
		{"--topic", "topic:local"}, {"--board", "/x", "--topic", "topic:../outside"},
		{"--board", "/x", "--topic", "topic:local", "--topics", "/t"},
		{"--bot", "0"}, {"--board", "/x", "--topic", "topic:local", "--topics", "/t", "--bot", "1_0"},
		{"--quota-fd", "0", "--route", "claude", "--source", "oauth"},
		{"--quota-fd", "3", "--route", "claude", "--source", "session"},
		{"--route", "claude", "--source", "oauth"}, {"--profile-dir", "/x", "--profile-dir", "/x"},
		{"--authorize-launch", "1"}, {"--control", "yes"}, {"--write", "yes"},
	}
	for words in cases {
		_, ok := inspect_parse(words)
		testing.expect(t, !ok)
	}
	cfg, ok := inspect_parse({"--topics", "/safe/topics", "--bot", "18446744073709551615", "--board", "/safe/board",
		"--topic", "topic:alpha", "--profile-dir", "/safe/profiles", "--quota-fd", "3", "--source", "oauth", "--route", "claude"})
	testing.expect(t, ok && cfg.board == "/safe/board" && cfg.topics == "/safe/topics")
}

@(private = "file")
Inspect_History_Probe :: struct {
	test: ^testing.T,
	history, content: int,
}

@(private = "file")
expect_inspection_caller :: proc(p: ^Inspect_History_Probe, caller: catalog.Caller) {
	testing.expect_value(p.test, caller, catalog.Caller{principal = "local", read = true, source = true})
	testing.expect(p.test, !caller.author && !caller.delete && !caller.activate && !caller.deactivate && !caller.consolidate)
}

@(private = "file")
inspect_history_probe :: proc(owner: ^catalog.Owner, caller: catalog.Caller, id: string, a: mem.Allocator) -> (catalog.Definition_CLI_History, catalog.Error) {
	p := cast(^Inspect_History_Probe)owner
	expect_inspection_caller(p, caller)
	p.history += 1
	history := catalog.Definition_CLI_History{rows = make([dynamic]dc.Row, a), cursor = 2}
	if !dc.push(&history.rows, id, 0, 1) || !dc.push(&history.rows, id, 1, 2) {
		catalog.release_definition_cli_history(&history)
		return {}, .Out_Of_Memory
	}
	return history, .None
}

@(private = "file")
inspect_content_probe :: proc(owner: ^catalog.Owner, caller: catalog.Caller, id: string, version: i64, a: mem.Allocator) -> ([]u8, catalog.Digest, catalog.Error) {
	p := cast(^Inspect_History_Probe)owner
	expect_inspection_caller(p, caller)
	p.content += 1
	testing.expect_value(p.test, id, "workflow")
	text := `{"id":"workflow","n":1}` if version == 1 else `{"id":"workflow","n":2}`
	copy_text, err := strings.clone(text, a)
	if err != nil {return nil, {}, .Out_Of_Memory}
	return transmute([]u8)copy_text, {}, .None
}

@(test)
inspection_history_and_both_diff_reads_use_read_source_only :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	probe := Inspect_History_Probe{test = t}
	owner := cast(^catalog.Owner)&probe
	history, err := inspection_history(owner, "workflow", a, inspect_history_probe)
	if !testing.expect_value(t, err, catalog.Error.None) {return}
	defer catalog.release_definition_cli_history(&history)
	equal, ee := inspection_compare(owner, &history, "workflow", 1, 1, a, inspect_content_probe)
	testing.expect(t, equal && ee == .None)
	equal, ee = inspection_compare(owner, &history, "workflow", 1, 2, a, inspect_content_probe)
	testing.expect(t, !equal && ee == .None)
	equal, ee = inspection_compare(owner, &history, "workflow", 1, 3, a, inspect_content_probe)
	testing.expect(t, !equal && ee == .Missing)
	testing.expect_value(t, probe.history, 1)
	testing.expect_value(t, probe.content, 4)
	page: [1]i64
	count, ok := inspection_versions(&history, "workflow", 2, page[:])
	testing.expect(t, count == 1 && ok && page[0] == 1)
}

@(test)
inspection_stamp_requires_session_pane_subject_cursor_and_ticket :: proc(t: ^testing.T) {
	active := tc.Inspect_Stamp{session = 3}
	testing.expect(t, tc.inspect_request(&active, .Workflows, tc.inspect_key(.Workflow, "same"), 4))
	testing.expect(t, tc.inspect_current(active, active))
	stale := active
	stale.session += 1
	testing.expect(t, !tc.inspect_current(active, stale))
	stale = active
	stale.pane = .Work
	testing.expect(t, !tc.inspect_current(active, stale))
	stale = active
	stale.subject.identity[0] = 1
	testing.expect(t, !tc.inspect_current(active, stale))
	stale = active
	stale.cursor -= 1
	testing.expect(t, !tc.inspect_current(active, stale))
	stale = active
	stale.ticket += 1
	testing.expect(t, !tc.inspect_current(active, stale))
	active.ticket = max(u64)
	testing.expect(t, !tc.inspect_request(&active, .Workflows, {}, 0))
}
