#+test
package topiccli

import tp "../topics"
import wb "../workboard"
import "core:testing"

@(test)
repository_grammar_selects_local_defaults_from_one_slug :: proc(t: ^testing.T) {
	id, _ := wb.topic_make("topic:work")
	for operand in ([]string{"work", "topic:work"}) {
		req, u := parse({"create", operand, "--repo", "child", "--allow-delegate-tag", "rust"})
		testing.expect_value(t, u, Usage.None)
		testing.expect(t, req.local && req.positional)
		testing.expect_value(t, req.topic, id)
		testing.expect_value(t, req.title, "work")
		testing.expect_value(t, req.variant, Variant.Repo)
		testing.expect_value(t, req.path, "child")
		testing.expect_value(t, req.sync, tp.Sync_Request.Omitted)
		testing.expect_value(t, int(req.policy.tags.n), 1)
		testing.expect_value(t, req.store, "")
		testing.expect_value(t, req.bot, tp.MainBot_ID(1))
	}
	req, u := parse({"create", "--sync-mode", "presynced", "--repo", "child", "work"})
	testing.expect_value(t, u, Usage.None)
	testing.expect_value(t, req.sync, tp.Sync_Request.Presynced)
	req, u = parse({"create", "work", "--project"})
	testing.expect_value(t, u, Usage.None)
	testing.expect_value(t, req.variant, Variant.Project)
	testing.expect_value(t, req.path, "")
	req, u = parse({"set-policy", "work", "--sync-mode", "bundle"})
	testing.expect_value(t, u, Usage.None)
	testing.expect_value(t, req.sync, tp.Sync_Request.Bundle)
	testing.expect_value(t, req.bot, tp.MainBot_ID(1))
	testing.expect_value(t, req.store, "")
	req, u = parse({"show", "work"})
	testing.expect(t, u == .None && req.local)
	testing.expect_value(t, req.bot, tp.MainBot_ID(1))
	testing.expect_value(t, req.store, "")
	for output in ([]string{"json", "text"}) {
		req, u = parse({"list", "--output", output})
		testing.expect(t, u == .None && req.local && !req.positional)
		testing.expect_value(t, req.action, Action.List)
		testing.expect_value(t, req.json, output == "json")
		testing.expect_value(t, req.bot, tp.MainBot_ID(1))
		testing.expect_value(t, req.store, "")
	}
}

@(test)
repository_grammar_refuses_mixed_and_malformed_forms :: proc(t: ^testing.T) {
	long: [MAX_SLUG + 1]u8
	for &b in long {b = 'a'}
	refused := [][]string {
		{"list"}, {"list", "--output", "yaml"}, {"create", "Invalid"}, {"create", "-bad"}, {"create", "invalid_name"},
		{"create", "topic:topic:a"}, {"create", string(long[:])}, {"create", "a", "b"}, {"create", "--project", "a"},
		{"create", "a", "--repo", "x", "--project"}, {"create", "a", "--project", "--repo", "x"},
		{"create", "a", "--project", "--project"}, {"create", "a", "--repo", "x", "--repo", "y"}, {"create", "a", "--repo"},
		{"create", "a", "--repo", "-x"}, {"create", "a", "--repo", ""}, {"create", "a", "--sync-mode", "bundle"},
		{"create", "a", "--sync-mode", "remote-ref"}, {"create", "a", "--project", "--sync-mode", "bundle"},
		{"create", "a", "--repo", "x", "--sync-mode", "x"}, {"create", "a", "--repo", "x", "--sync-mode"},
		{"set-policy", "a", "--repo", "x"}, {"set-policy", "a", "--project"}, {"set-policy", "a", "--sync", "x"},
		{"set-policy", "a", "--sync-mode", "bundle", "--sync-mode", "bundle"}, {"set-policy", "a", "--local-only", "--local-only"},
		{"set-policy", "a", "--local-only", "--allow-node", "n"}, {"set-policy", "a", "--allow-node", "n", "--local-only"},
		{"set-policy", "a", "--title", "x"}, {"show", "a", "--sync-mode", "bundle"}, {"show", "a", "--output", "json"},
		{"show", "a", "--local-only"}, {"show", "a", "--topic", "topic:a"}, {"show", "a", "--store", "d"},
		{"create", "a", "--bot", "1"},
	}
	for args in refused {
		_, u := parse(args)
		testing.expectf(t, u == .Bad, "%v must be refused", args)
	}
	_, u := parse({"create", string(long[:MAX_SLUG])})
	testing.expect_value(t, u, Usage.None)
	for args in ([][]string{{"set-policy", "a", "--sync-mode", "remote-ref"}, {"create", "a", "--repo", "x", "--sync-mode", "remote-ref"}}) {
		_, u = parse(args)
		testing.expectf(t, u == .Unsupported_Mode, "%v must be unsupported", args)
	}
}

@(test)
positional_slug_keeps_every_explicit_fence :: proc(t: ^testing.T) {
	req, u := parse({"create", "work", "--store", "dir", "--bot", "42", "--title", "Work", "--order", "3", "--profile", "local",
		"--target", "local", "--operation", "noko.topic.create", "--write", "--expected", "0"})
	testing.expect_value(t, u, Usage.None)
	testing.expect(t, req.positional && !req.local)
	testing.expect_value(t, req.store, "dir")
	testing.expect_value(t, req.bot, tp.MainBot_ID(42))
	testing.expect_value(t, req.order, tp.Order_Version(3))
	testing.expect_value(t, req.title, "Work")
	// An incomplete explicit set is never completed with local defaults.
	for args in ([][]string{{"show", "work", "--bot", "42"}, {"set-policy", "work", "--store", "dir", "--bot", "42"}}) {
		_, u = parse(args)
		testing.expectf(t, u == .Bad, "%v must be refused", args)
	}
	// The flag only selector keeps its refusal.
	_, u = parse({"set-policy", "--store", "dir", "--bot", "42", "--topic", "topic:work", "--sync-mode", "bundle", "--profile", "local",
		"--target", "local", "--operation", "noko.topic.set-policy", "--write", "--expected", "1"})
	testing.expect_value(t, u, Usage.Repository_Required)
}

@(test)
missing_host_support_fails_closed_without_output :: proc(t: ^testing.T) {
	// Closed descriptors make any write fail, so only the outcome is observed.
	closed := Streams{out_fd = -1, err_fd = -1}
	for args in ([][]string{{"show", "work"}, {"list", "--output", "text"}, {"create", "work"}, {"create", "work", "--repo", "x"}}) {
		o := run_host(args, closed, Clock{}, Host{})
		testing.expectf(t, o.code == 1 && o.calls == 0, "%v gave %v", args, o)
	}
}
