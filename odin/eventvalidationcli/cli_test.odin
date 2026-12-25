#+test
package eventvalidationcli

import "core:testing"
import ev "../eventvalidation"

@(test)
claims_only_the_validate_operand :: proc(t: ^testing.T) {
	testing.expect(t, claims({"validate"}))
	testing.expect(t, claims({"--output", "json", "validate"}))
	testing.expect(t, claims({"--scope=user", "--dry-run", "validate", "--read-only"}))
	testing.expect(t, claims({"--help", "validate"}))
	testing.expect(t, claims({"--event-root", "/x", "validate"}))
	testing.expect(t, !claims({"receive", "validate"}))
	testing.expect(t, !claims({"occurrence", "validate"}))
	testing.expect(t, !claims({"--output", "validate"}))
	testing.expect(t, !claims({"--store", "validate", "receive"}))
	testing.expect(t, !claims({"--help"}))
}

@(test)
accepted_options_keep_scope_and_help :: proc(t: ^testing.T) {
	out, reason := parse_args({"--scope", "project", "validate", "--output=table", "--limit", "1000", "--status=failed", "--file", "/absent", "--dry-run", "--dry-run"})
	testing.expect_value(t, reason, "")
	testing.expect_value(t, out.scope, ev.Scope.Project)
	for scope in ([]string{"--scope=auto", "--scope=all"}) {
		out, reason = parse_args({"validate", scope})
		testing.expect(t, reason == "" && out.scope == .Auto)
	}
	out, reason = parse_args({"validate", "--help", "extra"})
	testing.expect(t, reason == "" && out.help)
}

@(test)
each_usage_refusal_has_its_own_reason :: proc(t: ^testing.T) {
	Case :: struct {
		args:   []string,
		reason: string,
	}
	cases := []Case {
		{{"validate", "extra"}, "unexpected operand"},
		{{"validate", "--event-root", "/x"}, "unknown option"},
		{{"validate", "--scope", "workspace"}, "invalid scope"},
		{{"validate", "--output", "yaml"}, "invalid output format"},
		{{"validate", "--output"}, "missing option value"},
		{{"validate", "--output="}, "missing option value"},
		{{"validate", "--file", "--dry-run"}, "missing option value"},
		{{"validate", "--scope=user", "--scope=user"}, "duplicate option"},
		{{"validate", "--limit", "0"}, "limit must be between 1 and 1000"},
		{{"validate", "--limit", "1001"}, "limit must be between 1 and 1000"},
		{{"validate", "--status", "done"}, "invalid event status"},
		{{"validate", "--dry-run=yes"}, "unknown option"},
	}
	for each in cases {
		_, reason := parse_args(each.args)
		testing.expectf(t, reason == each.reason, "%v gave %q", each.args, reason)
	}
}

@(test)
config_reads_only_the_event_root_override :: proc(t: ^testing.T) {
	root, ok := parse_config("# c\n[paths]\nevent_root = \"/a/b\" # c\n[other]\nflag = true\nn = 3\n", context.temp_allocator)
	testing.expect(t, ok && root == "/a/b")
	root, ok = parse_config("[plugin.catalog]\nurl = 'https://example.invalid/x'\nkeys = [\"a\", \"b\"]\n", context.temp_allocator)
	testing.expect(t, ok && root == "")
	root, ok = parse_config("", context.temp_allocator)
	testing.expect(t, ok && root == "")
}

@(test)
config_refuses_malformed_conflicting_and_unsupported_input :: proc(t: ^testing.T) {
	refused := []string {
		"[paths]\nunknown = '/x'\n",
		"[paths]\nevent_root = 'relative'\n",
		"[paths]\nevent_root = '/a/../b'\n",
		"[paths]\nevent_root = 3\n",
		"[paths]\nevent_root = '/a'\nevent_root = '/b'\n",
		"[paths]\n[paths]\n",
		"paths = 1\n",
		"[paths.extra]\n",
		"paths.event_root = '/a'\n",
		"[paths]\nevent_root = \"\"\"/a\"\"\"\n",
		"[paths]\nevent_root = '/a' trailing\n",
		"[sandbox.default_container]\nruntime = 'other'\n",
		"[plugin.catalog]\nurl = 'http://example.invalid/'\n",
		"x = { y = 1 }\n",
		"[paths\n",
	}
	for text in refused {
		_, ok := parse_config(text, context.temp_allocator)
		testing.expectf(t, !ok, "accepted %q", text)
	}
}
