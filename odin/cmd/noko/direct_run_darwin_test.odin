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
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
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

@(private = "file")
Show_Record :: struct {
	text:                   []byte, // borrowed from the test for the synchronous call
	stream:                 pdfcli.Stream,
	sends, raw_n, copied_n: int,
	overflow:               bool,
}

@(private = "file")
show_sink :: proc(stream: pdfcli.Stream, data: string) -> bool {
	r := (^Show_Record)(context.user_ptr)
	r.stream = stream
	r.sends += 1
	r.raw_n = len(data)
	r.copied_n = copy(r.text, data)
	r.overflow = r.copied_n != r.raw_n
	return !r.overflow
}

@(private = "file")
session_fixture_call :: proc(home: string, args: []string, io: Session_IO, record: rawptr) -> int {
	previous := context.user_ptr
	defer context.user_ptr = previous
	context.user_ptr = record
	return default_session_at(home, args, io)
}

@(private = "file")
session_fixture_report :: proc(
	t: ^testing.T, home: string, args: []string, want: string,
	show: ^Show_Record = nil, sweep := false,
) -> bool {
	last := 32 if sweep else 1
	for fail in 1 ..= last {
		r := Report_Record{fail = fail}
		io := Session_IO{sink = record_sink}
		record := rawptr(&r)
		if sweep {io.builder = {refuse_nth, &r}}
		if show != nil {
			buf := show.text
			show^ = {text = buf}
			io.sink, record = show_sink, rawptr(show)
		} else if !testing.expect(t, len(want) < len(r.text)) {
			return false
		}
		code := session_fixture_call(home, args, io, record)
		sends := show.sends if show != nil else r.sends
		if r.refused {
			testing.expectf(t, code == 1 && sends == 0, "%v allocation %d: exit %d, %d sends", args, fail, code, sends)
			continue
		}
		if sweep {
			// The first allocation and at least one growth must have been refused.
			testing.expectf(t, fail >= 3, "%v: only %d allocations", args, fail - 1)
		}
		if !testing.expectf(t, code == 0 && sends == 1, "%v: exit %d, %d sends", args, code, sends) {
			return false
		}
		if show != nil {
			if !testing.expect(t, !show.overflow && show.stream == .Out && show.raw_n == len(want) &&
				show.copied_n == show.raw_n) {return false}
			return testing.expect_value(t, string(show.text[:show.copied_n]), want)
		}
		testing.expect_value(t, r.n, len(want))
		return testing.expect_value(t, string(r.text[:r.n]), want)
	}
	return testing.expectf(t, false, "%v: no successful send in %d attempts", args, last)
}

@(private = "file")
Session_Fixture_Run :: struct {
	n:                              u64,
	id, store, status, json_prefix: string,
}

@(private = "file")
SESSION_FIXTURE_RUNS :: "/.noko/nokoapp/runs"

@(private = "file")
SESSION_FIXTURE_CHILD :: `/q"\x`

@(private = "file")
SESSION_FIXTURE_REPORT_CAP :: 6 * 1024 + 128 // longest root plus literal show frame

@(private = "file")
session_fixture_copy :: proc(buf: []byte, used: ^int, parts: ..string) -> bool {
	for part in parts {
		if len(part) > len(buf) - used^ {return false}
		used^ += copy(buf[used^:], part)
	}
	return true
}

// The result borrows buf until its next use.
@(private = "file")
session_fixture_bytes :: proc(t: ^testing.T, buf: []byte, parts: ..string) -> string {
	used := 0
	if !testing.expect(t, session_fixture_copy(buf, &used, ..parts), "fixture bytes exceed buffer") {return ""}
	return string(buf[:used])
}

// The root borrows buf and must match the entire resolved HOME and decimal path.
@(private = "file")
session_fixture_root :: proc(t: ^testing.T, home: string, run: Session_Fixture_Run, buf: []byte) -> string {
	root, rooted := runhome.root(home, run.n, buf)
	base := len(home) + len(SESSION_FIXTURE_RUNS) + 1
	if !testing.expectf(t, rooted && len(root) <= 1023 && len(root) == base + len(run.id) &&
		root[:len(home)] == home && root[len(home):base] == SESSION_FIXTURE_RUNS + "/" &&
		root[base:] == run.id, "unexpected fixture root for %q run %s: %q", home, run.id, root) {return ""}
	return root
}

@(private = "file")
session_fixture_reserve :: proc(t: ^testing.T, home: string, run: Session_Fixture_Run) -> bool {
	n, failure := runhome.reserve(home)
	if !testing.expectf(t, failure.reason == .None && n == run.n,
		"reserve %s: got %d (%v)", run.id, n, failure.reason) {return false}
	root_buf: [1024]byte
	root := session_fixture_root(t, home, run, root_buf[:])
	if root == "" {return false}
	if run.store == "" {return true}

	path_buf: [posix.PATH_MAX]byte
	store := session_fixture_bytes(t, path_buf[:], root, "/", run.store)
	if store == "" || !testing.expect(t, os.make_directory(store, {.Read_User, .Write_User, .Execute_User}) == nil, store) {
		return false
	}
	journal := session_fixture_bytes(t, path_buf[:], root, "/", run.store, "/journal")
	return journal != "" && testing.expect(t, os.write_entire_file(journal, []byte{}, {.Read_User, .Write_User}) == nil, journal)
}

@(private = "file")
session_fixture_entries :: proc(t: ^testing.T, path: string, names: []string) {
	infos, err := os.read_all_directory_by_path(path, context.allocator)
	if !testing.expect(t, err == nil, path) {return}
	defer os.file_info_slice_delete(infos, context.allocator)
	testing.expectf(t, len(infos) == len(names), "%q: expected entries %v, got %d entries", path, names, len(infos))
	for name in names {
		found := false
		for info in infos {
			if info.name == name {
				found = true
				break
			}
		}
		testing.expectf(t, found, "%q: missing %q", path, name)
	}
}

@(private = "file")
session_fixture_tree :: proc(t: ^testing.T, home: string, runs: []Session_Fixture_Run) {
	path_buf: [posix.PATH_MAX]byte
	dir := session_fixture_bytes(t, path_buf[:], home, SESSION_FIXTURE_RUNS)
	if dir == "" {return}
	ids := [3]string{"1", "2", "3"}
	session_fixture_entries(t, dir, ids[:len(runs)])
	for run in runs {
		facts, failure := runhome.inspect(home, run.n)
		testing.expectf(t, failure.reason == .None && facts.present && facts.private &&
			facts.journal == (run.store != "") && facts.snapshot_n == 0, "run %s fixture facts changed", run.id)
		root_buf: [1024]byte
		root := session_fixture_root(t, home, run, root_buf[:])
		if root == "" {return}
		if run.store == "" {
			session_fixture_entries(t, root, {})
			continue
		}
		session_fixture_entries(t, root, {run.store})
		store := session_fixture_bytes(t, path_buf[:], root, "/", run.store)
		if store == "" {return}
		session_fixture_entries(t, store, {"journal"})
		journal := session_fixture_bytes(t, path_buf[:], root, "/", run.store, "/journal")
		if journal == "" {return}
		info, err := os.stat(journal, context.temp_allocator)
		testing.expect(t, err == nil && info.size == 0, journal)
	}
}

// Match the literal wire frame and substitute only the store path's escape bytes.
@(private = "file")
session_fixture_show_json :: proc(buf: []byte, prefix, root: string) -> string {
	used := 0
	if !session_fixture_copy(buf, &used, prefix) {return ""}
	digits := "0123456789abcdef"
	for i in 0 ..< len(root) {
		c := root[i]
		part := root[i:i+1]
		escape := [6]byte{'\\', 'u', '0', '0', digits[c >> 4], digits[c & 15]}
		switch {
		case c == 0: return ""
		case c == '"': part = `\"`
		case c == '\\': part = `\\`
		case c < 0x20: part = string(escape[:])
		}
		if !session_fixture_copy(buf, &used, part) {return ""}
	}
	if !session_fixture_copy(buf, &used, "\"}\n") {return ""}
	return string(buf[:used])
}

@(private = "file")
session_fixture_decode :: proc(t: ^testing.T, actual, root: string, run: Session_Fixture_Run) {
	val, err := json.parse_string(actual, spec = .JSON, allocator = context.allocator)
	if !testing.expect_value(t, err, json.Error.None) {return}
	defer json.destroy_value(val, context.allocator)
	obj, object := val.(json.Object)
	if !testing.expect(t, object && len(obj) == 5) {return}
	id, id_ok := obj["sessionId"].(json.String)
	_, workflow_null := obj["workflowId"].(json.Null)
	status, status_ok := obj["status"].(json.String)
	_, version_null := obj["version"].(json.Null)
	store, store_ok := obj["store"].(json.String)
	testing.expect(t, id_ok && id == run.id, "decoded sessionId")
	testing.expect(t, workflow_null, "decoded workflowId")
	testing.expect(t, status_ok && status == run.status, "decoded status")
	testing.expect(t, version_null, "decoded version")
	testing.expect(t, store_ok && store == root, "decoded store")
}

@(private = "file")
session_fixture_show :: proc(
	t: ^testing.T, home: string, run: Session_Fixture_Run, expected, captured: []byte,
	text := false, sweep := false, escaped_child := false,
) {
	root_buf: [1024]byte
	root := session_fixture_root(t, home, run, root_buf[:])
	if root == "" {return}
	show := Show_Record{text = captured}
	if text {
		want := session_fixture_bytes(t, expected, "run: 1\nworkflow: -\nversion: -\nstatus: unreadable\nstore: ", root, "\n")
		if want == "" {return}
		session_fixture_report(t, home, {"show", run.id}, want, &show, sweep)
		return
	}

	want := session_fixture_show_json(expected, run.json_prefix, root)
	if !testing.expect(t, want != "", "fixture show JSON exceeds its bound or contains NUL") {return}
	if !session_fixture_report(t, home, {"show", run.id, "--output", "json"}, want, &show, sweep) {return}
	actual := string(show.text[:show.copied_n])
	if escaped_child {
		testing.expect(t, strings.has_suffix(actual, `/q\"\\x/.noko/nokoapp/runs/1"}` + "\n"))
	}
	session_fixture_decode(t, actual, root, run)
}

@(private = "file")
session_fixture_pages :: proc(t: ^testing.T, home: string) {
	header :: "SESSION\tWORKFLOW\tSTATUS\n"
	Page :: struct {status, after, json, table: string}
	decisive := Page{"unreadable", "3",
		`[{"sessionId":"1","workflowId":null,"status":"unreadable"}]` + "\n", header + "1\t-\tUnreadable\n"}
	for page in ([?]Page{
		decisive,
		{"unreadable", "",
			`[{"sessionId":"3","workflowId":null,"status":"unreadable"}]` + "\n", header + "3\t-\tUnreadable\n"},
		{"unreadable", "1", "[]\n", header},
		{"not_recorded", "3",
			`[{"sessionId":"2","workflowId":null,"status":"not_recorded"}]` + "\n", header + "2\t-\tNot recorded\n"},
		decisive,
	}) {
		args: [9]string
		n := copy(args[:], []string{"list", "--status", page.status, "--limit", "1"})
		if page.after != "" {n += copy(args[n:], []string{"--after", page.after})}
		n += copy(args[n:], []string{"--output", "json"})
		session_fixture_report(t, home, args[:n], page.json)
		args[n - 1] = "table"
		session_fixture_report(t, home, args[:n], page.table)
	}
}

// A builder that cannot grow sends nothing, whichever allocation fails.
@(test)
a_session_report_is_sent_whole_or_not_at_all :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	home, made := private_folder(t, &buf)
	if !made {return}
	defer testing.expect(t, os.remove_all(home) == nil)
	if !testing.expect(t, len(home) + len(SESSION_FIXTURE_CHILD) + len(SESSION_FIXTURE_RUNS) +
		len("/1/0000000000000001/journal") < posix.PATH_MAX, "longest fixture path must fit PATH_MAX") {return}

	runs := [?]Session_Fixture_Run{
		{1, "1", "0000000000000001", "unreadable",
			`{"sessionId":"1","workflowId":null,"status":"unreadable","version":null,"store":"`},
		{2, "2", "", "not_recorded",
			`{"sessionId":"2","workflowId":null,"status":"not_recorded","version":null,"store":"`},
		{3, "3", "0000000000000003", "unreadable",
			`{"sessionId":"3","workflowId":null,"status":"unreadable","version":null,"store":"`},
	}
	expected, captured: [SESSION_FIXTURE_REPORT_CAP]byte
	if !session_fixture_reserve(t, home, runs[0]) {return}
	session_fixture_tree(t, home, runs[:1])
	table :: "SESSION\tWORKFLOW\tSTATUS\n1\t-\tUnreadable\n"
	Case :: struct {args: []string, want: string}
	for c in ([?]Case{
		{{"list"}, table},
		{{"latest"}, table},
		{{"list", "--output", "json"}, `[{"sessionId":"1","workflowId":null,"status":"unreadable"}]` + "\n"},
		{{"latest", "--output", "json"}, `{"sessionId":"1","workflowId":null,"status":"unreadable"}` + "\n"},
	}) {
		session_fixture_report(t, home, c.args, c.want, sweep = true)
	}
	session_fixture_show(t, home, runs[0], expected[:], captured[:], text = true, sweep = true)
	session_fixture_show(t, home, runs[0], expected[:], captured[:], sweep = true)
	r := Report_Record{broken_sink = true}
	testing.expect_value(t, session_fixture_call(home, {"list"}, {sink = record_sink}, &r), 1)
	session_fixture_tree(t, home, runs[:1])

	for run in runs[1:] {
		if !session_fixture_reserve(t, home, run) {return}
	}
	session_fixture_tree(t, home, runs[:])
	for run in runs {
		session_fixture_show(t, home, run, expected[:], captured[:])
	}
	session_fixture_pages(t, home)
	session_fixture_tree(t, home, runs[:])

	child_buf: [posix.PATH_MAX]byte
	child := session_fixture_bytes(t, child_buf[:], home, SESSION_FIXTURE_CHILD)
	if child == "" || !testing.expect(t, os.make_directory(child, {.Read_User, .Write_User, .Execute_User}) == nil, child) {
		return
	}
	if !session_fixture_reserve(t, child, runs[0]) {return}
	session_fixture_tree(t, child, runs[:1])
	session_fixture_show(t, child, runs[0], expected[:], captured[:], escaped_child = true)
	session_fixture_show(t, child, runs[0], expected[:], captured[:], text = true)
	session_fixture_tree(t, child, runs[:1])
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
