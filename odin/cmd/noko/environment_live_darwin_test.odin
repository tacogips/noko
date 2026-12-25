#+test
#+build darwin
package main

import "../../envlive"
import "core:strings"
import "core:testing"

@(test)
environment_live_parse_keeps_authorities_apart :: proc(t: ^testing.T) {
	parsed, ok := environment_live_parse({"reload", "--instance=alpha", "--profile", "team", "--output", "json"})
	testing.expect(t, ok == .Ok && parsed.verb == .Reload && parsed.identity == "alpha" && parsed.profile == "team" && parsed.json)
	plain, plain_ok := environment_live_parse({"status", "--instance", "alpha"})
	testing.expect(t, plain_ok == .Ok && plain.profile == "default" && !plain.json)
	usage := [][]string {
		{"status"},
		{"status", "--instance", "a/b"},
		{"status", "--instance", "alpha", "--instance", "alpha"},
		{"status", "--instance", "alpha", "--profile", "bad/name"},
		{"status", "--instance", "alpha", "--output", "jsonl"},
		{"status", "--instance", "alpha", "--mode", "remote"},
		{"status", "--instance", "alpha", "extra"},
	}
	for args in usage {
		_, result := environment_live_parse(args)
		testing.expectf(t, result == .Usage, "%v gave %v", args, result)
	}
	foreign_urls := []string{"http://example.test", "http://127.0.0.1.example.test", "http://localhost:80@example.test", "ftp://127.0.0.1"}
	for url in foreign_urls {
		_, result := environment_live_parse({"status", "--server", url})
		testing.expectf(t, result == .Invalid_Server, "%s gave %v", url, result)
	}
	_, loopback := environment_live_parse({"status", "--instance", "alpha", "--server", "http://127.0.0.1:8787/graphql"})
	_, token := environment_live_parse({"status", "--instance", "alpha", "--auth-token-file", "/never/opened"})
	testing.expect(t, loopback == .Remote_Unsupported && token == .Remote_Unsupported)
	testing.expect(t, environment_live_selected({"status", "--instance", "alpha"}))
	testing.expect(t, !environment_live_selected({"status", "--profile-dir", "/r", "--instance", "x"}))
	testing.expect(t, !environment_live_selected({"session", "7"}) && !environment_live_selected({"reload", "--help"}))
}

@(test)
environment_live_render_shows_names_and_unsigned_generation :: proc(t: ^testing.T) {
	names: envlive.Names
	testing.expect(t, envlive.names_add(&names, "A") && envlive.names_add(&names, "b"))
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	environment_live_render(&b, "alpha", names, max(u64), true)
	testing.expect_value(t, strings.to_string(b), "{\"instance\":\"alpha\",\"names\":[\"A\",\"b\"],\"generation\":18446744073709551615}\n")
	strings.builder_reset(&b)
	environment_live_render(&b, "alpha", {}, 0, false)
	testing.expect_value(t, strings.to_string(b), "instance: alpha\ngeneration: 0\nnames:\n")
}
