#+test
#+build darwin
package plugincli

import "core:testing"

@(test)
argument_forms_are_exact :: proc(t: ^testing.T) {
	good := [][]string {
		{"config-dir", "fixture"},
		{"config", "show"},
		{"config", "deny", "reader digest", "--scope", "project", "--working-dir", "w"},
		{"config", "--scope", "user", "set-sandbox", "false"},
		{"config", "set-egress", "--release", "r", "--allow-host", "a", "--allow-host", "a"},
		{"config", "set-egress", "--release", "r", "--clear"},
	}
	bad := [][]string {
		{"config"},
		{"config-dir"},
		{"config-dir", "a", "b"},
		{"config-dir", "--ensure"},
		{"config", "show", "extra"},
		{"config", "show", "--"},
		{"config", "show", "--scope=user"},
		{"config", "show", "--scope"},
		{"config", "show", "--scope", "shared"},
		{"config", "show", "--scope", "user", "--scope", "project"},
		{"config", "show", "--working-dir", "a", "--working-dir", "b"},
		{"config", "show", "--output", "json"},
		{"config", "deny", "--force"},
		{"config", "set-auto-install", "true"},
		{"config", "set-sandbox", "true"},
		{"config", "set-sandbox", "r", "off"},
		{"config", "set-egress", "--release", "r"},
		{"config", "set-egress", "--release", "r", "--clear", "--allow-host", "a"},
		{"config", "set-egress", "--release", "r", "--allow-host", ""},
		{"config", "set-egress", "--release", "r", "--allow-host", "-x"},
	}
	for args in good {
		p: Parsed
		testing.expect(t, parse(args, &p), args[len(args) - 1])
	}
	for args in bad {
		p: Parsed
		testing.expect(t, !parse(args, &p), args[len(args) - 1])
	}
}

@(test)
usage_is_decided_before_any_root_is_read :: proc(t: ^testing.T) {
	result := run({"config", "wipe"}, {}, context.allocator)
	defer destroy_result(&result)
	testing.expect_value(t, result.code, EXIT_USAGE)
	testing.expect_value(t, result.diagnostic, USAGE)
	testing.expect_value(t, result.out, "")
}
