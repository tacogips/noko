#+test
package subscriptionargs_consumer

import "core:testing"
import q "../../../../agentquota"
import qq "../../../../quotaquery"
import cli ".."

@(test)
subscription_arguments_are_exact :: proc(t: ^testing.T) {
	// Values may be attached or separate, and do not have a fixed order.
	words := [?]string{"--vendor=muse-acp", "--source", "allowance", "--quota-grant-fd=2147483647",
		"--profile-dir", "/private/catalog", "--profile=blue", "--executable=/private/bridge",
		"--protocol-version", "1.0"}
	request, action := cli.parse(words[:])
	testing.expect_value(t, action, cli.Action.Poll)
	testing.expect_value(t, request.fd, max(i32))
	testing.expect_value(t, request.profile_dir, "/private/catalog")
	testing.expect_value(t, request.executable_assertion, "/private/bridge")
	testing.expect_value(t, qq.profile_name(&request.selector), "blue")
	testing.expect_value(t, request.selector.route, q.Route.Muse)
	testing.expect_value(t, request.selector.source, q.Source.Allowance)

	helps := [?]string{"--help", "-h"}
	for help in helps {
		empty, selected := cli.parse([]string{help})
		testing.expect_value(t, selected, cli.Action.Help)
		testing.expect(t, empty == {})
	}

	type_case :: struct {
		index: int,
		text: string,
		expected: cli.Action,
	}
	cases := [?]type_case{
		{0, "--vendor=unknown", .Usage},
		{0, "--vendor=openai", .Unsupported},
		{0, "--vendor=codex", .Unsupported},
		{2, "unknown", .Usage},
		{3, "--quota-grant-fd=2", .Usage},
		{3, "--quota-grant-fd=2147483648", .Usage},
		{3, "--quota-grant-fd=+3", .Usage},
		{3, "--quota-grant-fd=-3", .Usage},
		{3, "--quota-grant-fd=", .Usage},
		{5, "/private/../catalog", .Usage},
		{5, "relative/catalog", .Usage},
		{5, "/private/\x00catalog", .Usage},
		{6, "--profile=Blue", .Usage},
		{6, "--profile=", .Usage},
		{7, "--executable=bridge", .Usage},
		{7, "--executable=--help", .Usage},
		{8, "--profile", .Usage},
		{8, "--help", .Usage},
		{9, "2.0", .Unsupported},
	}
	for c in cases {
		input := words
		input[c.index] = c.text
		empty, selected := cli.parse(input[:])
		testing.expect_value(t, selected, c.expected)
		testing.expect(t, empty == {})
	}
	invalid_tails := [?][]string{nil, words[:len(words) - 1], {"--help", "--help"}, {"--skill"}}
	for tail in invalid_tails {
		_, selected := cli.parse(tail)
		testing.expect_value(t, selected, cli.Action.Usage)
	}
}

@(test)
subscription_help_routes_only_exact_argv :: proc(t: ^testing.T) {
	testing.expect_value(t, cli.route([]string{"subscription-usage", "--skill"}), cli.Route.Leaf)
	testing.expect_value(t, cli.route([]string{"--help", "--queries"}), cli.Route.Listing)
	misused := [?][]string{
		{"-h", "--queries"},
		{"--help", "--queries", "--queries"},
		{"--help", "--queries", "--quota-grant-fd=3"},
		{"--help", "extra", "--queries"},
		{"--queries", "--help"},
		{"--help", "--queries=yes"},
	}
	for tail in misused {
		testing.expect_value(t, cli.route(tail), cli.Route.Usage)
	}
	unrelated := [?][]string{
		nil, {"--help"}, {"--skill"},
		{"quota", "--help"}, {"run", "--queries"}, {"subscription-usage-extra"},
	}
	for tail in unrelated {
		testing.expect_value(t, cli.route(tail), cli.Route.Other)
	}
}
