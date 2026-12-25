#+test
package containerops

import reg "../containerregistry"
import "core:testing"

@(test)
storage_grammar_admits_only_the_documented_forms :: proc(t: ^testing.T) {
	cmd, message := parse_storage({"--reclaim", "--keep-storage-mib=5", "--keep-storage-mib", "10485760", "--working-dir", "w", "--output=text"})
	testing.expect_value(t, message, "")
	testing.expect_value(t, cmd.keep, Maybe(u64)(10485760))
	testing.expect_value(t, cmd.working_dir, "w")
	testing.expect(t, cmd.reclaim && cmd.text && !cmd.help)
	refused := [?]struct {
		args:    []string,
		message: string,
	} {
		{{"--keep-storage-mib", "1"}, KEEP_REQUIRES_RECLAIM},
		{{"--reclaim", "--keep-storage-mib", "0"}, KEEP_RANGE},
		{{"--reclaim", "--keep-storage-mib", "10485761"}, KEEP_RANGE},
		{{"--reclaim", "--keep-storage-mib", "99999999999999999999"}, KEEP_RANGE},
		{{"--reclaim", "--keep-storage-mib", "1x"}, KEEP_RANGE},
		{{"--reclaim=true"}, FLAG_TAKES_NO_VALUE},
		{{"--working-dir"}, MISSING_VALUE},
		{{"--working-dir="}, MISSING_VALUE},
		{{"--working-dir", "--reclaim"}, MISSING_VALUE},
		{{"--output", "yaml"}, BAD_OUTPUT},
		{{"-r"}, UNKNOWN_ARGUMENT},
		{{"here"}, UNKNOWN_ARGUMENT},
	}
	for entry in refused {
		_, got := parse_storage(entry.args)
		testing.expectf(t, got == entry.message, "%v gave %q", entry.args, got)
	}
}

@(test)
setup_grammar_refuses_repeats_and_values :: proc(t: ^testing.T) {
	cmd, message := parse_setup({"--print-script", "--output", "json"})
	testing.expect_value(t, message, "")
	testing.expect(t, cmd.json && cmd.modes == Setup_Modes{.Print_Script})
	for args in ([][]string{{"--yes", "--yes"}, {"--output=json", "--output=json"}, {"--yes=1"}, {"--output"}, {"x"}, {"--force"}}) {
		_, got := parse_setup(args)
		testing.expectf(t, got != "", "%v was admitted", args)
	}
}

@(test)
setup_decisions_are_exclusive_and_safe :: proc(t: ^testing.T) {
	testing.expect_value(t, decide_setup({}), Setup_Action.Render_Plan)
	testing.expect_value(t, decide_setup({.Dry_Run}), Setup_Action.Render_Plan)
	testing.expect_value(t, decide_setup({.Print_Script}), Setup_Action.Print_Script)
	testing.expect_value(t, decide_setup({.Yes}), Setup_Action.Refuse_No_Pinned_Installer)
	testing.expect_value(t, decide_setup({.Open_Installer}), Setup_Action.Launch_Opener)
	testing.expect_value(t, decide_setup({.Yes, .Open_Installer}), Setup_Action.Conflict)
	testing.expect_value(t, setup_exit(.Refuse_No_Pinned_Installer, true), 1)
	testing.expect_value(t, setup_exit(.Launch_Opener, false), 1)
}

@(test)
setup_plan_text_and_json_are_exact :: proc(t: ^testing.T) {
	script := setup_script(.Darwin)
	defer delete(script)
	testing.expect_value(t, script, "# Install apple-container\n# Official installer: https://github.com/apple/container/releases\n# No pinned installation command is available for this platform.\n")
	other := setup_json(.Other)
	defer delete(other)
	testing.expect_value(t, other, `{"installer":"https://podman.io/docs/installation","runtime":"podman","script":"# Install podman\n# Official installer: https://podman.io/docs/installation\n# No pinned installation command is available for this platform.\n"}` + "\n")
}

@(test)
policy_layers_override_and_zero_clears :: proc(t: ^testing.T) {
	policy := policy_default()
	testing.expect(t, policy_apply_toml(&policy, "title = \"x\"\nwhen = 1979-05-27 07:32:00\n[other]\nlist = [\n 1.5, # c\n]\n[container_storage]\nminimum_free_mib = 1_000\nbuild_cache_budget_mib = 0x10\ncommand_timeout_seconds = 9\nunknown = { a = true }\n"))
	testing.expect_value(t, policy.minimum_free_mib, Maybe(u64)(1000))
	testing.expect_value(t, policy.build_cache_budget_mib, Maybe(u64)(16))
	testing.expect_value(t, policy.command_timeout_seconds, u64(9))
	testing.expect(t, policy_apply_toml(&policy, "[container_storage]\nminimum_free_mib = 0\ncommand_timeout_seconds = 0\n"))
	testing.expect_value(t, policy.minimum_free_mib, Maybe(u64)(nil))
	testing.expect_value(t, policy.command_timeout_seconds, u64(TIMEOUT_DEFAULT))
	testing.expect(t, policy_apply_env(&policy, .Build_Cache_Budget, "7"))
	testing.expect_value(t, policy.build_cache_budget_mib, Maybe(u64)(7))
	for text in ([]string{"", "-1", "1.5", " 1", "18446744073709551616"}) {
		testing.expectf(t, !policy_apply_env(&policy, .Minimum_Free, text), "%q was admitted", text)
	}
	testing.expect(t, !policy_apply_env(&policy, .Command_Timeout, "3601"))
}

@(test)
policy_refuses_malformed_and_alternate_spellings :: proc(t: ^testing.T) {
	refused := [?]string {
		"[container_storage]\nminimum_free_mib = -1\n",
		"[container_storage]\nminimum_free_mib = 1.0\n",
		"[container_storage]\nminimum_free_mib = \"1\"\n",
		"[container_storage]\nminimum_free_mib = 01\n",
		"[container_storage]\ncommand_timeout_seconds = 3601\n",
		"[container_storage]\nminimum_free_mib = 1\nminimum_free_mib = 2\n",
		"[container_storage]\n[container_storage]\n",
		"[[container_storage]]\n",
		"[container_storage.minimum_free_mib]\n",
		"container_storage = { minimum_free_mib = 1 }\n",
		"container_storage.minimum_free_mib = 1\n",
		"[other]\nkey = ???\n",
		"[other]\nkey = \"open\n",
		"[other\n",
		"key\n",
	}
	for text in refused {
		policy := policy_default()
		testing.expectf(t, !policy_apply_toml(&policy, text), "admitted %q", text)
	}
}

@(test)
capacity_reclaim_and_exit_rules_hold :: proc(t: ^testing.T) {
	testing.expect_value(t, volume_status(MIB - 1, 1), Status.Low)
	testing.expect_value(t, volume_status(MIB, 1), Status.Ok)
	// A threshold above 64 bits of bytes never wraps.
	testing.expect_value(t, volume_status(max(u64), max(u64)), Status.Low)
	testing.expect_value(t, worst(.Low, .Unknown), Status.Low)
	testing.expect_value(t, decide_reclaim(false, .Admitted, 1, .Supported), Reclaim_Decision.Skip_Read_Only)
	testing.expect_value(t, decide_reclaim(true, .Apple_Not_Admitted, 1, .Supported), Reclaim_Decision.Unavailable)
	testing.expect_value(t, decide_reclaim(true, .Admitted, nil, .Supported), Reclaim_Decision.Skip_No_Budget)
	testing.expect_value(t, decide_reclaim(true, .Admitted, 1, .Not_Run), Reclaim_Decision.Probe)
	testing.expect_value(t, decide_reclaim(true, .Admitted, 1, .Unsupported), Reclaim_Decision.Unsupported)
	testing.expect_value(t, decide_reclaim(true, .Admitted, 1, .Supported), Reclaim_Decision.Prune)
	testing.expect_value(t, exit_code(.Low, true, true), 3)
	testing.expect_value(t, exit_code(.Unknown, true, false), 1)
	testing.expect_value(t, exit_code(.Unknown, false, false), 0)
}

@(test)
report_renders_sorted_json_and_historical_text :: proc(t: ^testing.T) {
	r: Report
	report_init(&r, {minimum_free_mib = 1, build_cache_budget_mib = 2, command_timeout_seconds = 3})
	defer report_destroy(&r)
	r.runtime = reg.Runtime.Docker
	observe_volume(&r, "/a\"b", 5)
	add_diagnostic(&r, "note")
	usage, ok := canonical_json(` {"b":[1,"\u0041"],"a":0,"a":2.50} `)
	testing.expect(t, ok)
	r.usage = usage
	r.reclaim = false
	out := render_json(&r)
	defer delete(out)
	testing.expect_value(t, out, `{"capacity":[{"availableBytes":5,"path":"/a\"b"}],"diagnostics":["note"],"policy":{"buildCacheBudgetMiB":2,"commandTimeoutSeconds":3,"minimumFreeMiB":1},"reclaim":{"success":false},"runtime":"docker","status":"low","usage":{"a":2.50,"b":[1,"A"]}}` + "\n")
	text := render_text(&r)
	defer delete(text)
	testing.expect_value(t, text, "Container storage: low\nRuntime: docker\nMinimum free: 1 MiB\nBuild cache budget: 2 MiB\nCommand timeout: 3 seconds\n/a\"b: 5 bytes available\nRuntime usage: {\"a\":2.50,\"b\":[1,\"A\"]}\nReclaim: {\"success\":false}\nnote\n")
	for bad in ([]string{"", "{", "{}x", "01", "[1,]", "{\"a\":1}\n{\"a\":2}"}) {
		_, admitted := canonical_json(bad, context.temp_allocator)
		testing.expectf(t, !admitted, "admitted %q", bad)
	}
}
