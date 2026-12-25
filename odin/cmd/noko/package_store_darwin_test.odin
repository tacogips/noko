#+test
package main

import "core:slice"
import "core:testing"

@(test)
package_store_claims_exactly_the_eight_verbs :: proc(t: ^testing.T) {
	for verb in ([]string{"install", "ci", "update", "remove", "checkout", "sync", "run", "temp-run"}) {
		testing.expectf(t, package_store_claims(verb), "unclaimed %s", verb)
	}
	for verb in ([]string{"publish", "init", "validate", "list", "status", "pack", "search", "registry", "Run", ""}) {
		testing.expectf(t, !package_store_claims(verb), "claimed %s", verb)
	}
}

@(test)
package_store_parsing_refuses_before_any_effect :: proc(t: ^testing.T) {
	refused := [][]string {
		{"install"},
		{"install", "a", "--source", "b"},
		{"install", "a", "b"},
		{"install", "https://github.com/o/r", "--source", "b"},
		{"checkout", "https://github.com/o/r", "https://github.com/o/s"},
		{"update", "https://github.com/o/r", "--overwrite"},
		{"remove"},
		{"remove", "a", "--overwrite"},
		{"sync", "a"},
		{"sync", "--scope"},
		{"sync", "--scope", "all", "--scope", "user"},
		{"update", "a", "--local-path", "x", "--registry-local-path", "y"},
		{"run", "a", "--output", "table"},
		{"ci", "--claude", "/x"},
		{"run"},
	}
	for args in refused {
		_, usage := package_store_parse(args, context.temp_allocator)
		testing.expectf(t, usage != "", "accepted %v", args)
	}
}

@(test)
package_store_parsing_keeps_selectors_and_grants :: proc(t: ^testing.T) {
	install, usage := package_store_parse({"install", "--source", "dir", "--locked", "--registry-local-path", "r"}, context.temp_allocator)
	testing.expect_value(t, usage, "")
	testing.expect(t, install.options.target == "dir" && install.options.source == "" && install.options.locked)
	testing.expect_value(t, install.options.local_path, "r")
	for verb in ([]string{"install", "checkout", "update"}) {
		command, problem := package_store_parse({verb, "https://github.com/o/r/tree/main/pkg"}, context.temp_allocator)
		testing.expect(t, problem == "" && command.options.target == "https://github.com/o/r/tree/main/pkg")
	}
	ci, ci_usage := package_store_parse({"ci", "name", "--source", "dir"}, context.temp_allocator)
	testing.expect(t, ci_usage == "" && ci.options.target == "name" && ci.options.source == "dir")
	run, run_usage := package_store_parse({"run", "name", "--authorize-launch", "--claude", "/c", "--working-dir", "w"}, context.temp_allocator)
	testing.expect(t, run_usage == "" && run.working_dir == "w")
	testing.expect(t, slice.equal(run.options.grant, []string{"--authorize-launch", "--claude", "/c"}))
}
