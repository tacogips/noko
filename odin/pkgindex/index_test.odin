#+test
package pkgindex

import "core:testing"

@(test)
release_names_are_encoded_once :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	asset := asset_name("@example/analysis", "1.0.0")
	testing.expect_value(t, asset, "%40example%2Fanalysis-1.0.0.nokopkg")
	testing.expect_value(
		t,
		release_url("owner", "repo", "1.0.0 rc", asset),
		"https://github.com/owner/repo/releases/download/1.0.0%20rc/%40example%2Fanalysis-1.0.0.nokopkg",
	)
	testing.expect(t, safe_version("1.0.0"))
	for bad in ([]string{"", ".", "..", "a/b", "a\\b", "c:d", "x\n"}) {
		testing.expect(t, !safe_version(bad), bad)
	}
}

@(test)
search_order_limit_and_dedupe_are_stable :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	tags := []string{"Alpha"}
	rows := []Match {
		{name = "b", directory = "packages/b", tags = tags, registry = "two", root = "/r", ref = 0},
		{name = "a", directory = "packages/z", registry = "one", root = "/r", ref = 1},
		{name = "a", directory = "packages/a", description = "Needle", registry = "one", root = "/r", ref = 2},
	}
	all := select_matches(rows, {}, max(u64))
	testing.expect_value(t, all[0].ref, 2)
	testing.expect_value(t, all[1].ref, 1)
	testing.expect_value(t, len(select_matches(rows, {}, 0)), 0)
	testing.expect_value(t, len(select_matches(rows, {query = "needle"}, max(u64))), 1)
	testing.expect_value(t, len(select_matches(rows, {tags = {"alpha", "none"}}, max(u64))), 1)
	testing.expect_value(t, len(select_matches(rows, {tags = {"alpha"}, backends = {"codex"}}, max(u64))), 0)
	unique := dedupe_identity(all)
	testing.expect_value(t, len(unique), 2)
	testing.expect_value(t, unique[0].ref, 2)
	testing.expect_value(t, render_text({}), "\n")
	testing.expect_value(t, render_text({{name = "a\tb", registry = "r"}}), "a b  -  r  -  -\nNext: noko workflow package\n")
}
