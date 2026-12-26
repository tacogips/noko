#+test
#+build darwin
package main

import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import ct "../../configtoml"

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

	refused_path_storage_fails_the_command(t)
	refused_show_output_prints_nothing(t)
	refused_template_creates_nothing(t)
	unreadable_path_claims_nothing(t)
	late_write_errors_are_not_refusals(t)
}

// A probe that cannot inspect the path gives no JSON claim; the plain path still
// works and needs no probe.
@(private = "file")
unreadable_path_claims_nothing :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	denied :: proc(path: string, allocator: mem.Allocator) -> ct.Probe {return ct.probe_of(13)} // EACCES
	broken :: proc(path: string, allocator: mem.Allocator) -> ct.Probe {return ct.probe_of(5)} // EIO
	absent :: proc(path: string, allocator: mem.Allocator) -> ct.Probe {return ct.probe_of(20)} // ENOTDIR
	for probe in ([]proc(path: string, allocator: mem.Allocator) -> ct.Probe{denied, broken}) {
		r := config_file_execute({sub = .Path, alternate_output = true, probe = probe}, ABSENT_XDG, ABSENT_HOME, a)
		testing.expect_value(t, r.code, 1)
		testing.expect_value(t, r.out, "")
		testing.expect_value(t, r.err, "noko: error: the configuration path cannot be inspected\n")
		plain := config_file_execute({sub = .Path, probe = probe}, ABSENT_XDG, ABSENT_HOME, a)
		testing.expect_value(t, plain.code, 0)
		testing.expect_value(t, plain.out, "/nonexistent-noko-test/noko/config.toml\n")
	}
	r := config_file_execute({sub = .Path, alternate_output = true, probe = absent}, ABSENT_XDG, ABSENT_HOME, a)
	testing.expect_value(t, r.code, 0)
	testing.expect_value(t, r.out, `{"path":"/nonexistent-noko-test/noko/config.toml","source":"xdg","exists":false}` + "\n")
}

// A replaced but unconfirmed file is told apart from a refusal before the rename,
// in both commands and both formats.
@(private = "file")
late_write_errors_are_not_refusals :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	loc := ct.Location{path = "/x/config.toml"}

	init := Config_Command{sub = .Init, alternate_output = true}
	late := config_init_reply(init, loc, .Unconfirmed)
	testing.expect_value(t, late.code, 1)
	testing.expect(t, strings.contains(late.out, `"error":"write_unconfirmed"`))
	testing.expect(t, strings.contains(late.out, "was replaced"))
	early := config_init_reply(init, loc, .Io)
	testing.expect(t, strings.contains(early.out, `"error":"io_error"`) && !strings.contains(early.out, "was replaced"))
	text := config_init_reply({sub = .Init}, loc, .Unconfirmed)
	testing.expect(t, text.code == 1 && text.out == "" && strings.contains(text.err, "was replaced"))

	set := Config_Command{sub = .Set, alternate_output = true, key = "tools.git_executable"}
	unconfirmed := ct.Set_Result{status = .Write_Unconfirmed, message = ct.write_error_message(.Unconfirmed)}
	late = config_set_reply(set, loc, unconfirmed)
	testing.expect_value(t, late.code, 1)
	testing.expect(t, strings.contains(late.out, `"error":"write_unconfirmed"`) && strings.contains(late.out, `"updated":false`))
	early = config_set_reply(set, loc, {status = .Write_Failed, message = ct.write_error_message(.Io)})
	testing.expect(t, strings.contains(early.out, `"error":"config_error"`))
	text = config_set_reply({sub = .Set}, loc, unconfirmed)
	testing.expect(t, text.code == 1 && text.out == "" && strings.contains(text.err, "was replaced"))
}

// Refuses the allocation numbered skip, from zero, that the named procedure asks
// for, once. With unsupported set, that resize is answered the way an allocator
// without one does, and the runtime's fallback runs against the same backing.
@(private = "file")
Command_Fault :: struct {
	backing:     mem.Allocator,
	procedure:   string,
	growth_only: bool,
	skip:        int,
	unsupported: bool,
	seen, hits:  int,
	// Of an unsupported resize: the old block, the size asked for, and what the
	// fallback did with them.
	old:         rawptr, // lifetime: the backing arena, only compared
	asked:       int,
	awaiting:    bool,
	fallbacks:   int,
	releases:    int,
}

@(private = "file")
command_fault_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]byte, mem.Allocator_Error) {
	fault := cast(^Command_Fault)data
	grows := mode == .Resize || mode == .Resize_Non_Zeroed
	asks := grows || mode == .Alloc || mode == .Alloc_Non_Zeroed
	if asks && size > 0 && location.procedure == fault.procedure && (grows || !fault.growth_only) {
		fault.seen += 1
		if fault.seen - 1 == fault.skip {
			fault.hits += 1
			if !fault.unsupported {return nil, .Out_Of_Memory}
			fault.old, fault.asked, fault.awaiting = old_memory, size, true
			return nil, .Mode_Not_Implemented
		}
	}
	if mode == .Free && fault.old != nil && old_memory == fault.old {fault.releases += 1}
	out, err := fault.backing.procedure(fault.backing.data, mode, size, alignment, old_memory, old_size, location)
	if fault.awaiting {
		// The runtime's next request is the replacement block.
		fault.awaiting = false
		if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && size == fault.asked && err == nil {fault.fallbacks += 1}
	}
	return out, err
}

// Runs one command with one allocation refused. It must fire, exit 1 and print
// nothing on stdout.
@(private = "file")
expect_refused :: proc(t: ^testing.T, c: Config_Command, xdg, home, procedure: string, skip: int, growth_only := false, unsupported := false) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	fault := Command_Fault{backing = virtual.arena_allocator(&arena), procedure = procedure, skip = skip, growth_only = growth_only, unsupported = unsupported}
	r := config_file_execute(c, xdg, home, {command_fault_proc, &fault})
	testing.expectf(t, fault.hits == 1, "%v %s %d: fault did not fire", c.sub, procedure, skip)
	testing.expectf(t, r.code == 1 && r.out == "", "%v %s %d: %d %q", c.sub, procedure, skip, r.code, r.out)
	testing.expectf(t, strings.has_prefix(r.err, "noko: error: out of memory"), "%v %s %d: %q", c.sub, procedure, skip, r.err)
	// The diagnostic names no path and no configured value.
	testing.expectf(t, !strings.contains(r.err, "/"), "%v %s %d: %q", c.sub, procedure, skip, r.err)
	if unsupported {
		testing.expectf(t, fault.fallbacks == 1 && fault.releases == 1, "%v %s %d: %d fallbacks, %d releases", c.sub, procedure, skip, fault.fallbacks, fault.releases)
	}
}

@(private = "file")
ABSENT_XDG :: "/nonexistent-noko-test"
@(private = "file")
ABSENT_HOME :: "/Users/alice"

@(private = "file")
refused_path_storage_fails_the_command :: proc(t: ^testing.T) {
	// Both locator alternatives, the path probe and each of the four defaults.
	expect_refused(t, {sub = .Path}, ABSENT_XDG, ABSENT_HOME, "join_path", 0)
	expect_refused(t, {sub = .Path}, "", ABSENT_HOME, "join_path", 0)
	// Only the JSON reply looks at the path.
	expect_refused(t, {sub = .Path, alternate_output = true}, ABSENT_XDG, ABSENT_HOME, "lstat_path", 0)
	for ordinal in 1 ..= 4 {
		expect_refused(t, {sub = .Validate}, ABSENT_XDG, ABSENT_HOME, "join_path", ordinal)
	}
}

@(private = "file")
ABSENT_TOML :: "[paths]\n" +
	"artifact_root = \"/Users/alice/.noko/nokoapp/artifacts\"\n" +
	"database = \"/Users/alice/.noko/nokoapp/sessions/runtime-message-log.sqlite\"\n" +
	"event_root = \"/Users/alice/.noko/nokoapp/events\"\n" +
	"web_auth_root = \"/Users/alice/.noko/web-auth\"\n" +
	"\n[paths.default_container]\n" +
	"\n[plugin_catalog]\nkeys = []\n\n"

@(private = "file")
ABSENT_JSON :: `{
  "paths": {
    "database": "/Users/alice/.noko/nokoapp/sessions/runtime-message-log.sqlite",
    "artifact_root": "/Users/alice/.noko/nokoapp/artifacts",
    "event_root": "/Users/alice/.noko/nokoapp/events",
    "web_auth_root": "/Users/alice/.noko/web-auth",
    "plugin_catalog_url": null,
    "git_executable": null,
    "voice_helper_path": null,
    "default_container": {
      "profile": null,
      "runtime": null,
      "image": null
    }
  },
  "plugin_catalog": {
    "url": null,
    "registry_id": null,
    "keys": []
  }
}
`

// A private directory with no links in its name, removed by the caller.
@(private = "file")
command_home :: proc(t: ^testing.T, a: mem.Allocator) -> (string, bool) {
	base := os.get_env_alloc("TMPDIR", a)
	if base == "" {base = "/tmp"}
	made, made_error := os.make_directory_temp(base, "noko-config-test-*", a)
	if !testing.expect(t, made_error == nil) {return "", false}
	given, clone_error := strings.clone_to_cstring(made, a)
	resolved: [posix.PATH_MAX + 1]u8
	if !testing.expect(t, clone_error == nil && posix.realpath(given, raw_data(resolved[:])) != nil) {return "", false}
	home, err := strings.clone(string(cstring(&resolved[0])), a)
	return home, testing.expect(t, err == nil)
}

@(private = "file")
refused_show_output_prints_nothing :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	effective := Config_Command{sub = .Show, effective = true}
	json := Config_Command{sub = .Show, effective = true, alternate_output = true}
	// The effective table, the keys array, the JSON buffer and both joins of the
	// final line.
	expect_refused(t, effective, ABSENT_XDG, ABSENT_HOME, "table_new", 0)
	expect_refused(t, effective, ABSENT_XDG, ABSENT_HOME, "array_new", 0)
	// JSON quoting and the effective TOML output, each refused both ways.
	for unsupported in ([]bool{false, true}) {
		expect_refused(t, json, ABSENT_XDG, ABSENT_HOME, "write_quoted", 0, true, unsupported)
		expect_refused(t, effective, ABSENT_XDG, ABSENT_HOME, "write_quoted", 0, true, unsupported)
	}
	expect_refused(t, json, ABSENT_XDG, ABSENT_HOME, "line", 0)
	expect_refused(t, json, ABSENT_XDG, ABSENT_HOME, "line", 1)

	absent_toml := config_file_execute(effective, ABSENT_XDG, ABSENT_HOME, a)
	testing.expect_value(t, absent_toml.code, 0)
	testing.expect_value(t, absent_toml.out, ABSENT_TOML)
	absent_json := config_file_execute(json, ABSENT_XDG, ABSENT_HOME, a)
	testing.expect_value(t, absent_json.code, 0)
	testing.expect_value(t, absent_json.out, ABSENT_JSON)

	home, made := command_home(t, a)
	if !made {return}
	defer os.remove_all(home)
	location, le := ct.resolve_config_path("", home, a)
	if !testing.expect_value(t, le, ct.Locate_Error.None) {return}
	RAW :: "# raw bytes stay\n[tools]\ngit_executable = '/usr/bin/git'\n"
	if !testing.expect_value(t, ct.write_config_atomic(location, RAW, false, a), ct.Write_Error.None) {return}

	raw := config_file_execute({sub = .Show}, "", home, a)
	testing.expect_value(t, raw.out, RAW)
	document := config_file_execute({sub = .Show, alternate_output = true}, "", home, a)
	testing.expect_value(t, document.out, "{\n  \"tools\": {\n    \"git_executable\": \"/usr/bin/git\"\n  }\n}\n")
	toml := config_file_execute(effective, "", home, a)
	want := strings.concatenate({
		"[paths]\nartifact_root = \"", home, "/.noko/nokoapp/artifacts\"\n",
		"database = \"", home, "/.noko/nokoapp/sessions/runtime-message-log.sqlite\"\n",
		"event_root = \"", home, "/.noko/nokoapp/events\"\n",
		"git_executable = \"/usr/bin/git\"\n",
		"web_auth_root = \"", home, "/.noko/web-auth\"\n",
		"\n[paths.default_container]\n\n[plugin_catalog]\nkeys = []\n\n",
	}, a)
	testing.expect_value(t, toml.out, want)
}

@(private = "file")
refused_template_creates_nothing :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	home, made := command_home(t, a)
	if !made {return}
	defer os.remove_all(home)

	// How often the buffer grows while the template quotes a path: the last of
	// these is the latest write that can be refused.
	counter := Command_Fault{backing = a, procedure = "write_quoted", growth_only = true, skip = max(int)}
	template, complete := ct.default_template(home, {command_fault_proc, &counter})
	if !testing.expect(t, complete && counter.seen > 0) {return}
	want := strings.concatenate({
		"# Noko configuration (mode 0600)\n\n[paths]\n",
		"database = \"", home, "/.noko/nokoapp/sessions/runtime-message-log.sqlite\"\n",
		"artifact_root = \"", home, "/.noko/nokoapp/artifacts\"\n",
		"event_root = \"", home, "/.noko/nokoapp/events\"\n",
		"web_auth_root = \"", home, "/.noko/web-auth\"\n",
	}, a)
	testing.expect_value(t, template, want)

	location, le := ct.resolve_config_path("", home, a)
	if !testing.expect_value(t, le, ct.Locate_Error.None) {return}
	parent := strings.concatenate({home, "/.config"}, a)
	for unsupported in ([]bool{false, true}) {
		expect_refused(t, {sub = .Init}, "", home, "write_quoted", counter.seen - 1, true, unsupported)
		testing.expectf(t, ct.path_exists(parent, a) == .Absent, "unsupported %v: the parent was created", unsupported)
	}

	SENTINEL :: "# keep\n"
	if !testing.expect_value(t, ct.write_config_atomic(location, SENTINEL, false, a), ct.Write_Error.None) {return}
	// The original stays open, so a replacement cannot take over its inode.
	path_c, clone_error := strings.clone_to_cstring(location.path, a)
	if !testing.expect(t, clone_error == nil) {return}
	original := posix.open(path_c, {.NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, original >= 0) {return}
	defer posix.close(original)
	before: posix.stat_t
	if !testing.expect(t, posix.fstat(original, &before) == .OK) {return}
	for unsupported in ([]bool{false, true}) {
		expect_refused(t, {sub = .Init, force = true}, "", home, "write_quoted", counter.seen - 1, true, unsupported)
		now: posix.stat_t
		testing.expectf(t, posix.lstat(path_c, &now) == .OK && now.st_dev == before.st_dev && now.st_ino == before.st_ino, "unsupported %v: replaced", unsupported)
		held := ct.admit_config(location, home, a)
		testing.expectf(t, held.text == SENTINEL, "unsupported %v: %q", unsupported, held.text)
	}

	healthy := config_file_execute({sub = .Init, force = true}, "", home, a)
	testing.expect_value(t, healthy.code, 0)
	written := ct.admit_config(location, home, a)
	testing.expect_value(t, written.state, ct.Admission_State.Valid)
	testing.expect_value(t, written.text, want)
}
