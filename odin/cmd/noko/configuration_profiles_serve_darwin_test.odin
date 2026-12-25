#+test
#+build darwin
package main

import "core:testing"

@(test)
config_profiles_parse_accepts_only_the_exact_form :: proc(t: ^testing.T) {
	for word in ([]string{"read", "create-profile", "switch-profile", "remove-profile"}) {
		opts, help, ok := config_profiles_parse({"--configuration-profiles", "--profile-dir", "/a/b", "--allow", word, "--once"})
		testing.expect(t, ok && !help)
		testing.expect_value(t, opts.root, "/a/b")
	}
	_, help, ok := config_profiles_parse({"--configuration-profiles", "--help"})
	testing.expect(t, ok && help)
	for bad in ([][]string{
		{"--configuration-profiles"},
		{"--configuration-profiles", "--profile-dir", "/a", "--allow", "read"},
		{"--configuration-profiles", "--profile-dir", "/a", "--allow", "admin", "--once"},
		{"--configuration-profiles", "--profile-dir", "relative", "--allow", "read", "--once"},
		{"--configuration-profiles", "--profile-dir", "/a", "--allow", "read", "--once", "--once"},
		{"--configuration-profiles", "--profile-dir", "/a", "--profile-dir", "/b", "--once"},
		{"--configuration-profiles", "--profile-dir", "/a", "--allow", "read", "--configuration"},
		{"--configuration", "--configuration-profiles", "--allow", "read", "--once", "--help"},
		{"--once", "--configuration-profiles", "--profile-dir", "/a", "--allow", "read"},
	}) {
		_, _, admitted := config_profiles_parse(bad)
		testing.expectf(t, !admitted, "%v", bad)
	}
}
