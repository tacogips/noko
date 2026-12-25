#+test
package main

import "core:mem/virtual"
import "core:strings"
import "core:testing"

@(test)
config_file_mode_is_chosen_only_without_profile_flags :: proc(t: ^testing.T) {
	selected := [][]string{
		{"path"}, {"show", "--effective"}, {"init", "--force"}, {"validate", "--output=json"},
		{"set", "paths.database", "/x/y"}, {"path", "--help", "extra"},
	}
	for args in selected {
		testing.expectf(t, config_file_selected(args), "not selected %v", args)
	}
	profile := [][]string{
		{}, {"wipe"}, {"--help"}, {"path", "--help"}, {"set", "-h"}, {"path", "--profile", "dev"},
		{"path", "--profile-dir", "/r"}, {"path", "--profile=dev"}, {"path", "--profile-dir=/r"},
		{"set", "run_store", "x", "--expected-revision", "1"}, {"init", "--force", "--profile", "dev"},
	}
	for args in profile {
		testing.expectf(t, !config_file_selected(args), "selected %v", args)
	}
}

@(test)
config_file_grammar_rejects_extras_and_duplicates :: proc(t: ^testing.T) {
	c, ok := parse_config_command({"set", "tools.git_executable", "-x", "--output=json"})
	testing.expect(t, ok)
	testing.expect(t, c.sub == .Set && c.alternate_output && c.key == "tools.git_executable" && c.value == "-x")
	s, show_ok := parse_config_command({"show", "--effective", "--output", "json"})
	testing.expect(t, show_ok && s.effective && s.alternate_output)
	refused := [][]string{
		{"path", "--force"}, {"path", "extra"}, {"show", "--output", "text"}, {"path", "--output", "toml"},
		{"path", "--output"}, {"path", "--output", "text", "--output=json"}, {"init", "--effective"},
		{"set", "one"}, {"set", "a", "b", "c"}, {"set", "--bogus", "a"},
	}
	for args in refused {
		_, accepted := parse_config_command(args)
		testing.expectf(t, !accepted, "accepted %v", args)
	}
}

@(test)
config_file_execution_fails_closed_on_the_locator :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	path := config_file_execute({sub = .Path}, "/nonexistent-noko-test", "", a)
	testing.expect_value(t, path.code, 0)
	testing.expect_value(t, path.out, "/nonexistent-noko-test/noko/config.toml\n")
	for sub in ([]Config_Sub{.Show, .Init, .Validate, .Set}) {
		r := config_file_execute({sub = sub}, "/nonexistent-noko-test", "relative", a)
		testing.expectf(t, r.code == 2 && r.out == "", "%v gave %d", sub, r.code)
	}
	bad := config_file_execute({sub = .Path}, "relative/secret", "/Users/alice", a)
	testing.expect_value(t, bad.code, 2)
	testing.expect(t, !strings.contains(bad.err, "secret"))
}
