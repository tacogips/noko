#+test
package authcli

import au "../authusers"
import "core:mem/virtual"
import "core:strings"
import "core:testing"

@(test)
grammar_is_exact :: proc(t: ^testing.T) {
	ok := [?][]string {
		{}, {""}, {"-h"}, {"--help", "junk"}, {"invite", "ada"}, {"invite", ""}, {"users"}, {"users", "--output", "text"},
		{"revoke-user", "ada"}, {"revoke-key", "id"}, {"invite", "--help"}, {"users", "extra", "-h"},
	}
	for args in ok {
		_, message := parse(args)
		testing.expectf(t, message == "", "refused %v", args)
	}
	bad := [?][]string {
		{"other"}, {"invite"}, {"users", "extra"}, {"users", "--output"}, {"users", "--output", "yaml", "--help"},
		{"users", "--output=json"}, {"invite", "a", "b"}, {"invite", "--help", "a", "b"}, {"invite", "--output", "json"},
		{"invite", "-x", "--help"}, {"revoke-key"},
	}
	for args in bad {
		_, message := parse(args)
		testing.expectf(t, message != "", "admitted %v", args)
	}
	command, _ := parse({"users", "--output", "text", "--output", "json"})
	testing.expect_value(t, command.output, Output.Json)
	dashed, refusal := parse({"revoke-key", "--", "-id"})
	testing.expect(t, refusal == "" && dashed.argument == "-id")
}

@(private = "file")
admitted :: proc(text: string) -> (Settings, bool) {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return {}, false}
	defer virtual.arena_destroy(&arena)
	parsed, ok := parse_toml(text, virtual.arena_allocator(&arena))
	if !ok {return {}, false}
	settings, strict := admit_tables(&parsed)
	// Only the fact that a root was selected leaves the arena.
	out: Settings
	if settings.web_auth_root == "/srv/auth" {out.web_auth_root = "/srv/auth"}
	return out, strict
}

@(test)
toml_subset_is_closed :: proc(t: ^testing.T) {
	accepted := [?]string {
		"",
		"# only a comment\r\n\n",
		"a = 1\nb = -9223372036854775808\nc = 1_000\nd = true\ne = 'x\\y'\nf = \"\\u0041\\n\"\n",
		"[other]\nlist = [\n  \"a\", # note\n  'b',\n]\n",
		"[x.y]\nk = []\n[x]\nz = 0\n",
		"plugin = 3\nsandbox = 'no'\n",
	}
	for text, index in accepted {
		_, ok := admitted(text)
		testing.expectf(t, ok, "refused accepted case %d", index)
	}
	refused := [?]string {
		"a = 1\na = 2\n",
		"[a]\n[a]\n",
		"a = 1\n[a]\n",
		"a = 1\n[a.b]\n",
		"[a.b]\n[a]\nb = 1\n",
		"\"a\" = 1\n",
		"a.b = 1\n",
		"a = {}\n",
		"[[a]]\n",
		"[a.b.c]\n",
		"a = 1.5\n",
		"a = 1979-05-27\n",
		"a = \"\"\"x\"\"\"\n",
		"a = '''x'''\n",
		"\ufeffa = 1\n",
		"a = 01\n",
		"a = 9223372036854775808\n",
		"a = [1]\n",
		"a = \"x\n",
		"a = \"\\x\"\n",
		"a = 1 b = 2\n",
		"a = 1\r",
	}
	for text, index in refused {
		_, ok := admitted(text)
		testing.expectf(t, !ok, "admitted refused case %d", index)
	}
}

@(test)
config_tables_are_strict :: proc(t: ^testing.T) {
	selected, ok := admitted("[paths]\nweb_auth_root = \"/srv/auth\"\ndatabase = \"/srv/db/noko.db\"\n")
	testing.expect(t, ok && selected.web_auth_root == "/srv/auth")
	accepted := [?]string {
		"[tools]\ngit_executable = '/usr/bin/git'\nvoice_helper_path = '/opt/v'\n",
		"[plugin.catalog]\nurl = 'anything'\nregistry_id = 'r'\nkeys = ['a']\n",
		"[sandbox.default_container]\nprofile = 'p'\nruntime = 'podman'\nimage = 'i:1'\n",
		"[plugin]\nother = 1\n[sandbox]\nother = 'x'\n[unknown]\nweb_auth_root = 'relative'\n",
	}
	for text, index in accepted {
		_, admitted_ok := admitted(text)
		testing.expectf(t, admitted_ok, "refused accepted case %d", index)
	}
	refused := [?]string {
		"paths = 'x'\n",
		"tools = 1\n",
		"[paths]\nother = '/a'\n",
		"[paths]\nweb_auth_root = 1\n",
		"[paths]\nweb_auth_root = 'relative'\n",
		"[paths]\nweb_auth_root = '/'\n",
		"[paths]\nweb_auth_root = '/a/../b'\n",
		"[paths]\nweb_auth_root = \"/a\\nb\"\n",
		"[paths]\ndatabase = '/noko.db'\n",
		"[paths.nested]\n",
		"[tools.nested]\n",
		"[tools]\nother = '/a'\n",
		"[tools]\ngit_executable = 'git'\n",
		"[plugin]\ncatalog = 1\n",
		"[plugin.catalog]\nother = 'x'\n",
		"[plugin.catalog]\nkeys = 'x'\n",
		"[plugin.catalog]\nurl = 1\n",
		"[sandbox]\ndefault_container = 1\n",
		"[sandbox.default_container]\nprofile = ''\n",
		"[sandbox.default_container]\nimage = 'a b'\n",
		"[sandbox.default_container]\nruntime = 'other'\n",
		"[sandbox.default_container]\nother = 'x'\n",
	}
	for text, index in refused {
		_, admitted_ok := admitted(text)
		testing.expectf(t, !admitted_ok, "admitted refused case %d", index)
	}
}

@(private = "file")
check :: proc(t: ^testing.T, users: []au.User, output: Output, want: string) {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	render_users(users, output, &b)
	testing.expect_value(t, strings.to_string(b), want)
}

@(test)
rendering_is_exact :: proc(t: ^testing.T) {
	id, _ := au.parse_id("00000000-0000-4000-8000-000000000001")
	rows := []au.User{{id, `a"\é`, true}, {id, "b", false}}
	check(t, nil, .Pretty, "[\n\n]\n")
	check(t, nil, .Json, "{\"users\":[]}\n")
	check(t, nil, .Text, "")
	check(t, rows[1:], .Pretty, "[\n  {\n    \"enabled\": false,\n    \"id\": \"00000000-0000-4000-8000-000000000001\",\n    \"name\": \"b\"\n  }\n]\n")
	check(t, rows[:1], .Json, `{"users":[{"enabled":true,"id":"00000000-0000-4000-8000-000000000001","name":"a\"\\é"}]}` + "\n")
	check(t, rows[1:], .Text, "00000000-0000-4000-8000-000000000001\tb\tdisabled\n")
}
