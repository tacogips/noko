#+test
package pkgview

import "core:testing"

@(private = "file")
META :: `{"packageShape":"workflow","workflowManifest":{"kind":"workflow","name":"fixture","version":"1.0.0","workflowDirectory":"flows"}}`

@(test)
digest_matches_the_pinned_vector :: proc(t: ^testing.T) {
	f: Framer
	frame_begin(&f, META, 3)
	files := [3]struct {
		path, content: string,
		executable:    bool,
	}{{"bin/list", "fixture\n", true}, {"café.txt", "hello\n", false}, {"empty", "", false}}
	for file in files {
		frame_file(&f, file.path, file.executable, u64(len(file.content)))
		frame_content(&f, transmute([]u8)file.content)
	}
	got := frame_finish(&f, context.temp_allocator)
	testing.expect_value(t, got, "sha256:49a7cf87893d3073faee8168e724f52cce3e96084ab2ac806eb736a8e32f79a2")
}

@(test)
names_and_paths_are_checked :: proc(t: ^testing.T) {
	testing.expect(t, valid_package_name("demo"))
	testing.expect(t, valid_package_name("@scope/demo.x"))
	for bad in ([]string{"", "Demo", "a/b", "@scope", "../x", "-a"}) {
		testing.expect(t, !valid_package_name(bad), bad)
	}
	testing.expect(t, safe_relative(".", true))
	testing.expect(t, safe_relative("flows/café", false))
	for bad in ([]string{"", "/a", "a/../b", "a//b", "a\\b", "c:d", "a\nb"}) {
		testing.expect(t, !safe_relative(bad, true), bad)
	}
	testing.expect_value(t, installed_key("@scope/demo", context.temp_allocator), "%40scope%2Fdemo")
}

@(test)
join_names_the_first_disagreement :: proc(t: ^testing.T) {
	refs := []Workflow_Ref{{"one", "a"}, {"two", "b"}}
	base := Facts{"s", "l", "i", "noko-lock.json", "g", "n", "1", "workflow", "p", "f", refs}
	testing.expect_value(t, compare_facts(base, base), Reason.None)
	other := base
	other.store_root = "x"
	testing.expect_value(t, compare_facts(other, base), Reason.Roots_Changed)
	other = base
	other.generation = "x"
	testing.expect_value(t, compare_facts(other, base), Reason.Evidence_Changed)
	other = base
	other.fingerprint = "x"
	testing.expect_value(t, compare_facts(other, base), Reason.Fingerprint)
	other = base
	other.workflows = []Workflow_Ref{{"one", "b"}, {"two", "a"}} // swapped paths
	testing.expect_value(t, compare_facts(other, base), Reason.Workflows)
}

@(test)
refusal_keeps_the_previous_value :: proc(t: ^testing.T) {
	value, reason := commit(1, 2, .Pin, false)
	testing.expect_value(t, value, 1)
	testing.expect_value(t, reason, Reason.Pin)
	value, reason = commit(1, 2, .None, true)
	testing.expect_value(t, value, 1)
	testing.expect_value(t, reason, Reason.Cancelled)
	value, _ = commit(1, 2, .None, false)
	testing.expect_value(t, value, 2)
}

@(test)
matching_is_any_within_and_all_across :: proc(t: ^testing.T) {
	records := []Record {
		{"r", "one", ".", {"Review", "x"}, {"codex"}},
		{"r", "two", ".", {"x"}, {"claude"}},
		{"r", "three", ".", {}, {}},
		{"r", "one", ".", {"late"}, {}}, // duplicate tuple is ignored
	}
	kept := kept_names(records, {tags = {"review", "absent"}}, context.temp_allocator)
	testing.expect_value(t, len(kept), 1)
	testing.expect_value(t, len(kept_names(records, {tags = {"x"}, backends = {"CODEX", "claude"}}, context.temp_allocator)), 2)
	testing.expect_value(t, len(kept_names(records, {tags = {"review"}, backends = {"claude"}}, context.temp_allocator)), 0)
	testing.expect_value(t, len(kept_names(records, {tags = {"late"}}, context.temp_allocator)), 0)
	testing.expect_value(t, len(kept_names(records, {name = "three"}, context.temp_allocator)), 1)
	testing.expect(t, unsupported_case("İ"))
	testing.expect(t, unsupported_case("Σ"))
}

@(test)
selection_sorts_and_limits_once :: proc(t: ^testing.T) {
	project := []Row{{name = "b"}, {name = "a"}}
	user := []Row{{name = "a"}}
	sort_rows(project)
	out := make([dynamic]Row)
	defer delete(out)
	select_rows(&out, project, "", false, nil)
	select_rows(&out, user, "", false, nil)
	testing.expect_value(t, len(out), 3)
	testing.expect_value(t, out[0].name, "a")
	testing.expect_value(t, len(truncate_rows(out[:], 0)), 0)
	testing.expect_value(t, len(truncate_rows(out[:], 2)), 2)
	testing.expect_value(t, len(truncate_rows(out[:], max(u64))), 3)
}

@(test)
readiness_requires_every_condition :: proc(t: ^testing.T) {
	rows := []Installed_Row {
		{name = "app", kind = "workflow", verified = true, dependencies = {{name = "lib"}}},
		{name = "lib", kind = "workflow", verified = true},
	}
	testing.expect(t, dependency_closure(rows, "app"))
	testing.expect(t, !dependency_closure(rows[:1], "app"))
	rows[1].dependencies = {{name = "app"}}
	testing.expect(t, !dependency_closure(rows, "app"))
	state, _ := classify(true, .None, 1, true, 0)
	testing.expect_value(t, state, State.Ready)
	state, _ = classify(true, .Pin, 1, true, 0)
	testing.expect_value(t, state, State.ValidLocal)
	state, _ = classify(true, .None, 0, true, 0)
	testing.expect_value(t, state, State.Installed)
	state, _ = classify(true, .None, 1, false, 0)
	testing.expect_value(t, state, State.Blocked)
	state, _ = classify(true, .None, 1, true, 1)
	testing.expect_value(t, state, State.Blocked)
}

@(test)
init_authority_is_narrow :: proc(t: ^testing.T) {
	testing.expect_value(t, init_decision(false, false, false, false, false, 0), Init_Refusal.None)
	testing.expect_value(t, init_decision(false, true, true, false, false, 0), Init_Refusal.None)
	testing.expect_value(t, init_decision(true, true, true, false, false, 0), Init_Refusal.Working_Directory)
	testing.expect_value(t, init_decision(false, true, true, true, false, 1), Init_Refusal.Manifest_Exists)
	testing.expect_value(t, init_decision(false, true, true, true, true, 1), Init_Refusal.Replace)
	testing.expect_value(t, init_decision(false, true, true, false, true, 2), Init_Refusal.Occupied)
}
