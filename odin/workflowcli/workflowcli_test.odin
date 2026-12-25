#+test
package workflowcli

import "core:testing"

@(private = "file")
EVERY_REMOVED := [4]string{"--workflow-definition-dir", "--session-store", "--mutable", "--exclude-mutable"}

@(private = "file")
refusal_of :: proc(args: []string) -> Refusal {
	_, refusal, _ := parse(args, context.temp_allocator)
	return refusal
}

@(test)
removed_flags_refuse_for_every_verb_and_spelling :: proc(t: ^testing.T) {
	for verb in ([4]string{"list", "show", "update", "delete"}) {
		for flag in EVERY_REMOVED {
			testing.expect_value(t, refusal_of({verb, "demo", flag}), Refusal.Removed_Flag)
		}
		testing.expect_value(t, refusal_of({verb, "--mutable=yes"}), Refusal.Removed_Flag)
	}
	for args in ([][]string{{"demo", "1", "--mutable"}, {"demo", "1", "--mutable=yes"}}) {
		message, found := removed_flag_diagnostic(args, context.temp_allocator)
		testing.expect(t, found)
		testing.expect_value(t, message, "--mutable has been removed; configure paths in ~/.config/noko/config.toml and use DB-backed workflow commands")
	}
	_, unremoved := removed_flag_diagnostic({"demo", "mutable", "--yes"}, context.temp_allocator)
	testing.expect(t, !unremoved)
	_, _, diagnostic := parse({"list", "--mutable"}, context.temp_allocator)
	testing.expect_value(t, diagnostic, "--mutable has been removed; configure paths in ~/.config/noko/config.toml and use DB-backed workflow commands")
}

@(test)
grammar_reads_every_admitted_option :: proc(t: ^testing.T) {
	list, list_refusal, _ := parse({"list", "De", "--source", "package", "--package", "p", "--scope", "project",
		"--activation", "deactivated", "--description", "d", "--output", "jsonl"}, context.temp_allocator)
	testing.expect_value(t, list_refusal, Refusal.None)
	testing.expect(t, list.query == "De" && list.has_query && list.source == .Package && list.has_source)
	testing.expect(t, list.package_name == "p" && list.scope == .Project && list.activation == .Deactivated)
	testing.expect(t, list.description == "d" && list.output == .Jsonl)
	update, update_refusal, _ := parse({"update", "demo", "-", "--expected-revision", "3", "--origin-id", "x"}, context.temp_allocator)
	testing.expect_value(t, update_refusal, Refusal.None)
	testing.expect(t, update.id == "demo" && update.path == "-" && update.expected_revision == 3 && update.has_expected_revision)
	show, show_refusal, _ := parse({"show", "demo", "--compact", "--output", "json"}, context.temp_allocator)
	testing.expect_value(t, show_refusal, Refusal.None)
	testing.expect(t, show.compact && show.output == .Json && show.scope == .Auto)
}

@(test)
grammar_refuses_every_other_shape :: proc(t: ^testing.T) {
	for args in ([][]string{
		{"list", "a", "b"}, {"list", "-x"}, {"list", "--"}, {"list", "--output=json"}, {"list", "--source", "other"},
		{"list", "--scope", "all"}, {"list", "--activation", "on"}, {"list", "--description"}, {"show"},
		{"show", "a", "--output", "table"}, {"update", "a"}, {"update", "a", "b", "--expected-revision", "0"},
		{"update", "a", "b", "--expected-revision", "x"}, {"delete", "a", "--expected-revision", "1"}, {"restore", "a", "1"},
	}) {
		testing.expect_value(t, refusal_of(args), Refusal.Usage)
	}
}

@(private = "file")
installed :: proc() -> (Record_Meta, Caller_Context) {
	record := Record_Meta{id = "Demo", present = true, live = true, own_authority = true, user_owned = true, active = true, revision = 2}
	caller := Caller_Context{read = true, source = true, author = true, delete = true, project_store_root = "/p"}
	return record, caller
}

@(test)
visibility_follows_the_historical_scope_rules :: proc(t: ^testing.T) {
	record, caller := installed()
	testing.expect(t, is_visible(record, .Auto, caller) && !is_visible(record, .User, caller) && !is_visible(record, .Project, caller))
	record.source_kind, record.source_scope = .Package, .User
	testing.expect(t, is_visible(record, .Auto, caller) && is_visible(record, .User, caller) && !is_visible(record, .Project, caller))
	record.source_scope, record.source_store_root = .Project, "/p"
	testing.expect(t, is_visible(record, .Auto, caller) && is_visible(record, .Project, caller) && !is_visible(record, .User, caller))
	record.source_store_root = "/other"
	testing.expect(t, !is_visible(record, .Project, caller))
	record.source_scope = .None
	testing.expect(t, !is_visible(record, .Auto, caller))
	for field in 0 ..< 3 {
		hidden, _ := installed()
		switch field {
		case 0:
			hidden.present = false
		case 1:
			hidden.live = false
		case 2:
			hidden.own_authority = false
		}
		testing.expect(t, !is_visible(hidden, .Auto, caller))
	}
}

@(test)
list_filters_and_mutations_keep_their_guard_order :: proc(t: ^testing.T) {
	record, caller := installed()
	record.description, record.has_description = "Daily Report", true
	request := Request{id = "Demo", query = "dem", has_query = true, description = "Daily", has_description = true}
	testing.expect(t, matches_list_filter(record, request, caller))
	request.description = "daily"
	testing.expect(t, !matches_list_filter(record, request, caller))
	blind := caller
	blind.source = false
	testing.expect(t, !matches_list_filter(record, Request{has_description = true}, blind))
	testing.expect(t, matches_list_filter(record, Request{}, blind))
	testing.expect(t, !matches_list_filter(record, Request{activation = .Deactivated}, caller))

	update := Request{id = "Demo", expected_revision = 2, has_expected_revision = true}
	testing.expect_value(t, decide_update(record, update, "Demo", caller), Refusal.None)
	testing.expect_value(t, decide_update(record, update, "Demo", blind), Refusal.Forbidden)
	testing.expect_value(t, decide_update(record, update, "other", caller), Refusal.Id_Mismatch)
	update.expected_revision = 1
	testing.expect_value(t, decide_update(record, update, "Demo", caller), Refusal.Stale_Revision)
	claimed := record
	claimed.claimed = true
	testing.expect_value(t, decide_update(claimed, update, "Demo", caller), Refusal.Ownership)
	testing.expect_value(t, decide_delete(claimed, caller), Refusal.Ownership)
	testing.expect_value(t, decide_delete(record, caller), Refusal.None)
	gone := record
	gone.live = false
	testing.expect_value(t, decide_delete(gone, caller), Refusal.Missing)
	testing.expect_value(t, decide_show(record, .User, caller), Refusal.Missing)
}

@(test)
output_is_sorted_and_keeps_number_text :: proc(t: ^testing.T) {
	source := `{"id":"demo","b":[1.50e3,{}],"a":"q\u0001","description":"d"}`
	id, description, has_description, ok := definition_facts(source, context.temp_allocator)
	testing.expect(t, ok && has_description && id == "demo" && description == "d")
	compact, compact_ok := format_show({}, source, .Text, true, context.temp_allocator, context.temp_allocator)
	testing.expect(t, compact_ok)
	testing.expect_value(t, compact, "{\"a\":\"q\\u0001\",\"b\":[1.50e3,{}],\"description\":\"d\",\"id\":\"demo\"}\n")
	pretty, pretty_ok := format_show({}, `{"b":1,"a":[2]}`, .Text, false, context.temp_allocator, context.temp_allocator)
	testing.expect(t, pretty_ok)
	testing.expect_value(t, pretty, "{\n  \"a\": [\n    2\n  ],\n  \"b\": 1\n}\n")
	for broken in ([6]string{"", "{", `{"a":1,"a":2}`, "01", `"\ud800"`, "{} x"}) {
		_, _, _, broken_ok := definition_facts(broken, context.temp_allocator)
		testing.expect(t, !broken_ok)
	}
}
