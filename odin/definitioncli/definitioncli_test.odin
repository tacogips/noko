#+test
package definitioncli

import "core:mem/virtual"
import "core:testing"

@(private = "file")
SOURCE :: `{"id":"demo","nodes":[{"text":"a"}],"z":1}`

@(test)
history_selection_is_owned_paged_and_replaced :: proc(t: ^testing.T) {
	rows: [dynamic]Row
	defer delete(rows)
	testing.expect(t, push(&rows, "a", 0, 1) && push(&rows, "b", 0, 1) && push(&rows, "a", 1, 2) && push(&rows, "a", 2, 3))
	_, foreign_hit := find(rows[:], "b", 3, .Owned)
	testing.expect(t, !foreign_hit)
	// Append after moving back to version 1 drops the two newer entries.
	testing.expect(t, push(&rows, "a", 1, 6))
	_, listed := find(rows[:], "a", 3, .Listed)
	_, owned := find(rows[:], "a", 3, .Owned)
	testing.expect(t, !listed && owned)
	testing.expect(t, !push(&rows, "a", 6, 6) && !push(&rows, "a", 7, 5))
	out: [8]i64
	count, found := page(rows[:], "a", 0, out[:])
	testing.expect(t, found && count == 2 && out[0] == 6 && out[1] == 1)
	count, found = page(rows[:], "a", 6, out[:1])
	testing.expect(t, found && count == 1 && out[0] == 1)
	_, found = page(rows[:], "a", 3, out[:])
	testing.expect(t, !found)
	_, found = page(rows[:], "b", 6, out[:])
	testing.expect(t, !found)
	count, _ = page(rows[:], "b", 0, out[:])
	testing.expect(t, count == 1 && out[0] == 1)
	testing.expect(t, unlist(rows[:], "a", 1) && !unlist(rows[:], "a", 1))
	for bad in ([]string{"", "0", "01", "-1", "1x", "preview"}) {
		_, ok := parse_version(bad)
		testing.expect(t, !ok)
	}
	value, ok := parse_version("42")
	testing.expect(t, ok && value == 42)
}

@(test)
documents_are_sorted_strict_and_round_trip :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	value, ok := decode(`{"b":[],"a":{"y":"\u00e9\n","x":1.50},"a2":{}, "n":null}`, a)
	testing.expect(t, ok)
	testing.expect_value(t, text_of(value, false, a), "{\"a\":{\"x\":1.50,\"y\":\"é\\n\"},\"a2\":{},\"b\":[],\"n\":null}")
	testing.expect_value(t, text_of(value, true, a), "{\n  \"a\": {\n    \"x\": 1.50,\n    \"y\": \"é\\n\"\n  },\n  \"a2\": {},\n  \"b\": [],\n  \"n\": null\n}")
	for bad in ([]string{"", "{", "[1,]", "01", "\"\\x\"", "{\"a\" 1}", "1 2", "\"\\ud800\""}) {
		_, accepted := decode(bad, a)
		testing.expect(t, !accepted)
	}

	archive, made := document(SOURCE, a)
	testing.expect(t, made)
	source, imported := archive_source(text_of(archive, true, a), a)
	testing.expect(t, imported && source == SOURCE)
	for bad in ([]string{
		`{"formatVersion":2,"runtime":{"workflow":{},"nodePayloads":{}},"authoredFiles":{"workflow.json":"{}"}}`,
		`{"formatVersion":1,"runtime":{"workflow":{},"nodePayloads":{"n":{}}},"authoredFiles":{"workflow.json":"{}"}}`,
		`{"formatVersion":1,"runtime":{"workflow":{},"nodePayloads":{}},"authoredFiles":{"workflow.json":"{}","extra.txt":""}}`,
		`{"formatVersion":1,"runtime":{"workflow":{"id":"x"},"nodePayloads":{}},"authoredFiles":{"workflow.json":"{}"}}`,
	}) {
		_, accepted := archive_source(bad, a)
		testing.expect(t, !accepted)
	}
}

@(test)
patch_is_strict_atomic_and_keeps_unchanged_text :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	view, ok := authored_view(SOURCE, a)
	testing.expect(t, ok)
	failing, diagnostic := parse_patch(`[{"op":"replace","path":"/workflow.json/z","value":2},{"op":"test","path":"/workflow.json/id","value":"other"}]`, a)
	testing.expect_value(t, diagnostic, "")
	testing.expect(t, !apply_patch(&view, failing, a))
	kept, same := source_from_view(view, SOURCE, a)
	testing.expect(t, same && kept == SOURCE)

	operations, edit_diagnostic := parse_patch(`[{"op":"replace","path":"/workflow.json/nodes/0/text","value":"b"},{"op":"add","path":"/workflow.json/nodes/-","value":{}},{"op":"remove","path":"/workflow.json/z"}]`, a)
	testing.expect_value(t, edit_diagnostic, "")
	testing.expect(t, apply_patch(&view, operations, a))
	changed, written := source_from_view(view, SOURCE, a)
	testing.expect(t, written)
	testing.expect_value(t, changed, "{\n  \"id\": \"demo\",\n  \"nodes\": [\n    {\n      \"text\": \"b\"\n    },\n    {}\n  ]\n}\n")

	for row in ([][2]string{
		{`{}`, "patch must be an array"},
		{`[1]`, "invalid patch"},
		{`[{"op":"remove"}]`, "patch path is required"},
		{`[{"op":"add","path":"/a"}]`, "invalid patch operation"},
		{`[{"op":"add","path":"/a","other":1}]`, "patch value is required"},
		{`[{"op":"move","path":"/a","value":1}]`, "invalid patch operation"},
		{`[{"op":"remove","path":"/a","value":1}]`, "invalid patch operation"},
	}) {
		_, got := parse_patch(row[0], a)
		testing.expect_value(t, got, row[1])
	}
	for path in ([]string{"workflow.json", "/workflow.json/nodes/01", "/workflow.json/nodes/9", "/workflow.json/~2"}) {
		_, found := pointer(view, path, a)
		testing.expect(t, !found)
	}
}

@(test)
diff_prints_ordered_escaped_entries :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	before, _ := decode(`{"a/b":1,"c":[1],"n":null,"s":"x"}`, a)
	after, _ := decode(`{"c":[1,{"k~":true}],"n":null,"s":"y\"","z":null}`, a)
	testing.expect_value(t, text_of(diff(before, after, a), false, a), text_of(expected_diff(a), false, a))
	testing.expect_value(t, len(diff(before, before, a).items), 0)
}

@(private = "file")
expected_diff :: proc(a := context.allocator) -> Value {
	out := array_value(a)
	for line in ([]string{
		`DiffEntry { path: "/a~1b", before: Some(Number(1)), after: None }`,
		`DiffEntry { path: "/c/1", before: None, after: Some(Object {"k~": Bool(true)}) }`,
		`DiffEntry { path: "/s", before: Some(String("x")), after: Some(String("y\"")) }`,
		`DiffEntry { path: "/z", before: None, after: Some(Null) }`,
	}) {
		append(&out.items, string_value(line))
	}
	return out
}

@(test)
grammar_accepts_any_order_and_refuses_the_rest :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	command, diagnostic := parse_definition("show", {"--output", "table", "demo", "--authored", "--version", "1", "--version", "2", "--authored"}, a)
	testing.expect(t, diagnostic == "" && command.operands[0] == "demo" && command.values[.Version] == "2" && command.output == .Table)
	testing.expect(t, .Authored in command.given)

	for row in ([][]string{
		{"show", "demo", "--force"},
		{"show", "demo", "-v"},
		{"show", "demo", "--version=1"},
		{"show", "demo", "--"},
		{"show", "demo", "--version"},
		{"show", "demo", "--version", "-1"},
		{"show", "demo", "other"},
		{"show"},
		{"history", "demo", "--output", "yaml"},
		{"update", "demo", "--session-store", "x"},
	}) {
		_, got := parse_definition(row[0], row[1:], a)
		testing.expectf(t, got != "", "accepted %v", row)
	}

	versions, versions_diagnostic := parse_versions("versions", {"demo"}, a)
	testing.expect(t, versions_diagnostic == "" && versions.limit == VERSIONS_DEFAULT_LIMIT)
	for row in ([][2]string{{"0", "invalid limit"}, {"1001", "invalid limit"}, {"bad", "invalid limit"}}) {
		_, got := parse_versions("versions", {"demo", "--limit", row[0]}, a)
		testing.expect_value(t, got, row[1])
	}
	top, top_diagnostic := parse_versions("versions", {"--limit", "1000", "demo", "--before-snapshot", ""}, a)
	testing.expect(t, top_diagnostic == "" && top.limit == 1000 && .Before_Snapshot in top.given)
	_, table := parse_versions("show", {"demo", "1", "--output", "table"}, a)
	testing.expect_value(t, table, "invalid output format")
	_, arity := parse_versions("diff", {"demo", "1"}, a)
	testing.expect_value(t, arity, "expected 3 positional argument(s)")
	_, unknown := parse_versions("bogus", {"demo"}, a)
	testing.expect_value(t, unknown, "invalid version command")
	restore, restore_diagnostic := parse_versions("restore", {"--yes", "demo", "1"}, a)
	testing.expect(t, restore_diagnostic == "" && .Yes in restore.given && restore.action == .Version_Restore)
}
