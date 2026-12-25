#+test
#+build darwin
package main

// Host composition of `noko run` and `noko workflow-call`. Every case here is
// refused or decoded before any file, catalog, store or process is opened.

import directrun "../../directrun"
import nl "../../nodecatalog/local"
import pdfcli "../../pdfcli"
import runhome "../../runhome"
import runhost "../../runhost"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import "core:testing"

// Refuses the allocations of one size and counts them.
@(private = "file")
Refusal :: struct {
	size, refused: int,
}

@(private = "file")
refuse_size :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	r := (^Refusal)(data)
	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && size == r.size {
		r.refused += 1
		return nil, .Out_Of_Memory
	}
	return runtime.heap_allocator_proc(nil, mode, size, alignment, old_memory, old_size, loc)
}

// A new private folder below the temporary directory, links resolved.
@(private = "file")
private_folder :: proc(t: ^testing.T, buf: ^[posix.PATH_MAX + 1]u8) -> (string, bool) {
	made, err := os.make_directory_temp("", "noko-b039-*", context.temp_allocator)
	if !testing.expect(t, err == nil) {return "", false}
	source: [posix.PATH_MAX + 1]u8
	copy(source[:posix.PATH_MAX], made)
	resolved := posix.realpath(cstring(raw_data(source[:])), raw_data(buf[:]))
	if !testing.expect(t, resolved != nil) {return "", false}
	return string(resolved), true
}

@(private = "file")
entries :: proc(t: ^testing.T, path: string) -> int {
	found, err := os.read_all_directory_by_path(path, context.allocator)
	if !testing.expect(t, err == nil) {return -1}
	defer os.file_info_slice_delete(found, context.allocator)
	return len(found)
}

@(test)
direct_allocation_failures_refuse_before_any_effect :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	store, made := private_folder(t, &buf)
	if !made {return}
	// Both refusals precede the home folder and every catalog and store.
	routes := [?][]string{
		{"b039-absent-workflow"},
		{"--store", store, "--run-id", "1", "--catalog-snapshot", "0123456789abcdef0123456789abcdef/w/1"},
	}
	for args in routes {
		refusal := Refusal{size = size_of(Direct_Variables)}
		previous := context.allocator
		context.allocator = {procedure = refuse_size, data = &refusal}
		code := direct_run_main(args)
		context.allocator = previous
		testing.expect_value(t, code, 1)
		testing.expect_value(t, refusal.refused, 1)
		testing.expect_value(t, entries(t, store), 0)
	}
}

@(test)
session_allocation_failures_refuse_before_any_effect :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	home, made := private_folder(t, &buf)
	if !made {return}
	n, failure := runhome.reserve(home)
	if !testing.expect(t, failure.reason == .None && n == 1) {return}
	// An empty private journal is enough for resume to reach its request.
	path_buf: [runhome.MAX_NAME + posix.PATH_MAX]u8
	run_path, rooted := runhome.root(home, n, path_buf[:])
	if !testing.expect(t, rooted) {return}
	// The store folder of run 1 is its number in sixteen hex digits.
	store := fmt.tprintf("%s/%s", run_path, "0000000000000001")
	if !testing.expect(t, os.make_directory(store, {.Read_User, .Write_User, .Execute_User}) == nil) {return}
	journal := fmt.tprintf("%s/journal", store)
	if !testing.expect(t, os.write_entire_file(journal, []u8{}, {.Read_User, .Write_User}) == nil) {return}
	facts, inspected := runhome.inspect(home, n)
	if !testing.expect(t, inspected.reason == .None && facts.private && facts.journal) {return}

	Site :: struct {args: []string, size: int}
	sites := [?]Site{
		{{"list"}, size_of(runhost.Report)},
		{{"latest"}, size_of(runhost.Report)},
		{{"show", "1"}, size_of(runhost.Report)},
		{{"resume", "1"}, 4 * size_of(string)},
	}
	for site in sites {
		refusal := Refusal{size = site.size}
		previous := context.allocator
		context.allocator = {procedure = refuse_size, data = &refusal}
		code := default_session_at(home, site.args)
		context.allocator = previous
		testing.expect_value(t, code, 1)
		testing.expect_value(t, refusal.refused, 1)
		testing.expect_value(t, entries(t, store), 1)
		info, err := os.stat(journal, context.temp_allocator)
		testing.expect(t, err == nil && info.size == 0)
	}
}

// What reached the sink, and what the builder was given.
@(private = "file")
Report_Record :: struct {
	text:         [1024]u8,
	n, sends:     int,
	calls, fail:  int, // builder allocations seen, and the one that fails
	refused:      bool,
	broken_sink:  bool,
}

@(private = "file")
record_sink :: proc(stream: pdfcli.Stream, data: string) -> bool {
	r := (^Report_Record)(context.user_ptr)
	r.sends += 1
	r.n = copy(r.text[:], data)
	return !r.broken_sink
}

@(private = "file")
refuse_nth :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	r := (^Report_Record)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		r.calls += 1
		if r.calls == r.fail {
			r.refused = true
			return nil, .Out_Of_Memory
		}
	}
	return runtime.heap_allocator_proc(nil, mode, size, alignment, old_memory, old_size, loc)
}

// A builder that cannot grow sends nothing, whichever allocation fails.
@(test)
a_session_report_is_sent_whole_or_not_at_all :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	home, made := private_folder(t, &buf)
	if !made {return}
	n, failure := runhome.reserve(home)
	if !testing.expect(t, failure.reason == .None && n == 1) {return}
	path_buf: [runhome.MAX_NAME + posix.PATH_MAX]u8
	run_path, rooted := runhome.root(home, n, path_buf[:])
	if !testing.expect(t, rooted) {return}
	store := fmt.tprintf("%s/%s", run_path, "0000000000000001")
	if !testing.expect(t, os.make_directory(store, {.Read_User, .Write_User, .Execute_User}) == nil) {return}
	journal := fmt.tprintf("%s/journal", store)
	if !testing.expect(t, os.write_entire_file(journal, []u8{}, {.Read_User, .Write_User}) == nil) {return}

	// An empty journal names no workflow and cannot be read.
	row := `{"sessionId":"1","workflowId":null,"status":"unreadable"`
	table := "SESSION\tWORKFLOW\tSTATUS\n1\t-\tUnreadable\n"
	Case :: struct {args: []string, want: string}
	cases := [?]Case {
		{{"list"}, table},
		{{"latest"}, table},
		{{"list", "--output", "json"}, fmt.tprintf("[%s}]\n", row)},
		{{"latest", "--output", "json"}, fmt.tprintf("%s}\n", row)},
		{{"show", "1"}, fmt.tprintf("run: 1\nworkflow: -\nversion: -\nstatus: unreadable\nstore: %s\n", run_path)},
		{{"show", "1", "--output", "json"}, fmt.tprintf("%s,\"version\":null,\"store\":\"%s\"}}\n", row, run_path)},
	}
	for c in cases {
		grown := 0
		for fail in 1 ..= 32 {
			r := Report_Record{fail = fail}
			context.user_ptr = &r
			code := default_session_at(home, c.args, {builder = {refuse_nth, &r}, sink = record_sink})
			if r.refused {
				testing.expectf(t, code == 1 && r.sends == 0, "%v allocation %d: exit %d, %d sends", c.args, fail, code, r.sends)
				grown = fail
				continue
			}
			testing.expect_value(t, code, 0)
			testing.expect_value(t, r.sends, 1)
			testing.expect_value(t, string(r.text[:r.n]), c.want)
			break
		}
		// The first allocation and at least one later growth were refused.
		testing.expectf(t, grown >= 2, "%v: only %d allocations", c.args, grown)
	}
	r := Report_Record{broken_sink = true}
	context.user_ptr = &r
	testing.expect_value(t, default_session_at(home, {"list"}, {sink = record_sink}), 1)
}

// A node report is sent once and whole, or not at all. The private folder has no
// sources of its own, so the rows are the built-in kinds.
@(test)
a_node_report_is_sent_whole_or_not_at_all :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	home, made := private_folder(t, &buf)
	if !made {return}
	roots := nl.Roots{cwd = home, home = home}

	table := "ACTION ID" + "                               " + " TYPE\n" +
		"agent" + "                                   " + " action\n" +
		"fail" + "                                    " + " action\n" +
		"literal" + "                                 " + " action\n" +
		"pass" + "                                    " + " action\n"
	Case :: struct {action: string, tail: []string, want: string}
	cases := [?]Case {
		{"list", {}, "agent\nfail\nliteral\npass\n"},
		{"list", {"--output", "table"}, table},
		{"list", {"--output", "json"}, `{"nodes":["agent","fail","literal","pass"]}` + "\n"},
		{"search", {"a"}, "agent\nfail\nliteral\npass\n"},
		{"search", {"ss", "--output", "table"}, "ACTION ID" + "                               " + " TYPE\n" +
			"pass" + "                                    " + " action\n"},
		{"search", {"a", "--output", "json"}, `{"nodes":["agent","fail","literal","pass"]}` + "\n"},
		{"search", {"zzz", "--output", "json"}, `{"nodes":[]}` + "\n"},
	}
	for c in cases {
		grown := 0
		for fail in 1 ..= 32 {
			r := Report_Record{fail = fail}
			context.user_ptr = &r
			code := node_catalog_at(c.action, c.tail, roots, {builder = {refuse_nth, &r}, sink = record_sink})
			if r.refused {
				testing.expectf(t, code != 0 && r.sends == 0, "%s %v allocation %d: exit %d, %d sends", c.action, c.tail, fail, code, r.sends)
				grown = fail
				continue
			}
			testing.expect_value(t, code, 0)
			testing.expect_value(t, r.sends, 1)
			testing.expect_value(t, string(r.text[:r.n]), c.want)
			break
		}
		// The first allocation and at least one later growth were refused.
		testing.expectf(t, grown >= 2, "%s %v: only %d allocations", c.action, c.tail, grown)
	}
	// An empty text report is a success that sends nothing.
	r: Report_Record
	context.user_ptr = &r
	testing.expect_value(t, node_catalog_at("search", {"zzz"}, roots, {sink = record_sink}), 0)
	testing.expect_value(t, r.sends, 0)
	r = {broken_sink = true}
	testing.expect_value(t, node_catalog_at("list", {}, roots, {sink = record_sink}), 1)
}

@(private = "file")
merged_value :: proc(v: ^Direct_Variables, name: string) -> string {
	for pair in v.merged.pairs[:v.merged.n] {
		if pair.name == name {return pair.value}
	}
	return "<absent>"
}

@(test)
direct_run_refusals_exit_two :: proc(t: ^testing.T) {
	testing.expect_value(t, direct_run_main({"w.json", "--mock-scenario", "m"}), 2)
	testing.expect_value(t, direct_run_main({"w.json", "--timeout-ms", "1", "--deadline-ms", "1"}), 2)
	testing.expect_value(t, workflow_call_main({"a", "b", "--endpoint", "u"}), 2)
	testing.expect_value(t, workflow_call_main({"a", "b", "--message-json", "1", "--message-file", "f"}), 2)
}

@(test)
direct_variables_keep_precedence :: proc(t: ^testing.T) {
	o, refusal := directrun.parse_run({
		"--store", "/s", "--run-id", "1", "--catalog-snapshot", "0123456789abcdef0123456789abcdef/w/1",
		"--var", "b=var", "--var", `c="quoted"`, "--var", "d={not json",
		"--variables", `{"a":"inline","b":"inline","message":"hello"}`,
	})
	testing.expect_value(t, refusal.code, directrun.Code.None)
	v := new(Direct_Variables)
	defer free(v)
	defer direct_release_variables(v)
	testing.expect_value(t, direct_load_variables(&o, v), 0)
	testing.expect_value(t, merged_value(v, "a"), "inline")
	testing.expect_value(t, merged_value(v, "b"), "var")
	testing.expect_value(t, merged_value(v, "c"), "quoted")
	testing.expect_value(t, merged_value(v, "d"), "{not json")
	testing.expect_value(t, merged_value(v, "message"), "hello")
}

@(test)
direct_variables_refuse_non_text :: proc(t: ^testing.T) {
	bad := [?][2]string{
		{"--variables", `{"a":1}`},
		{"--variables", `[]`},
		{"--variables", `{"a":"1","a":"2"}`},
		{"--variables", `{"message":{}}`},
		{"--var", "a=1"},
		{"--var", "a=true"},
		{"--var", "noequals"},
	}
	for pair in bad {
		o, refusal := directrun.parse_run({
			"--store", "/s", "--run-id", "1", "--catalog-snapshot", "0123456789abcdef0123456789abcdef/w/1",
			pair[0], pair[1],
		})
		testing.expect_value(t, refusal.code, directrun.Code.None)
		v := new(Direct_Variables)
		testing.expect_value(t, direct_load_variables(&o, v), 2)
		direct_release_variables(v)
		free(v)
	}
}
