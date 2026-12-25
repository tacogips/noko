#+test
package specialistcli

import "core:strings"
import "core:testing"

@(test)
identifier_position_and_value_forms_are_free :: proc(t: ^testing.T) {
	first, first_ok := parse({"status", "job", "--state-root", "dir"})
	second, second_ok := parse({"status", "--state-root=dir", "job"})
	testing.expect(t, first_ok && second_ok)
	testing.expect_value(t, first.id, "job")
	testing.expect_value(t, second.id, "job")
	testing.expect_value(t, first.values[.State_Root], second.values[.State_Root])
}

@(test)
malformed_arguments_are_usage_errors :: proc(t: ^testing.T) {
	cases := [][]string {
		{"status"},
		{"status", "a", "b"},
		{"smoke", "a"},
		{"status", "a", "--state-root"},
		{"status", "a", "--state-root="},
		{"status", "a", "--state-root", "--help"},
		{"status", "a", "--state-root", "x", "--state-root", "x"},
		{"status", "a", "--workflow", "w"},
		{"status", "a", "--help"},
		{"reconcile", "--event-id", "e"},
		{"reconcile", "--task-id", "t"},
	}
	for tail in cases {
		_, ok := parse(tail)
		testing.expectf(t, !ok, "accepted %v", tail)
	}
	help, ok := parse({"smoke", "-h"})
	testing.expect(t, ok && help.help)
}

@(test)
execute_and_serve_bare_flags_take_no_value :: proc(t: ^testing.T) {
	served, ok := parse({"serve", "--once", "--limit=2", "--cursor", "c"})
	testing.expect(t, ok && served.route == .None && .Once in served.present)
	testing.expect_value(t, served.values[.Limit], "2")
	for tail in ([][]string {
		{"execute"},
		{"serve", "extra"},
		{"serve", "--once=true"},
		{"serve", "--once", "true"},
		{"serve", "--once", "--event-id", "e"},
		{"execute", "a", "--once"},
		{"status", "a", "--once"},
		{"serve", "--once", "--mock-workflow", "w"},
		{"serve", "--once", "--workflow", "w"},
		{"serve", "--once", "--specialist-config", "s"},
		{"serve", "--once", "--mock-scenario", "m", "--variables", "{}"},
	}) {
		_, accepted := parse(tail)
		testing.expectf(t, !accepted, "accepted %v", tail)
	}
}

@(test)
launch_grants_are_complete_and_single_route :: proc(t: ^testing.T) {
	claude, claude_ok := parse({"execute", "a", "--authorize-launch", "--claude", "/c", "--home", "/h"})
	testing.expect(t, claude_ok && claude.route == .Claude)
	codex, codex_ok := parse({"execute", "a", "--authorize-launch", "--codex", "/c", "--trusted-profile", "--home", "/h", "--model", "m", "--node", "n"})
	testing.expect(t, codex_ok && codex.route == .Codex)
	agy, agy_ok := parse({"execute", "a", "--authorize-launch", "--antigravity", "/a", "--scratch-root", "/s", "--model", "m", "--node", "n"})
	testing.expect(t, agy_ok && agy.route == .Antigravity)
	protocol, protocol_ok := parse({"serve", "--once", "--authorize-launch", "--protocol", "p", "--grant-launcher", "p", "--executable", "/e", "--scratch-root", "/s", "--model", "m", "--grant-model", "m", "--node", "n"})
	testing.expect(t, protocol_ok && protocol.route == .Protocol)
	for tail in ([][]string {
		{"execute", "a", "--authorize-launch"},
		{"execute", "a", "--claude", "/c", "--home", "/h"},
		{"execute", "a", "--authorize-launch", "--claude", "/c"},
		{"execute", "a", "--authorize-launch", "--claude", "/c", "--home", "/h", "--node", "n"},
		{"execute", "a", "--authorize-launch", "--claude", "/c", "--home", "/h", "--codex", "/x"},
		{"execute", "a", "--authorize-launch", "--codex", "/c", "--home", "/h", "--model", "m", "--node", "n"},
		{"execute", "a", "--authorize-launch", "--claude", "--home", "/h"},
	}) {
		_, accepted := parse(tail)
		testing.expectf(t, !accepted, "accepted %v", tail)
	}
}

@(test)
deadline_stays_inside_the_runner_bound :: proc(t: ^testing.T) {
	for good in ([2]string{"1", "86399000"}) {
		_, ok := parse({"execute", "a", "--deadline-ms", good})
		testing.expectf(t, ok, "refused %q", good)
	}
	for bad in ([4]string{"0", "86399001", "x", "1.5"}) {
		_, ok := parse({"execute", "a", "--deadline-ms", bad})
		testing.expectf(t, !ok, "accepted %q", bad)
	}
	_, negative := parse({"execute", "a", "--deadline-ms=-1"})
	testing.expect(t, !negative)
}

@(test)
canonical_readers_return_exact_slices :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	document := `{"events":[{"id":"e1"},{"id":"e\n2"}],"n":1.50}`
	events, found := json_member(document, "events")
	testing.expect(t, found)
	items, listed := json_elements(events)
	testing.expect(t, listed && len(items) == 2)
	id, has_id := json_member(items[1], "id")
	text, decoded := json_text(id)
	testing.expect(t, has_id && decoded && text == "e\n2")
	number, _ := json_member(document, "n")
	testing.expect_value(t, number, "1.50")
	_, missing := json_member(document, "id")
	testing.expect(t, !missing)
	_, not_text := json_text(number)
	testing.expect(t, !not_text)
}

@(test)
signed_numbers_never_wrap :: proc(t: ^testing.T) {
	high, high_ok := parse_i64("9223372036854775807")
	low, low_ok := parse_i64("-9223372036854775808")
	testing.expect(t, high_ok && high == max(i64))
	testing.expect(t, low_ok && low == min(i64))
	for bad in ([5]string{"9223372036854775808", "-9223372036854775809", "", "+", "1_0"}) {
		_, ok := parse_i64(bad)
		testing.expectf(t, !ok, "accepted %q", bad)
	}
}

@(test)
canonical_json_sorts_nested_keys :: proc(t: ^testing.T) {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	testing.expect(t, canonical(` {"z":{"b":1,"a":2},"a":0,"a":"\u00e9\n"} `, &b))
	testing.expect_value(t, strings.to_string(b), `{"a":"é\n","z":{"a":2,"b":1}}`)
	for bad in ([6]string{"", "{", "[1,]", "01", `"\ud800"`, "{} x"}) {
		strings.builder_reset(&b)
		testing.expectf(t, !canonical(bad, &b), "accepted %q", bad)
	}
}
