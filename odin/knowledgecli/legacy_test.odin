#+test
#+build darwin
package knowledgecli

import kn "../knowledge"
import "core:testing"

@(test)
legacy_defaults_match_the_earlier_command :: proc(t: ^testing.T) {
	search, why := parse_legacy({"search", "needle"})
	testing.expect(t, why == .None && search.limit == DEFAULT_SEARCH_LIMIT && search.output == .Text)
	attach, attach_why := parse_legacy({"attach", "7", "--file", "a.bin"})
	testing.expect(t, attach_why == .None && attach.media_type == DEFAULT_MEDIA)
	for c in ([]struct{text: string, want: int}{{"0", MIN_SEARCH_LIMIT}, {"50", MAX_SEARCH_LIMIT}, {"51", MAX_SEARCH_LIMIT}}) {
		limited, bad := parse_legacy({"search", "needle", "--limit", c.text})
		testing.expectf(t, bad == .None && limited.limit == c.want, "limit %s", c.text)
	}
}

@(test)
legacy_options_may_surround_operands :: proc(t: ^testing.T) {
	forms := [][]string {
		{"update", "7", "--expected-revision", "3", "--stdin"},
		{"update", "--stdin", "--expected-revision", "3", "7"},
		{"update", "--expected-revision", "3", "7", "--stdin"},
	}
	for argv, i in forms {
		req, why := parse_legacy(argv)
		testing.expectf(t, why == .None && req.operands[0] == "7" && req.revision == 3, "form %d: %v", i, why)
	}
	add, why := parse_legacy({"add", "--tag", "person:Ada", "--library", "l", "--topic", "topic:ops", "--notebook", "b", "--stdin"})
	topic, has := add.topic.?
	testing.expect(t, why == .None && has && topic == "ops" && add.tag_count == 1)
	list, list_why := parse_legacy({"list", "--category", "chat-log"})
	category, filtered := list.category.?
	testing.expect(t, list_why == .None && filtered && kn.category_name(category) == kn.CATEGORY_CHAT_LOG)
}

@(test)
legacy_refuses_malformed_forms :: proc(t: ^testing.T) {
	forms := [][]string {
		{"show"},
		{"show", "1", "2"},
		{"show", "--", "1"},
		{"add", "--library=l", "--notebook", "b", "--stdin"},
		{"add", "--library", "l", "--notebook", "b"},
		{"add", "--library", "l", "--notebook", "b", "--stdin", "--file", "n.md"},
		{"list", "--limit", "1"},
		{"list", "--category", "notes"},
		{"search", "q", "--limit", "18446744073709551616"},
		{"update", "1", "--stdin"},
		{"update", "1", "--expected-revision", "-1", "--stdin"},
	}
	for argv, i in forms {
		_, why := parse_legacy(argv)
		testing.expectf(t, why != .None, "form %d was accepted", i)
	}
}

@(test)
an_explicit_option_keeps_the_explicit_grammar :: proc(t: ^testing.T) {
	testing.expect(t, legacy_routed({"list"}))
	testing.expect(t, legacy_routed({"attach", "1", "--file", "a"}))
	testing.expect(t, !legacy_routed({"list", "--store", "/s"}))
	testing.expect(t, !legacy_routed({"show", "1", "--topicless"}))
	testing.expect(t, !legacy_routed({"create", "1"}))
	testing.expect(t, !legacy_routed({}))
}

@(test)
explicit_list_takes_a_category_and_show_does_not :: proc(t: ^testing.T) {
	scope := []string{"--store", "/s", "--library", "l", "--notebook", "b", "--topicless"}
	list := []string{"list", scope[0], scope[1], scope[2], scope[3], scope[4], scope[5], scope[6], "--category", "chat-log"}
	req, why := parse(list)
	category, filtered := req.category.?
	testing.expect(t, why == .None && filtered && kn.category_name(category) == kn.CATEGORY_CHAT_LOG)
	show := []string{"show", "7", scope[0], scope[1], scope[2], scope[3], scope[4], scope[5], scope[6], "--category", "chat-log"}
	_, show_why := parse(show)
	testing.expect_value(t, show_why, Usage.Inapplicable_Option)
}
