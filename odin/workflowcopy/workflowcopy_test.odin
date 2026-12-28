#+test
package workflowcopy

import "core:mem"
import "core:testing"

@(private = "file")
SAMPLE :: `{ "format":"noko-local-v1", "\u0069d" : "one", "nodes":[{"id":"one","text":"one"}], "steps":[{"nodeId":"one"}] }`

@(private = "file")
RENAMED :: `{ "format":"noko-local-v1", "\u0069d" : "newname", "nodes":[{"id":"one","text":"one"}], "steps":[{"nodeId":"one"}] }`

@(private = "file")
span_error :: proc(source: string, expected := "one") -> Identity_Error {
	copy_of := source
	_, _, err := root_id_span(transmute([]u8)copy_of, expected)
	return err
}

@(test)
identity_requires_one_exact_root_key :: proc(t: ^testing.T) {
	testing.expect_value(t, span_error(`{"id":"one"}`), Identity_Error.None)
	testing.expect_value(t, span_error(`{"id":"o\u006ee"}`), Identity_Error.None)
	testing.expect_value(t, span_error(`{"nodes":[{"id":"one"}]}`), Identity_Error.Missing)
	testing.expect_value(t, span_error(`{"id":"one","\u0069d":"one"}`), Identity_Error.Duplicate)
	testing.expect_value(t, span_error(`{"workflowId":"one"}`), Identity_Error.Legacy)
	testing.expect_value(t, span_error(`{"id":"one","workflowId":"one"}`), Identity_Error.Legacy)
	testing.expect_value(t, span_error(`{"id":"two"}`), Identity_Error.Mismatch)
	testing.expect_value(t, span_error(`{"id":1}`), Identity_Error.Malformed)
	testing.expect_value(t, span_error(`{"id":"one"} x`), Identity_Error.Malformed)
	testing.expect_value(t, span_error(`{"id":"one",}`), Identity_Error.Malformed)
	testing.expect_value(t, span_error(``), Identity_Error.Malformed)
}

@(test)
render_changes_only_the_root_token :: proc(t: ^testing.T) {
	source_text := SAMPLE
	source := transmute([]u8)source_text
	same, e1 := render(source, "one", "one", context.allocator)
	defer delete(same)
	testing.expect_value(t, e1, Identity_Error.None)
	testing.expect_value(t, string(same), SAMPLE)
	renamed, e2 := render(source, "one", "newname", context.allocator)
	defer delete(renamed)
	testing.expect_value(t, e2, Identity_Error.None)
	testing.expect_value(t, string(renamed), RENAMED)
	testing.expect(t, rename_is_confined(source, renamed, "one", "newname"))
	testing.expect(t, !rename_is_confined(source, renamed, "one", "other"))
	bad, e3 := render(source, "one", `a"b`, context.allocator)
	testing.expect(t, bad == nil && e3 == .Malformed)
}

@(private = "file")
refuse_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(test)
render_reports_allocation_failure :: proc(t: ^testing.T) {
	source_text := SAMPLE
	out, err := render(transmute([]u8)source_text, "one", "newname", mem.Allocator{procedure = refuse_allocation})
	testing.expect(t, out == nil && err == .Out_Of_Memory)
}

@(private = "file")
sample_evidence :: proc() -> Evidence {
	return {authority = {0 = 1}, id = "one", sequence = 1, commit = 1, revision = {0 = 2}, instance = {0 = 3}}
}

@(test)
permission_needs_every_comparison :: proc(t: ^testing.T) {
	a := sample_evidence()
	testing.expect_value(t, decide(a, a, .Absent, false), Decision.Create)
	testing.expect_value(t, decide(a, a, .Owned, false), Decision.Exists)
	testing.expect_value(t, decide(a, a, .Owned, true), Decision.Replace)
	testing.expect_value(t, decide(a, a, .Foreign, true), Decision.Foreign)
	testing.expect_value(t, decide(a, a, .Foreign, false), Decision.Exists)
	others: [6]Evidence
	for &other in others {other = a}
	others[0].authority[1] = 1
	others[1].id = "two"
	others[2].sequence = 3
	others[3].commit = 2
	others[4].revision[1] = 1
	others[5].instance[1] = 1
	for other in others {testing.expect_value(t, decide(a, other, .Absent, false), Decision.Stale)}
	testing.expect(t, !same_evidence({}, {}))
}

@(test)
trees_compare_every_field :: proc(t: ^testing.T) {
	x, y := "x", "y"
	base := Entry{path = BUNDLE_FILE, kind = .File, bytes = transmute([]u8)x}
	testing.expect(t, same_tree([]Entry{base}, []Entry{base}))
	changed: [4]Entry
	for &c in changed {c = base}
	changed[0].path = "other.json"
	changed[1].kind = .Directory
	changed[2].executable = true
	changed[3].bytes = transmute([]u8)y
	for c in changed {testing.expect(t, !same_tree([]Entry{c}, []Entry{base}))}
	extra := Entry{path = "stale", kind = .File}
	testing.expect(t, !same_tree([]Entry{extra, base}, []Entry{base}))
	testing.expect(t, !same_tree([]Entry{base, base}, []Entry{base, base}))
}

@(test)
destinations_are_plain_absolute_paths :: proc(t: ^testing.T) {
	for good in ([]string{"/a", "/a/b c", "/a/.hidden"}) {testing.expectf(t, valid_destination(good), "%s", good)}
	for bad in ([]string{"", "/", "a", "/a/", "//a", "/a//b", "/a/./b", "/a/../b", "/a\\b", "/a\x00"}) {
		testing.expectf(t, !valid_destination(bad), "%q", bad)
	}
	parent, leaf, ok := split_destination("/a/b")
	testing.expect(t, ok && parent == "/a" && leaf == "b")
	parent, leaf, ok = split_destination("/a")
	testing.expect(t, ok && parent == "/" && leaf == "a")
}

@(test)
scope_and_recovery_are_closed :: proc(t: ^testing.T) {
	testing.expect_value(t, admit_scope(.Auto, false), Scope_Result.Ok)
	testing.expect_value(t, admit_scope(.Project, true), Scope_Result.Ok)
	testing.expect_value(t, admit_scope(.Project, false), Scope_Result.Unbound_Project)
	testing.expect_value(t, admit_scope(.User, true), Scope_Result.Unsupported_User)
	// Rows are project observations, columns are user observations.
	auto := [4][4]Resolve_Result{
		{.Invalid, .Invalid, .Invalid, .Invalid},
		{.Invalid, .Missing, .Missing, .Selected},
		{.Invalid, .Missing, .Missing, .Selected},
		{.Invalid, .Selected, .Selected, .Ambiguous},
	}
	explicit := [4]Resolve_Result{.Invalid, .Invalid, .Missing, .Selected}
	for scope in Scope {
		for project in Visibility {
			for user in Visibility {
				origin, result := resolve_source(scope, project, user)
				want: Resolve_Result
				switch scope {
				case .Auto: want = auto[project][user]
				case .Project: want = explicit[project]
				case .User: want = explicit[user]
				}
				want_origin := Origin.None
				if want == .Selected {
					want_origin = .User if scope == .User || (scope == .Auto && user == .Live) else .Project
				}
				testing.expectf(t, result == want && origin == want_origin,
					"%v with %v / %v gave %v / %v", scope, project, user, result, origin)
			}
		}
	}

	testing.expect_value(t, recover(false, false, false, false, false), Recovery.Unchanged)
	testing.expect_value(t, recover(true, true, true, true, true), Recovery.Report_Committed)
	testing.expect_value(t, recover(true, false, true, true, true), Recovery.Exchange_Back)
	testing.expect_value(t, recover(true, false, true, true, false), Recovery.Keep_Both)
	testing.expect_value(t, recover(true, false, false, true, false), Recovery.Withdraw_New)
	testing.expect_value(t, recover(true, false, false, false, false), Recovery.Keep_Both)
	testing.expect(t, may_publish({true, true, true, true, true}))
	testing.expect(t, !may_publish({true, true, false, true, true}))
}
