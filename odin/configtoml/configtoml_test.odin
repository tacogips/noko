#+test
#+build darwin
package configtoml

import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
Fixture :: struct {
	arena:     virtual.Arena,
	allocator: mem.Allocator,
	home:      string,
	location:  Location,
}

// A private home below the test's working directory. The gate runs tests from
// an isolated run directory, and the resolved name has no links.
@(private = "file")
fixture_open :: proc(t: ^testing.T, f: ^Fixture) -> bool {
	if !testing.expect(t, virtual.arena_init_growing(&f.arena) == nil) {return false}
	f.allocator = virtual.arena_allocator(&f.arena)
	cwd: [posix.PATH_MAX + 1]u8
	if !testing.expect(t, posix.realpath(".", raw_data(cwd[:])) != nil) {return false}
	template := strings.concatenate({string(cstring(&cwd[0])), "/configtoml-XXXXXX"}, f.allocator)
	buf := make([]u8, len(template) + 1, f.allocator)
	copy(buf, template)
	if !testing.expect(t, posix.mkdtemp(raw_data(buf)) != nil) {return false}
	f.home = string(buf[:len(template)])
	location, le := resolve_config_path("", f.home, f.allocator)
	f.location = location
	return testing.expect_value(t, le, Locate_Error.None)
}

@(private = "file")
cstr :: proc(f: ^Fixture, parts: ..string) -> cstring {
	return strings.clone_to_cstring(strings.concatenate(parts, f.allocator), f.allocator)
}

@(private = "file")
fixture_close :: proc(f: ^Fixture) {
	for leaf in ([]string{"/.config/noko/config.toml", "/.config/noko/alias", "/target"}) {
		_ = posix.unlink(cstr(f, f.home, leaf))
	}
	for leaf in ([]string{"/.config/noko", "/.config", ""}) {
		_ = posix.rmdir(cstr(f, f.home, leaf))
	}
	virtual.arena_destroy(&f.arena)
}

// Write raw bytes at path with mode, replacing whatever the name held.
@(private = "file")
put_file :: proc(t: ^testing.T, f: ^Fixture, path: cstring, text: string, mode: u16 = 0o600) {
	_ = posix.unlink(path)
	fd := posix.open(path, {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)mode)
	if !testing.expect(t, fd >= 0) {return}
	defer posix.close(fd)
	testing.expect(t, posix.fchmod(fd, transmute(posix.mode_t)mode) == .OK)
	testing.expect_value(t, int(posix.write(fd, raw_data(text), uint(len(text)))), len(text))
}

@(test)
locator_prefers_xdg_and_fails_closed :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	xdg, e1 := resolve_config_path("/tmp/xdg/", "/Users/alice", a)
	testing.expect_value(t, e1, Locate_Error.None)
	testing.expect_value(t, xdg.path, "/tmp/xdg/noko/config.toml")
	testing.expect_value(t, xdg.source, Path_Source.Xdg)
	home, e2 := resolve_config_path("", "/Users/alice", a)
	testing.expect_value(t, e2, Locate_Error.None)
	testing.expect_value(t, home.path, "/Users/alice/.config/noko/config.toml")
	testing.expect_value(t, home.source, Path_Source.Home)
	for bad in ([]string{"relative/xdg", "/tmp/../escape", "/tmp/\x00bad", "/tmp\\bad"}) {
		_, e := resolve_config_path(bad, "/Users/alice", a)
		testing.expect_value(t, e, Locate_Error.Invalid_Xdg_Config_Home)
	}
	for bad in ([]string{"", "relative"}) {
		_, e := resolve_config_path("", bad, a)
		testing.expect_value(t, e, Locate_Error.Missing_Or_Invalid_Home)
	}
	testing.expect(t, is_valid_abs_path("/tmp/app..data/x"))
}

@(test)
catalog_url_policy_matches_history :: proc(t: ^testing.T) {
	accepted := []string{
		"https://example.com/catalog", "https://[2001:db8::1]/", "https://[::ffff:192.0.2.1]/",
		"https://[1:2:3:4:5:6:192.0.2.1]/", "http://[::0.0.0.1]/", "http://localhost:8080/catalog",
		"http://LOCALHOST/", "http://127.0.0.1/catalog", "http://[::1]:8080/",
	}
	for url in accepted {
		testing.expectf(t, valid_catalog_url(url), "rejected %s", url)
	}
	refused := []string{
		"http://example.com", "http://localhost.evil", "http://localhost@evil", "https://", "https://bad host",
		"https://%", "https://example.com:65536", "https://example.com:", "https://example..com", "https://[::1",
		"https://999.0.0.1", "https://01.2.3.4", "https://[192.0.2.1::]/", "https://[::ffff:192.168.001.1]/",
		"https://[::ffff:256.1.1.1]/", "https://[1::2::3]/", "http://[::ffff:127.0.0.1]/", "ftp://localhost/",
		"https://a\\b.com",
	}
	for url in refused {
		testing.expectf(t, !valid_catalog_url(url), "accepted %s", url)
	}
}

@(test)
toml_reader_is_strict_and_keeps_values :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	text := `top = 0x1F
when = 1979-05-27 07:32:00Z
ratio = -1_000.5e+2
[media.tools]
names = ["a", 'b',
  """c""",] # trailing
point = { x = 1, y.z = true }
[[list]]
n = 1
[[list]]
n = 2
`
	root, ok := parse_toml(text, a)
	if !testing.expect(t, ok) {return}
	out := render_toml(root, a)
	again, ok2 := parse_toml(out, a)
	if !testing.expectf(t, ok2, "canonical output does not parse: %s", out) {return}
	testing.expect_value(t, render_toml(again, a), out)
	testing.expect_value(t, render_json(again, false, a), render_json(root, false, a))
	testing.expect(t, strings.contains(out, "top = 0x1F\n"))
	testing.expect(t, strings.contains(render_json(root, false, a), `"top":31`))

	bad := []string{
		"a = 1\na = 2", "[a]\n[a]", "a.b = 1\n[a]", "a = {b = 1}\n[a.c]", "a = []\n[[a]]", "[paths\nbad",
		"a = 01", "a = 1__0", "a = \"x", "a = 1 b = 2", "a = 2024-02-30", "a = +0x1", "a =", "= 1",
		"a = 9223372036854775808", "a = {b = 1,}", "a = \"\\q\"", "a = 1 # \x01",
	}
	for document in bad {
		_, accepted := parse_toml(document, a)
		testing.expectf(t, !accepted, "accepted %q", document)
	}
	deep := strings.concatenate({"a = ", strings.repeat("[", 4096, a)}, a)
	_, accepted := parse_toml(deep, a)
	testing.expect(t, !accepted)
}

@(test)
document_validation_names_the_failure :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	Case :: struct {
		text: string,
		kind: Admission_Kind,
	}
	cases := []Case{
		{"[paths]\nunknown = '/tmp/x'", .Unknown_Field},
		{"[tools]\nshell = '/bin/sh'", .Unknown_Field},
		{"[plugin.catalog]\nmirror = 'x'", .Unknown_Field},
		{"[sandbox.default_container]\nuser = 'x'", .Unknown_Field},
		{"paths = 1", .Toml_Syntax},
		{"[paths]\ndatabase = 1", .Toml_Syntax},
		{"[plugin.catalog]\nkeys = [1]", .Toml_Syntax},
		{"[paths]\ndatabase = 'relative'", .Invalid_Path},
		{"[paths]\ndatabase = '/db'", .Invalid_Path},
		{"[paths]\nartifact_root = '/'", .Invalid_Path},
		{"[plugin.catalog]\nurl = 'http://example.com'", .Invalid_Url},
		{"[sandbox.default_container]\nruntime = 'rkt'", .Invalid_Default_Container},
		{"[sandbox.default_container]\nimage = 'a b'", .Invalid_Default_Container},
		{"[media.tools]\nanything = 1\n[plugin]\nother = 2\n[sandbox]\nmode = 'x'", .None},
	}
	for c in cases {
		_, _, error := parse_and_validate_toml(c.text, "/Users/alice", a)
		testing.expectf(t, error.kind == c.kind, "%q gave %v", c.text, error.kind)
	}
	config, _, _ := parse_and_validate_toml("", "/Users/alice", a)
	testing.expect_value(t, config.paths.database, "/Users/alice/.noko/nokoapp/sessions/runtime-message-log.sqlite")
	testing.expect_value(t, config.paths.web_auth_root, "/Users/alice/.noko/web-auth")
}

@(test)
admission_reads_only_private_single_files :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {return}
	defer fixture_close(&f)
	a := f.allocator
	path := cstr(&f, f.location.path)

	absent := admit_config(f.location, f.home, a)
	testing.expect_value(t, absent.state, Admission_State.Absent_Defaults)
	testing.expect(t, !path_exists(f.location.path, a))
	testing.expect(t, !path_exists(strings.concatenate({f.home, "/.config"}, a), a))

	testing.expect_value(t, write_config_atomic(f.location, default_template(f.home, a), false, a), Write_Error.None)
	testing.expect_value(t, admit_config(f.location, f.home, a).state, Admission_State.Valid)

	put_file(t, &f, path, "[paths\nbad")
	testing.expect_value(t, admit_config(f.location, f.home, a).error.kind, Admission_Kind.Toml_Syntax)
	not_utf8 := []u8{'a', ' ', '=', ' ', '\'', 0xff, '\''}
	put_file(t, &f, path, string(not_utf8))
	testing.expect_value(t, admit_config(f.location, f.home, a).error.kind, Admission_Kind.Invalid_Utf8)
	put_file(t, &f, path, "", 0o644)
	testing.expect_value(t, admit_config(f.location, f.home, a).error.kind, Admission_Kind.Insecure_Permissions)
	put_file(t, &f, path, "")
	testing.expect(t, posix.link(path, cstr(&f, f.home, "/.config/noko/alias")) == .OK)
	testing.expect_value(t, admit_config(f.location, f.home, a).error.kind, Admission_Kind.Symlink_Or_Hardlink)
	testing.expect_value(t, write_config_atomic(f.location, "", true, a), Write_Error.Inadmissible_Target)
}

@(test)
force_never_replaces_a_link_or_its_target :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {return}
	defer fixture_close(&f)
	a := f.allocator
	path := cstr(&f, f.location.path)
	target := cstr(&f, f.home, "/target")
	testing.expect_value(t, write_config_atomic(f.location, "", false, a), Write_Error.None)
	testing.expect_value(t, write_config_atomic(f.location, "x = 1\n", false, a), Write_Error.Already_Exists)
	put_file(t, &f, target, "keep-me")
	testing.expect(t, posix.unlink(path) == .OK)
	testing.expect(t, posix.symlink(target, path) == .OK)
	testing.expect_value(t, admit_config(f.location, f.home, a).error.kind, Admission_Kind.Symlink_Or_Hardlink)
	testing.expect_value(t, write_config_atomic(f.location, "x = 1\n", true, a), Write_Error.Inadmissible_Target)
	s: posix.stat_t
	testing.expect(t, posix.stat(target, &s) == .OK)
	testing.expect_value(t, int(s.st_size), len("keep-me"))
}

@(test)
set_edits_one_key_and_validates_before_writing :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {return}
	defer fixture_close(&f)
	a := f.allocator
	path := cstr(&f, f.location.path)

	r := set_config_key(f.location, f.home, "tools.git_executable", "/usr/bin/git", a)
	testing.expect_value(t, r.status, Set_Status.Updated)
	put_file(t, &f, path, "[media.tools]\nkeep = 'yes'\n[tools]\ngit_executable = '/usr/bin/git'\n")
	r = set_config_key(f.location, f.home, "tools.git_executable", "", a)
	testing.expect_value(t, r.status, Set_Status.Updated)
	after := admit_config(f.location, f.home, a)
	testing.expect(t, strings.contains(after.text, "[media.tools]\nkeep = \"yes\"\n"))
	testing.expect(t, after.config.paths.git_executable == nil)

	for bad in ([][2]string{{"paths.database", ""}, {"paths.database", "relative"}, {"plugin.catalog.url", "http://example.com"}, {"sandbox.default_container.runtime", "rkt"}, {"paths.unknown", "/x"}}) {
		refused := set_config_key(f.location, f.home, bad[0], bad[1], a)
		testing.expectf(t, refused.status == .Usage, "%v gave %v", bad, refused.status)
		testing.expect_value(t, admit_config(f.location, f.home, a).text, after.text)
	}
	put_file(t, &f, path, "broken =")
	r = set_config_key(f.location, f.home, "paths.database", "/tmp/x/noko.sqlite", a)
	testing.expect_value(t, r.status, Set_Status.Corrupt_Existing)
}
