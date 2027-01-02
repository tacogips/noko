#+test
#+build darwin
package configtoml

import "core:mem"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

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
	for leaf in ([]string{"/.config/noko/config.toml", "/.config/noko/alias", "/.config/noko/moved", "/target"}) {
		_ = posix.unlink(cstr(f, f.home, leaf))
	}
	for leaf in ([]string{"/.config/noko", "/.config", ""}) {
		_ = posix.rmdir(cstr(f, f.home, leaf))
	}
	virtual.arena_destroy(&f.arena)
}

// Whether a name is there; a probe that could not be asked is a failed test.
@(private = "file")
exists :: proc(path: string, a: mem.Allocator) -> bool {
	return path_exists(path, a) != .Absent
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
	out, rendered := render_toml(root, a)
	testing.expect(t, rendered)
	again, ok2 := parse_toml(out, a)
	if !testing.expectf(t, ok2, "canonical output does not parse: %s", out) {return}
	second, rendered_again := render_toml(again, a)
	testing.expect(t, rendered_again)
	testing.expect_value(t, second, out)
	first_json, json_ok := render_json(root, false, a)
	again_json, again_ok := render_json(again, false, a)
	testing.expect(t, json_ok && again_ok)
	testing.expect_value(t, again_json, first_json)
	testing.expect(t, strings.contains(out, "top = 0x1F\n"))
	testing.expect(t, strings.contains(first_json, `"top":31`))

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
	refused_growth_fails_the_parse(t)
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
	refused_key_storage_gives_no_partial_config(t)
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
	testing.expect(t, !exists(f.location.path, a))
	testing.expect(t, !exists(strings.concatenate({f.home, "/.config"}, a), a))

	template, complete := default_template(f.home, a)
	testing.expect(t, complete)
	testing.expect_value(t, write_config_atomic(f.location, template, false, a), Write_Error.None)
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

	replaced_reads_are_complete_or_contended(t)
	a_set_edits_the_file_that_holds_the_name(t)
	probes_claim_only_what_was_seen(t)
	interrupted_transfers_are_bounded(t)
}

// The guarded read of a set meets a file moved aside by a writer that takes no
// guard.
@(private = "file")
Mover :: struct {
	t:       ^testing.T, // lifetime: the running test
	f:       ^Fixture, // lifetime: the fixture of the running test
	symlink: bool,
	hits:    int,
	renames: int,
}

@(private = "file")
FOREIGN_DOCUMENT :: "[media.tools]\nunrelated = 'new'\n"

@(private = "file")
mover_hook :: proc(data: rawptr, stage: Write_Stage) {
	m := cast(^Mover)data
	if stage == .Renamed {m.renames += 1}
	if stage != .Opened {return}
	m.hits += 1
	if m.hits != 1 {return}
	path := cstr(m.f, m.f.location.path)
	moved := cstr(m.f, m.f.home, "/.config/noko/moved")
	testing.expect(m.t, posix.rename(path, moved) == 0)
	if m.symlink {
		testing.expect(m.t, posix.symlink(moved, path) == .OK)
	} else {
		put_file(m.t, m.f, path, FOREIGN_DOCUMENT)
	}
}

@(private = "file")
a_set_edits_the_file_that_holds_the_name :: proc(t: ^testing.T) {
	ORIGINAL :: "[media.tools]\nold = 'yes'\n"
	for symlink in ([]bool{false, true}) {
		f: Fixture
		if !fixture_open(t, &f) {return}
		defer fixture_close(&f)
		a := f.allocator
		if !testing.expect_value(t, write_config_atomic(f.location, ORIGINAL, false, a), Write_Error.None) {return}
		m := Mover{t = t, f = &f, symlink = symlink}
		got := set_config_key_hooked(f.location, f.home, "tools.git_executable", "/usr/bin/git", {data = &m, call = mover_hook}, a)
		if symlink {
			testing.expect_value(t, got.status, Set_Status.Corrupt_Existing)
			testing.expect_value(t, m.hits, 1)
			testing.expect_value(t, m.renames, 0)
			link: posix.stat_t
			testing.expect(t, posix.lstat(cstr(&f, f.location.path), &link) == .OK && meta_of(link).mode & TYPE_MASK == TYPE_LINK)
			fd := posix.open(cstr(&f, f.home, "/.config/noko/moved"), {.NOFOLLOW, .CLOEXEC})
			if !testing.expect(t, fd >= 0) {return}
			defer posix.close(fd)
			held: [64]u8
			n := posix.read(fd, raw_data(held[:]), len(held))
			testing.expect(t, n == len(ORIGINAL) && string(held[:n]) == ORIGINAL)
		} else {
			testing.expect_value(t, got.status, Set_Status.Updated)
			testing.expect_value(t, m.hits, 2)
			testing.expect_value(t, m.renames, 1)
			text := admit_config(f.location, f.home, a).text
			testing.expectf(t, strings.contains(text, "unrelated = \"new\""), "the newer key was lost: %q", text)
			testing.expectf(t, strings.contains(text, "git_executable = \"/usr/bin/git\""), "%q", text)
			testing.expectf(t, !strings.contains(text, "old = "), "the moved document was edited: %q", text)
		}
	}
}

// Absence is claimed only for ENOENT and ENOTDIR; a dangling link is there.
@(private = "file")
probes_claim_only_what_was_seen :: proc(t: ^testing.T) {
	Case :: struct {
		err:  i32,
		want: Probe,
	}
	// 0, ENOENT, ENOTDIR, ENOMEM, EACCES, EIO, ELOOP
	for c in ([]Case{{0, .Present}, {2, .Absent}, {20, .Absent}, {12, .Out_Of_Memory}, {13, .Unreadable}, {5, .Unreadable}, {62, .Unreadable}}) {
		testing.expectf(t, probe_of(c.err) == c.want, "errno %d: %v", c.err, probe_of(c.err))
	}

	f: Fixture
	if !fixture_open(t, &f) {return}
	defer fixture_close(&f)
	a := f.allocator
	testing.expect_value(t, path_exists(f.location.path, a), Probe.Absent)
	testing.expect_value(t, write_config_atomic(f.location, "", false, a), Write_Error.None)
	testing.expect_value(t, path_exists(f.location.path, a), Probe.Present)
	// A file in the place of a directory.
	below := strings.concatenate({f.location.path, "/below"}, a)
	testing.expect_value(t, path_exists(below, a), Probe.Absent)
	path := cstr(&f, f.location.path)
	testing.expect(t, posix.unlink(path) == .OK)
	testing.expect(t, posix.symlink("/nonexistent-noko-test", path) == .OK)
	testing.expect_value(t, path_exists(f.location.path, a), Probe.Present)
	// EACCES for real. A superuser would not meet it.
	if posix.geteuid() != 0 {
		parent := cstr(&f, f.home, "/.config/noko")
		testing.expect(t, posix.chmod(parent, {}) == .OK)
		testing.expect_value(t, path_exists(f.location.path, a), Probe.Unreadable)
		testing.expect(t, posix.chmod(parent, transmute(posix.mode_t)u16(0o700)) == .OK)
	}
}

// A change made right after a reader opened the file, before it inspects it.
@(private = "file")
Swap :: enum u8 {
	Once, // one atomic replacement
	Always, // a replacement on every attempt
	Hard_Link, // a second name for the open file
	Symlink, // the name becomes a symbolic link
	Unsafe, // a replacement another user could read
	Moved_Aside, // the file is moved aside and another takes the name, with no guard
	Moved_Symlink, // the file is moved aside and the name links back to it
}

@(private = "file")
Swapper :: struct {
	t:    ^testing.T, // lifetime: the running test
	f:    ^Fixture, // lifetime: the fixture of the running test
	swap: Swap,
	hits: int,
}

@(private = "file")
NEW_DOCUMENT :: "[tools]\ngit_executable = '/usr/bin/true'\n"

@(private = "file")
swap_hook :: proc(data: rawptr, stage: Write_Stage) {
	if stage != .Opened {return}
	s := cast(^Swapper)data
	s.hits += 1
	a := s.f.allocator
	path := cstr(s.f, s.f.location.path)
	switch s.swap {
	case .Once:
		if s.hits == 1 {testing.expect_value(s.t, write_config_atomic(s.f.location, NEW_DOCUMENT, true, a), Write_Error.None)}
	case .Always:
		testing.expect_value(s.t, write_config_atomic(s.f.location, NEW_DOCUMENT, true, a), Write_Error.None)
	case .Hard_Link:
		testing.expect(s.t, posix.link(path, cstr(s.f, s.f.home, "/.config/noko/alias")) == .OK)
	case .Symlink:
		put_file(s.t, s.f, cstr(s.f, s.f.home, "/target"), NEW_DOCUMENT)
		testing.expect(s.t, posix.unlink(path) == .OK)
		testing.expect(s.t, posix.symlink(cstr(s.f, s.f.home, "/target"), path) == .OK)
	case .Unsafe:
		if s.hits == 1 {put_file(s.t, s.f, path, NEW_DOCUMENT, 0o644)}
	case .Moved_Aside:
		if s.hits == 1 {
			testing.expect(s.t, posix.rename(path, cstr(s.f, s.f.home, "/.config/noko/moved")) == 0)
			put_file(s.t, s.f, path, NEW_DOCUMENT)
		}
	case .Moved_Symlink:
		moved := cstr(s.f, s.f.home, "/.config/noko/moved")
		testing.expect(s.t, posix.rename(path, moved) == 0)
		testing.expect(s.t, posix.symlink(moved, path) == .OK)
	}
}

@(private = "file")
replaced_reads_are_complete_or_contended :: proc(t: ^testing.T) {
	for swap in Swap {
		f: Fixture
		if !fixture_open(t, &f) {return}
		defer fixture_close(&f)
		a := f.allocator
		testing.expect_value(t, write_config_atomic(f.location, "[media.tools]\nold = 'yes'\n", false, a), Write_Error.None)
		s := Swapper{t = t, f = &f, swap = swap}
		got := admit_config_hooked(f.location, f.home, {data = &s, call = swap_hook}, a)
		switch swap {
		case .Once, .Moved_Aside:
			testing.expect_value(t, s.hits, 2)
			testing.expect_value(t, got.state, Admission_State.Valid)
			testing.expect_value(t, got.text, NEW_DOCUMENT)
		case .Always:
			testing.expect_value(t, s.hits, ADMIT_ATTEMPTS)
			testing.expect_value(t, got.error.kind, Admission_Kind.Unreadable)
			testing.expect(t, strings.contains(got.error.message, "replaced by another writer"))
		case .Hard_Link, .Symlink, .Moved_Symlink:
			testing.expect_value(t, s.hits, 1)
			testing.expect_value(t, got.error.kind, Admission_Kind.Symlink_Or_Hardlink)
		case .Unsafe:
			testing.expect_value(t, s.hits, 2)
			testing.expect_value(t, got.error.kind, Admission_Kind.Insecure_Permissions)
		}
	}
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

	stale_edit_keeps_the_other_key(t, present = true)
	stale_edit_keeps_the_other_key(t, present = false)
	guard_covers_publication_and_sync(t, init = false)
	guard_covers_publication_and_sync(t, init = true)
	refusals_create_nothing(t)
	short_read_growth_publishes_nothing(t)
	refused_allocations_publish_nothing(t)
	refused_dotted_edit_reports_memory(t)
	guard_wait_and_late_errors(t)
	refused_stage_names_open_nothing(t)
	substituted_stages_are_never_published(t)
	altered_stages_are_never_published(t)
}

@(private = "file")
Write_Event :: enum u8 {Sync_Stage, Close_Stage, Renamed, Sync_Guard, Close_Guard}

// Scripts the lock and the clock and fails a sync or a close after the real one.
@(private = "file")
Write_Script :: struct {
	lock_errno: i32, // answered while refusals remain
	refusals:   int, // lock attempts refused, -1 for every one
	bad_syncs:  bit_set[Write_Handle],
	bad_closes: bit_set[Write_Handle],
	available_at: time.Duration, // when nonzero, every attempt before it is refused
	oversleep:    time.Duration, // added to each pause
	lock_cost:    time.Duration, // spent inside a successful lock call
	// Observed.
	attempts, contended, locked, opens, stages, renames: int,
	last_attempt, last_pause, last_pause_from: time.Duration,
	other_operation: bool, // a lock call that could block
	elapsed:    time.Duration, // virtual, advanced by each pause
	events:     [8]Write_Event,
	count:      int,
}

@(private = "file")
note :: proc(s: ^Write_Script, event: Write_Event) {
	if s.count < len(s.events) {s.events[s.count] = event}
	s.count += 1
}

@(private = "file")
scripted_write :: proc(s: ^Write_Script) -> Write_Hook {
	return {
		data = s,
		call = proc(data: rawptr, stage: Write_Stage) {
			s := cast(^Write_Script)data
			#partial switch stage {
			case .Contended: s.contended += 1
			case .Locked: s.locked += 1
			case .Staging: s.opens += 1
			case .Staged: s.stages += 1
			case .Renamed:
				s.renames += 1
				note(s, .Renamed)
			}
		},
		lock = proc(data: rawptr, fd, operation: i32) -> i32 {
			s := cast(^Write_Script)data
			s.attempts += 1
			s.last_attempt = s.elapsed
			s.other_operation ||= operation != LOCK_EXCLUSIVE | LOCK_NONBLOCK
			// A runaway loop is let through, so the test ends and fails.
			held := s.elapsed < s.available_at if s.available_at > 0 else s.refusals != 0
			if !held || s.attempts > 1000 {
				s.elapsed += s.lock_cost
				return 0
			}
			if s.refusals > 0 {s.refusals -= 1}
			return s.lock_errno
		},
		elapsed = proc(data: rawptr) -> time.Duration {return (cast(^Write_Script)data).elapsed},
		pause = proc(data: rawptr, duration: time.Duration) {
			s := cast(^Write_Script)data
			s.last_pause, s.last_pause_from = duration, s.elapsed
			s.elapsed += duration + s.oversleep
		},
		sync = proc(data: rawptr, fd: i32, handle: Write_Handle) -> bool {
			s := cast(^Write_Script)data
			note(s, .Sync_Stage if handle == .Stage else .Sync_Guard)
			synced := posix.fsync(posix.FD(fd)) == .OK
			return synced && handle not_in s.bad_syncs
		},
		close = proc(data: rawptr, fd: i32, handle: Write_Handle) -> bool {
			s := cast(^Write_Script)data
			note(s, .Close_Stage if handle == .Stage else .Close_Guard)
			closed := posix.close(posix.FD(fd)) == .OK
			return closed && handle not_in s.bad_closes
		},
	}
}

@(private = "file")
EWOULDBLOCK_ERRNO :: 35
@(private = "file")
EINTR_ERRNO :: 4
@(private = "file")
EBADF_ERRNO :: 9

// Every row runs as `init --force` and as `set`.
@(private = "file")
guard_wait_and_late_errors :: proc(t: ^testing.T) {
	ORIGINAL :: "[media.tools]\nkeep = 'yes'\n"
	Row :: struct {
		name:      string,
		script:    Write_Script,
		error:     Write_Error,
		replaced:  bool,
		stages:    int,
		contended: int,
		locked:    int, // times the guard was reported held
		events:    []Write_Event, // nil when not judged
		attempts:  int, // 0 when not judged
	}
	// Pauses of 1 to 32 ms take 63 ms and 198 of 50 ms reach 9963 ms: the 205th
	// attempt is followed by a 37 ms pause and no 206th attempt is made.
	ATTEMPTS :: 205
	rows := []Row{
		{"healthy", {}, .None, true, 1, 0, 1, {.Sync_Stage, .Close_Stage, .Renamed, .Sync_Guard, .Close_Guard}, 1},
		{"contention then acquisition", {lock_errno = EWOULDBLOCK_ERRNO, refusals = 3}, .None, true, 1, 1, 1, nil, 4},
		{"permanent contention", {lock_errno = EWOULDBLOCK_ERRNO, refusals = -1}, .Busy, false, 0, 1, 0, {.Close_Guard}, ATTEMPTS},
		{"interrupted then acquisition", {lock_errno = EINTR_ERRNO, refusals = 3}, .None, true, 1, 0, 1, nil, 4},
		{"interrupted for ever", {lock_errno = EINTR_ERRNO, refusals = -1}, .Busy, false, 0, 0, 0, {.Close_Guard}, ATTEMPTS},
		{"free only at the deadline", {lock_errno = EWOULDBLOCK_ERRNO, available_at = LOCK_LIMIT}, .Busy, false, 0, 1, 0, {.Close_Guard}, ATTEMPTS},
		{"overslept", {lock_errno = EWOULDBLOCK_ERRNO, refusals = 1, oversleep = LOCK_LIMIT}, .Busy, false, 0, 1, 0, {.Close_Guard}, 1},
		{"acquired at the deadline", {lock_cost = LOCK_LIMIT}, .Busy, false, 0, 0, 0, {.Close_Guard}, 1},
		{"acquired after the deadline", {lock_cost = LOCK_LIMIT + time.Millisecond}, .Busy, false, 0, 0, 0, {.Close_Guard}, 1},
		{"acquired just in time", {lock_cost = LOCK_LIMIT - time.Nanosecond}, .None, true, 1, 0, 1, nil, 1},
		{"another lock error", {lock_errno = EBADF_ERRNO, refusals = -1}, .Io, false, 0, 0, 0, {.Close_Guard}, 1},
		{"stage sync", {bad_syncs = {.Stage}}, .Io, false, 1, 0, 1, {.Sync_Stage, .Close_Guard}, 1},
		{"stage close", {bad_closes = {.Stage}}, .Io, false, 1, 0, 1, {.Sync_Stage, .Close_Stage, .Close_Guard}, 1},
		{"stage and guard close", {bad_closes = {.Stage, .Guard}}, .Io, false, 1, 0, 1, nil, 1},
		{"directory sync", {bad_syncs = {.Guard}}, .Unconfirmed, true, 1, 0, 1, nil, 1},
		{"guard close", {bad_closes = {.Guard}}, .Unconfirmed, true, 1, 0, 1, {.Sync_Stage, .Close_Stage, .Renamed, .Sync_Guard, .Close_Guard}, 1},
	}
	for row in rows {
		for init in ([]bool{false, true}) {
			f: Fixture
			if !fixture_open(t, &f) {return}
			defer fixture_close(&f)
			a := f.allocator
			if !testing.expect_value(t, write_config_atomic(f.location, ORIGINAL, false, a), Write_Error.None) {return}
			script := row.script
			if init {
				got := write_config_atomic_hooked(f.location, NEW_DOCUMENT, true, scripted_write(&script), a)
				testing.expectf(t, got == row.error, "%s init: %v", row.name, got)
			} else {
				got := set_config_key_hooked(f.location, f.home, "tools.git_executable", "/usr/bin/git", scripted_write(&script), a)
				status := Set_Status.Updated
				if row.error != .None {status = .Write_Unconfirmed if row.error == .Unconfirmed else .Write_Failed}
				testing.expectf(t, got.status == status, "%s set: %v", row.name, got.status)
				testing.expectf(t, got.message == write_error_message(row.error), "%s set: %q", row.name, got.message)
			}
			text := admit_config(f.location, f.home, a).text
			if !row.replaced {
				testing.expectf(t, text == ORIGINAL, "%s %v: %q", row.name, init, text)
			} else if init {
				testing.expectf(t, text == NEW_DOCUMENT, "%s init: %q", row.name, text)
			} else {
				testing.expectf(t, strings.contains(text, "git_executable") && strings.contains(text, "keep"), "%s set: %q", row.name, text)
			}
			testing.expectf(t, script.renames == int(row.replaced), "%s %v: %d renames", row.name, init, script.renames)
			testing.expectf(t, script.stages == row.stages && script.opens == row.stages, "%s %v: %d opens, %d stages", row.name, init, script.opens, script.stages)
			testing.expectf(t, script.contended == row.contended, "%s %v: %d contended", row.name, init, script.contended)
			testing.expectf(t, script.locked == row.locked, "%s %v: %d locked", row.name, init, script.locked)
			testing.expectf(t, !script.other_operation, "%s %v: a blocking attempt", row.name, init)
			testing.expectf(t, row.attempts == 0 || script.attempts == row.attempts, "%s %v: %d attempts", row.name, init, script.attempts)
			if row.attempts == ATTEMPTS {
				testing.expectf(t, script.elapsed == LOCK_LIMIT && script.last_attempt < LOCK_LIMIT, "%s %v: %v, last attempt %v", row.name, init, script.elapsed, script.last_attempt)
				testing.expectf(t, script.last_pause == 37 * time.Millisecond && script.last_pause_from == 9963 * time.Millisecond,
					"%s %v: last pause %v from %v", row.name, init, script.last_pause, script.last_pause_from)
			}
			if row.events != nil {
				testing.expectf(t, script.count == len(row.events), "%s %v: %d events %v", row.name, init, script.count, script.events)
				for event, i in row.events {
					testing.expectf(t, i < script.count && script.events[i] == event, "%s %v: event %d", row.name, init, i)
				}
			}
			testing.expectf(t, !exists(stage_path(&f, 0), a), "%s %v: the stage was left", row.name, init)
		}
	}
}

// The stage name of this process at one attempt.
@(private = "file")
stage_path :: proc(f: ^Fixture, attempt: int) -> string {
	pid_buf, seq_buf: [32]u8
	pid := strconv.write_int(pid_buf[:], i64(posix.getpid()), 10)
	seq := strconv.write_int(seq_buf[:], i64(attempt), 10)
	return strings.concatenate({f.home, "/.config/noko/.noko-config.", pid, ".", seq}, f.allocator)
}

// The join and the C copy of the stage name are refused one at a time, after
// admission. Then a competitor holds the first name and is left alone.
@(private = "file")
refused_stage_names_open_nothing :: proc(t: ^testing.T) {
	ORIGINAL :: "[media.tools]\nkeep = 'yes'\n"
	for skip in 0 ..< 2 {
		for init in ([]bool{false, true}) {
			f: Fixture
			if !fixture_open(t, &f) {return}
			defer fixture_close(&f)
			a := f.allocator
			if !testing.expect_value(t, write_config_atomic(f.location, ORIGINAL, false, a), Write_Error.None) {return}
			fault := Site_Fault{backing = a, procedure = "publish_guarded", skip = skip, armed = true}
			faulty := mem.Allocator{site_fault_proc, &fault}
			script: Write_Script
			if init {
				testing.expect_value(t, write_config_atomic_hooked(f.location, NEW_DOCUMENT, true, scripted_write(&script), faulty), Write_Error.Io)
			} else {
				got := set_config_key_hooked(f.location, f.home, "tools.git_executable", "/usr/bin/git", scripted_write(&script), faulty)
				testing.expect_value(t, got.status, Set_Status.Write_Failed)
			}
			testing.expectf(t, fault.hits == 1, "allocation %d %v: fault did not fire", skip, init)
			testing.expectf(t, script.opens == 0 && script.stages == 0 && script.renames == 0, "allocation %d %v: %d opens, %d stages", skip, init, script.opens, script.stages)
			testing.expect_value(t, admit_config(f.location, f.home, a).text, ORIGINAL)
		}
	}

	f: Fixture
	if !fixture_open(t, &f) {return}
	defer fixture_close(&f)
	a := f.allocator
	if !testing.expect_value(t, write_config_atomic(f.location, ORIGINAL, false, a), Write_Error.None) {return}
	taken := strings.clone_to_cstring(stage_path(&f, 0), a)
	put_file(t, &f, taken, "competitor")
	defer _ = posix.unlink(taken)
	script: Write_Script
	testing.expect_value(t, write_config_atomic_hooked(f.location, NEW_DOCUMENT, true, scripted_write(&script), a), Write_Error.None)
	testing.expect_value(t, script.opens, 2)
	testing.expect_value(t, script.stages, 1)
	testing.expect_value(t, script.renames, 1)
	testing.expect_value(t, admit_config(f.location, f.home, a).text, NEW_DOCUMENT)
	fd := posix.open(taken, {.NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, fd >= 0) {return}
	defer posix.close(fd)
	held: [32]u8
	n := posix.read(fd, raw_data(held[:]), len(held))
	testing.expect(t, n == len("competitor") && string(held[:n]) == "competitor")
}

@(private = "file")
Stage_Failure :: enum u8 {None, Sync, Close}

// A rival takes the stage name, either while the stage is open or after its
// close.
@(private = "file")
Substitution :: struct {
	t:            ^testing.T, // lifetime: the running test
	f:            ^Fixture, // lifetime: the fixture of the running test
	after_close:  bool,
	failure:      Stage_Failure,
	rival:        string, // lifetime: the literal or the fixture's arena
	planted:      posix.stat_t,
	hits, renames: int,
}

@(private = "file")
substitute_stage :: proc(s: ^Substitution, size: int) {
	s.hits += 1
	text, err := make([]u8, size, s.f.allocator)
	if !testing.expect(s.t, err == nil) {return}
	for &b in text {b = 'r'}
	s.rival = string(text)
	name := cstr(s.f, stage_path(s.f, 0))
	testing.expect(s.t, posix.rename(name, cstr(s.f, s.f.home, "/.config/noko/moved")) == 0)
	put_file(s.t, s.f, name, s.rival)
	testing.expect(s.t, posix.lstat(name, &s.planted) == .OK)
}

@(private = "file")
substitution_hook :: proc(s: ^Substitution) -> Write_Hook {
	return {
		data = s,
		call = proc(data: rawptr, stage: Write_Stage) {
			s := cast(^Substitution)data
			// An empty stage has no size to match yet, so a fixed one is used.
			if stage == .Staged && !s.after_close {substitute_stage(s, 41)}
			if stage == .Renamed {s.renames += 1}
		},
		sync = proc(data: rawptr, fd: i32, handle: Write_Handle) -> bool {
			s := cast(^Substitution)data
			synced := posix.fsync(posix.FD(fd)) == .OK
			return synced && !(handle == .Stage && s.failure == .Sync)
		},
		close = proc(data: rawptr, fd: i32, handle: Write_Handle) -> bool {
			s := cast(^Substitution)data
			written: posix.stat_t
			sized := posix.fstat(posix.FD(fd), &written) == .OK
			closed := posix.close(posix.FD(fd)) == .OK
			if handle != .Stage {return closed}
			if s.after_close && testing.expect(s.t, sized) {substitute_stage(s, int(written.st_size))}
			return closed && s.failure != .Close
		},
	}
}

@(private = "file")
substituted_stages_are_never_published :: proc(t: ^testing.T) {
	ORIGINAL :: "[media.tools]\nkeep = 'yes'\n"
	Case :: struct {
		after_close: bool,
		failure:     Stage_Failure,
	}
	// A failed sync never reaches the close that is scripted here.
	for c in ([]Case{{false, .None}, {false, .Sync}, {true, .None}, {true, .Close}}) {
		for init in ([]bool{false, true}) {
			f: Fixture
			if !fixture_open(t, &f) {return}
			defer fixture_close(&f)
			a := f.allocator
			if !testing.expect_value(t, write_config_atomic(f.location, ORIGINAL, false, a), Write_Error.None) {return}
			s := Substitution{t = t, f = &f, after_close = c.after_close, failure = c.failure}
			name := cstr(&f, stage_path(&f, 0))
			defer _ = posix.unlink(name)
			if init {
				testing.expect_value(t, write_config_atomic_hooked(f.location, NEW_DOCUMENT, true, substitution_hook(&s), a), Write_Error.Io)
			} else {
				got := set_config_key_hooked(f.location, f.home, "tools.git_executable", "/usr/bin/git", substitution_hook(&s), a)
				testing.expect_value(t, got.status, Set_Status.Write_Failed)
			}
			testing.expectf(t, s.hits == 1 && s.renames == 0, "%v %v: %d hits, %d renames", c, init, s.hits, s.renames)
			testing.expectf(t, admit_config(f.location, f.home, a).text == ORIGINAL, "%v %v: destination changed", c, init)
			left: posix.stat_t
			if !testing.expectf(t, posix.lstat(name, &left) == .OK, "%v %v: the rival was removed", c, init) {continue}
			testing.expect(t, left.st_ino == s.planted.st_ino && int(left.st_size) == len(s.rival))
			fd := posix.open(name, {.NOFOLLOW, .CLOEXEC})
			if !testing.expect(t, fd >= 0) {continue}
			defer posix.close(fd)
			held: [256]u8
			n := posix.read(fd, raw_data(held[:]), len(held))
			testing.expect(t, n == len(s.rival) && string(held[:n]) == s.rival)
		}
	}
}

// What another process does to the staged file itself, after its close.
@(private = "file")
Alteration :: enum u8 {None, Second_Link, Loose_Mode, Shortened}

@(private = "file")
Alter :: struct {
	t:             ^testing.T, // lifetime: the running test
	f:             ^Fixture, // lifetime: the fixture of the running test
	alteration:    Alteration,
	staged:        posix.stat_t,
	size:          int, // of the closed stage, before anything was done to it
	hits, renames: int,
}

@(private = "file")
alter_stage :: proc(a: ^Alter) {
	a.hits += 1
	name := cstr(a.f, stage_path(a.f, 0))
	if !testing.expect(a.t, posix.lstat(name, &a.staged) == .OK) {return}
	a.size = int(a.staged.st_size)
	switch a.alteration {
	case .None:
	case .Second_Link:
		testing.expect(a.t, posix.link(name, cstr(a.f, a.f.home, "/.config/noko/alias")) == .OK)
	case .Loose_Mode:
		testing.expect(a.t, posix.chmod(name, {.IRUSR, .IWUSR, .IRGRP}) == .OK)
	case .Shortened:
		fd := posix.open(name, {.RDWR, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(a.t, fd >= 0) {return}
		testing.expect(a.t, posix.ftruncate(fd, posix.off_t(a.size - 1)) == .OK)
		testing.expect(a.t, posix.close(fd) == .OK)
	}
}

// The same inode, changed between its close and the rename, is refused. A stage
// with a second name keeps both names; the others are removed.
@(private = "file")
altered_stages_are_never_published :: proc(t: ^testing.T) {
	ORIGINAL :: "[media.tools]\nkeep = 'yes'\n"
	for alteration in Alteration {
		for init in ([]bool{false, true}) {
			f: Fixture
			if !fixture_open(t, &f) {return}
			defer fixture_close(&f)
			a := f.allocator
			if !testing.expect_value(t, write_config_atomic(f.location, ORIGINAL, false, a), Write_Error.None) {return}
			state := Alter{t = t, f = &f, alteration = alteration}
			hook := Write_Hook {
				data = &state,
				call = proc(data: rawptr, stage: Write_Stage) {
					if stage == .Renamed {(cast(^Alter)data).renames += 1}
				},
				close = proc(data: rawptr, fd: i32, handle: Write_Handle) -> bool {
					closed := posix.close(posix.FD(fd)) == .OK
					if handle == .Stage {alter_stage(cast(^Alter)data)}
					return closed
				},
			}
			name := cstr(&f, stage_path(&f, 0))
			defer _ = posix.unlink(name)
			if init {
				got := write_config_atomic_hooked(f.location, NEW_DOCUMENT, true, hook, a)
				testing.expectf(t, got == (.None if alteration == .None else .Io), "%v init: %v", alteration, got)
			} else {
				got := set_config_key_hooked(f.location, f.home, "tools.git_executable", "/usr/bin/git", hook, a)
				testing.expectf(t, got.status == (.Updated if alteration == .None else .Write_Failed), "%v set: %v", alteration, got.status)
			}
			testing.expectf(t, state.hits == 1 && state.renames == int(alteration == .None), "%v %v: %d hits, %d renames", alteration, init, state.hits, state.renames)
			text := admit_config(f.location, f.home, a).text
			testing.expectf(t, (text == ORIGINAL) == (alteration != .None), "%v %v: %q", alteration, init, text)
			left: posix.stat_t
			present := posix.lstat(name, &left) == .OK
			testing.expectf(t, present == (alteration == .Second_Link), "%v %v: stage present %v", alteration, init, present)
			if alteration != .Second_Link {continue}
			alias: posix.stat_t
			testing.expect(t, posix.lstat(cstr(&f, f.home, "/.config/noko/alias"), &alias) == .OK)
			testing.expect(t, left.st_ino == state.staged.st_ino && alias.st_ino == left.st_ino && alias.st_nlink == 2)
			testing.expect_value(t, int(alias.st_size), state.size)
		}
	}
}

// Refuses the growth past the first read chunk once armed.
@(private = "file")
Growth_Fault :: struct {
	backing:  mem.Allocator,
	armed:    bool,
	hits:     int,
	renames:  int,
}

@(private = "file")
growth_fault_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]byte, mem.Allocator_Error) {
	fault := cast(^Growth_Fault)data
	if fault.armed && (mode == .Resize || mode == .Resize_Non_Zeroed) && old_size == 16 * 1024 && size > old_size {
		fault.hits += 1
		return nil, .Out_Of_Memory
	}
	return fault.backing.procedure(fault.backing.data, mode, size, alignment, old_memory, old_size, location)
}

// The preflight succeeds; only the read under the guard meets the fault.
@(private = "file")
arm_growth_fault :: proc(data: rawptr, stage: Write_Stage) {
	fault := cast(^Growth_Fault)data
	#partial switch stage {
	case .Admitted:
		fault.armed = true
	case .Renamed:
		fault.renames += 1
	}
}

@(private = "file")
short_read_growth_publishes_nothing :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {return}
	defer fixture_close(&f)
	a := f.allocator
	// Exactly one read chunk of valid TOML, then a later key that a cut would lose.
	head := "[media.tools]\n"
	comment := strings.concatenate({"#", strings.repeat("p", 16 * 1024 - len(head) - 2, a), "\n"}, a)
	prefix := strings.concatenate({head, comment}, a)
	testing.expect_value(t, len(prefix), 16 * 1024)
	original := strings.concatenate({prefix, "[tools]\ngit_executable = '/usr/bin/git'\n"}, a)
	testing.expect_value(t, write_config_atomic(f.location, original, false, a), Write_Error.None)

	fault := Growth_Fault{backing = a}
	faulty := mem.Allocator{growth_fault_proc, &fault}
	r := set_config_key_hooked(f.location, f.home, "tools.voice_helper_path", "/usr/bin/say", {data = &fault, call = arm_growth_fault}, faulty)
	testing.expect_value(t, fault.hits, 1)
	testing.expect_value(t, r.status, Set_Status.Corrupt_Existing)
	testing.expect_value(t, fault.renames, 0)
	testing.expect_value(t, admit_config(f.location, f.home, a).text, original)

	healthy := set_config_key(f.location, f.home, "tools.voice_helper_path", "/usr/bin/say", a)
	testing.expect_value(t, healthy.status, Set_Status.Updated)
	after := admit_config(f.location, f.home, a)
	testing.expect(t, strings.contains(after.text, "git_executable = \"/usr/bin/git\""))
	testing.expect(t, strings.contains(after.text, "voice_helper_path = \"/usr/bin/say\""))
}

// A second writer with its own opens and allocator, run while the first is held.
@(private = "file")
Rival :: struct {
	t:      ^testing.T, // lifetime: the running test
	f:      ^Fixture, // lifetime: the fixture of the running test
	status: Set_Status,
}

@(private = "file")
rival_publishes :: proc(data: rawptr, stage: Write_Stage) {
	if stage != .Admitted {return}
	rival := cast(^Rival)data
	arena: virtual.Arena
	if !testing.expect(rival.t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	rival.status = set_config_key(rival.f.location, rival.f.home, "tools.voice_helper_path", "/usr/bin/say", a).status
}

// The first writer admits, the second publishes another key, the first resumes.
@(private = "file")
stale_edit_keeps_the_other_key :: proc(t: ^testing.T, present: bool) {
	f: Fixture
	if !fixture_open(t, &f) {return}
	defer fixture_close(&f)
	a := f.allocator
	if present {
		testing.expect_value(t, write_config_atomic(f.location, "[media.tools]\nkeep = 'yes'\n", false, a), Write_Error.None)
	}
	rival := Rival{t = t, f = &f, status = .Write_Failed}
	r := set_config_key_hooked(f.location, f.home, "tools.git_executable", "/usr/bin/git", {data = &rival, call = rival_publishes}, a)
	testing.expect_value(t, rival.status, Set_Status.Updated)
	testing.expect_value(t, r.status, Set_Status.Updated)
	after := admit_config(f.location, f.home, a)
	testing.expectf(t, strings.contains(after.text, "git_executable = \"/usr/bin/git\""), "first key lost: %q", after.text)
	testing.expectf(t, strings.contains(after.text, "voice_helper_path = \"/usr/bin/say\""), "second key lost: %q", after.text)
	testing.expect_value(t, strings.contains(after.text, "keep = \"yes\""), present)
	// The published configuration is the one that holds both keys.
	testing.expect(t, r.config.paths.voice_helper_path != nil && r.config.paths.git_executable != nil)
}

// Writes from another thread while the first writer holds the guard.
@(private = "file")
Contender :: struct {
	t:         ^testing.T, // lifetime: the running test, which joins the thread
	f:         ^Fixture, // lifetime: the fixture of the running test, which joins the thread
	init:      bool,
	thread:    ^thread.Thread, // owned: joined and destroyed by the test
	progress:  sync.Sema, // posted when the second writer is blocked, or is done
	contended: bool, // written before a post, read after the wait or the join
	status:    Set_Status,
	error:     Write_Error,
	held:      int, // stages at which an independent open found the guard taken
}

@(private = "file")
contender_hook :: proc(data: rawptr, stage: Write_Stage) {
	if stage != .Contended {return}
	c := cast(^Contender)data
	c.contended = true
	sync.sema_post(&c.progress)
}

@(private = "file")
contender_run :: proc(c: ^Contender) {
	defer sync.sema_post(&c.progress)
	arena: virtual.Arena
	if !testing.expect(c.t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	hook := Write_Hook{data = c, call = contender_hook}
	if c.init {
		c.error = write_config_atomic_hooked(c.f.location, "[tools]\nvoice_helper_path = '/usr/bin/say'\n", false, hook, a)
	} else {
		c.status = set_config_key_hooked(c.f.location, c.f.home, "tools.voice_helper_path", "/usr/bin/say", hook, a).status
	}
}

// Is the guard of the parent directory taken, as seen by an independent open?
@(private = "file")
guard_taken :: proc(f: ^Fixture) -> bool {
	fd := posix.open(cstr(f, f.home, "/.config/noko"), {.DIRECTORY, .CLOEXEC})
	if fd < 0 {return false}
	defer posix.close(fd) // releases the probe's own lock
	return ct_flock(i32(fd), LOCK_EXCLUSIVE | LOCK_NONBLOCK) != 0 && ct_errno()^ == EWOULDBLOCK
}

@(private = "file")
holder_hook :: proc(data: rawptr, stage: Write_Stage) {
	c := cast(^Contender)data
	if stage != .Locked && stage != .Renamed {return}
	if guard_taken(c.f) {c.held += 1}
	if stage != .Locked {return}
	c.thread = thread.create_and_start_with_poly_data(c, contender_run, context)
	if !testing.expect(c.t, c.thread != nil) {return}
	// Returns when the second writer meets the guard, or ends without meeting it.
	sync.sema_wait(&c.progress)
}

@(private = "file")
guard_covers_publication_and_sync :: proc(t: ^testing.T, init: bool) {
	f: Fixture
	if !fixture_open(t, &f) {return}
	defer fixture_close(&f)
	a := f.allocator
	c := Contender{t = t, f = &f, init = init, status = .Write_Failed, error = .Io}
	hook := Write_Hook{data = &c, call = holder_hook}
	if init {
		testing.expect_value(t, write_config_atomic_hooked(f.location, "[tools]\ngit_executable = '/usr/bin/git'\n", false, hook, a), Write_Error.None)
	} else {
		testing.expect_value(t, set_config_key_hooked(f.location, f.home, "tools.git_executable", "/usr/bin/git", hook, a).status, Set_Status.Updated)
	}
	if c.thread != nil {thread.destroy(c.thread)}
	testing.expect(t, c.contended)
	testing.expect_value(t, c.held, 2)
	text := admit_config(f.location, f.home, a).text
	testing.expect(t, strings.contains(text, "git_executable"))
	if init {
		testing.expect_value(t, c.error, Write_Error.Already_Exists)
		testing.expect(t, !strings.contains(text, "voice_helper_path"))
	} else {
		testing.expect_value(t, c.status, Set_Status.Updated)
		testing.expect(t, strings.contains(text, "voice_helper_path"))
	}
}

@(private = "file")
refusals_create_nothing :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {return}
	defer fixture_close(&f)
	a := f.allocator
	parent := strings.concatenate({f.home, "/.config"}, a)
	for bad in ([][2]string{{"paths.database", ""}, {"paths.database", "relative"}, {"plugin.catalog.url", "http://example.com"}, {"paths.unknown", "/x"}}) {
		testing.expect_value(t, set_config_key(f.location, f.home, bad[0], bad[1], a).status, Set_Status.Usage)
		testing.expect(t, !exists(parent, a))
	}
}

// Refuses one allocation: the one numbered skip, counting from zero, among those
// the named procedure asks for. One shot, so what follows runs normally. With
// unsupported set, the refusal answers a resize the way an allocator without one
// does, and the runtime's fallback then runs against the same backing.
@(private = "file")
Site_Kind :: enum u8 {
	Any,
	Growth, // a resize of something already allocated
	Map, // a map's table, which Darwin's runtime aligns to a cache line
	Entries, // anything else
}

@(private = "file")
Site_Fault :: struct {
	backing:       mem.Allocator,
	procedure:     string,
	kind:          Site_Kind,
	skip:          int,
	armed:         bool,
	unsupported:   bool,
	seen, hits:    int,
	renames:       int,
	// Of an unsupported resize: the old block, the size asked for, and what the
	// fallback did with them.
	old:           rawptr, // lifetime: the backing arena, only compared
	asked:         int,
	awaiting:      bool,
	fallbacks:     int,
	releases:      int,
}

@(private = "file")
site_fault_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]byte, mem.Allocator_Error) {
	fault := cast(^Site_Fault)data
	grows := mode == .Resize || mode == .Resize_Non_Zeroed
	asks := grows || mode == .Alloc || mode == .Alloc_Non_Zeroed
	matches := fault.armed && asks && size > 0 && location.procedure == fault.procedure
	switch fault.kind {
	case .Any:
	case .Growth: matches &&= grows
	case .Map: matches &&= alignment == 64
	case .Entries: matches &&= alignment != 64
	}
	if matches {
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

@(private = "file")
arm_site_fault :: proc(data: rawptr, stage: Write_Stage) {
	fault := cast(^Site_Fault)data
	#partial switch stage {
	case .Admitted:
		fault.armed = true
	case .Renamed:
		fault.renames += 1
	}
}

// The preflight runs whole; the locked read, edit and render meet the fault. A
// refused edit publishes nothing, and the next one succeeds.
@(private = "file")
refused_edit :: proc(t: ^testing.T, document, procedure: string, kind: Site_Kind, skip: int, status: Set_Status, unsupported := false) {
	f: Fixture
	if !fixture_open(t, &f) {return}
	defer fixture_close(&f)
	a := f.allocator
	if !testing.expect_value(t, write_config_atomic(f.location, document, false, a), Write_Error.None) {return}
	fault := Site_Fault{backing = a, procedure = procedure, kind = kind, skip = skip, unsupported = unsupported}
	faulty := mem.Allocator{site_fault_proc, &fault}
	r := set_config_key_hooked(f.location, f.home, "tools.voice_helper_path", "/usr/bin/say", {data = &fault, call = arm_site_fault}, faulty)
	testing.expectf(t, fault.hits == 1, "%s %v %d: fault did not fire", procedure, kind, skip)
	if unsupported {
		testing.expectf(t, fault.fallbacks == 1 && fault.releases == 1, "%s %d: %d fallbacks, %d releases", procedure, skip, fault.fallbacks, fault.releases)
	}
	testing.expectf(t, r.status == status, "%s %v %d: %v", procedure, kind, skip, r.status)
	testing.expectf(t, fault.renames == 0, "%s %v %d: published", procedure, kind, skip)
	testing.expectf(t, admit_config(f.location, f.home, a).text == document, "%s %v %d: bytes changed", procedure, kind, skip)

	healthy := set_config_key(f.location, f.home, "tools.voice_helper_path", "/usr/bin/say", a)
	testing.expect_value(t, healthy.status, Set_Status.Updated)
	// The result borrows the fixture's arena, so it is judged before the close.
	after := admit_config(f.location, f.home, a)
	testing.expect_value(t, after.state, Admission_State.Valid)
	testing.expect(t, after.config.paths.voice_helper_path == "/usr/bin/say")
	expect_kept(t, after, document, a)
}

// Every value of the original document is still there after the healthy edit.
@(private = "file")
expect_kept :: proc(t: ^testing.T, after: Admission, document: string, a: mem.Allocator) {
	before, ok := parse_toml(document, a)
	if !testing.expect(t, ok) {return}
	now, parsed := parse_toml(after.text, a)
	if !testing.expect(t, parsed) {return}
	// The edit only adds or replaces tools.voice_helper_path.
	if apply_dotted_key(before, "tools.voice_helper_path", "/usr/bin/say", a) != .Applied {
		testing.fail(t)
		return
	}
	want, want_ok := render_toml(before, a)
	got, got_ok := render_toml(now, a)
	testing.expect(t, want_ok && got_ok)
	testing.expect_value(t, got, want)
}

@(private = "file")
LISTS :: "[media.tools]\nnames = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]\n[[list]]\nn = 1\n[list.child]\nk = 'v'\n"

// Nine unmanaged root values, one more than the first capacity of an entry list,
// then a managed table. The last value is long enough to grow the output.
@(private = "file")
LONG_VALUE :: "0123456789012345678901234567890123456789012345678901234567890123456789" +
	"0123456789012345678901234567890123456789012345678901234567890123456789" +
	"0123456789012345678901234567890123456789012345678901234567890123456789" +
	"0123456789012345678901234567890123456789012345678901234567890123456789"
@(private = "file")
NINE_ROOT_VALUES :: "a1 = 'v1'\na2 = 'v2'\na3 = 'v3'\na4 = 'v4'\na5 = 'v5'\n" +
	"a6 = 'v6'\na7 = 'v7'\na8 = 'v8'\na9 = '" + LONG_VALUE + "'\n" +
	"[tools]\ngit_executable = '/usr/bin/git'\n"

// An output part that is refused, by a failed or an unsupported growth, is never
// published as a shorter document.
@(private = "file")
refused_growth_publishes_nothing :: proc(t: ^testing.T) {
	for unsupported in ([]bool{false, true}) {
		refused_edit(t, NINE_ROOT_VALUES, "sorted_entries", .Growth, 0, .Write_Failed, unsupported)
		refused_edit(t, NINE_ROOT_VALUES, "write_quoted", .Growth, 0, .Write_Failed, unsupported)
	}

	// The healthy edit, judged value by value rather than by the renderer.
	f: Fixture
	if !fixture_open(t, &f) {return}
	defer fixture_close(&f)
	a := f.allocator
	if !testing.expect_value(t, write_config_atomic(f.location, NINE_ROOT_VALUES, false, a), Write_Error.None) {return}
	r := set_config_key(f.location, f.home, "tools.voice_helper_path", "/usr/bin/say", a)
	testing.expect_value(t, r.status, Set_Status.Updated)
	root, parsed := parse_toml(admit_config(f.location, f.home, a).text, a)
	if !testing.expect(t, parsed) {return}
	for want in ([][2]string{
		{"a1", "v1"}, {"a2", "v2"}, {"a3", "v3"}, {"a4", "v4"}, {"a5", "v5"},
		{"a6", "v6"}, {"a7", "v7"}, {"a8", "v8"}, {"a9", LONG_VALUE},
	}) {
		value, found := table_get(root, want[0])
		text, is_string := value.(string)
		testing.expectf(t, found && is_string && text == want[1], "%s: %v", want[0], value)
	}
	tools_value, _ := table_get(root, "tools")
	tools, is_table := tools_value.(^Table)
	if !testing.expect(t, is_table) {return}
	for want in ([][2]string{{"git_executable", "/usr/bin/git"}, {"voice_helper_path", "/usr/bin/say"}}) {
		value, _ := table_get(tools, want[0])
		text, _ := value.(string)
		testing.expectf(t, text == want[1], "%s: %v", want[0], value)
	}
}

@(private = "file")
refused_allocations_publish_nothing :: proc(t: ^testing.T) {
	refused_growth_publishes_nothing(t)

	long_value := "[media.tools]\nkeep = 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx'\n[tools]\ngit_executable = '/usr/bin/git'\n"
	// The first root entry is dropped before a later one can be collected, then
	// the output buffer cannot grow.
	refused_edit(t, long_value, "sorted_entries", .Any, 0, .Write_Failed)
	refused_edit(t, long_value, "write_quoted", .Growth, 0, .Write_Failed)

	// The root table, a child table, a map and an entry list of the locked read.
	tools := "[tools]\ngit_executable = '/usr/bin/git'\n"
	refused_edit(t, tools, "table_new", .Any, 0, .Corrupt_Existing)
	refused_edit(t, tools, "table_new", .Any, 1, .Corrupt_Existing)
	refused_edit(t, tools, "table_put", .Map, 0, .Corrupt_Existing)
	refused_edit(t, tools, "table_put", .Entries, 0, .Corrupt_Existing)
	refused_edit(t, tools, "table_put", .Entries, 1, .Corrupt_Existing)

	refused_edit(t, "[media]\nkeep.deep = 'v'\n", "read_key", .Any, 0, .Corrupt_Existing)
	refused_edit(t, "media.keep = 'yes'\n", "read_key", .Any, 0, .Corrupt_Existing)

	// A list that cannot grow, and a first [[list]] entry that cannot be stored
	// before [list.child] looks it up.
	refused_edit(t, LISTS, "read_value", .Growth, 0, .Corrupt_Existing)
	refused_edit(t, LISTS, "read_header", .Any, 0, .Corrupt_Existing)

	// A decoded literal, a multibyte escape and a quoted key cannot grow.
	refused_edit(t, "[media.tools]\nv = 'abcdefghijklmnopqrstuvwxyz'\n", "read_string", .Growth, 0, .Corrupt_Existing)
	refused_edit(t, "[media.tools]\nv = \"\\u65E5\\u65E5\\u65E5\\u65E5\\u65E5\\u65E5\\u65E5\\u65E5\"\n", "read_escape", .Growth, 0, .Corrupt_Existing)
	refused_edit(t, "[media.tools]\n\"a quoted key that is long\" = 1\n", "read_string", .Growth, 0, .Corrupt_Existing)
}

// A new dotted edit that cannot be stored says so, and the tree stays readable.
@(private = "file")
refused_dotted_edit_reports_memory :: proc(t: ^testing.T) {
	Case :: struct {
		procedure: string,
		kind:      Site_Kind,
		skip:      int,
		parent:    bool, // the new parent table was stored
	}
	for c in ([]Case{
		{"table_new", .Any, 0, false},
		{"table_put", .Entries, 0, false},
		{"table_put", .Map, 0, false},
		{"table_put", .Entries, 1, true},
		{"table_put", .Map, 1, true},
	}) {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
		defer virtual.arena_destroy(&arena)
		fault := Site_Fault{backing = virtual.arena_allocator(&arena), procedure = c.procedure, kind = c.kind, skip = c.skip}
		faulty := mem.Allocator{site_fault_proc, &fault}
		// The tree keeps the allocator it was made with.
		root, ok := parse_toml("", faulty)
		if !testing.expect(t, ok) {return}
		fault.armed = true
		testing.expect_value(t, apply_dotted_key(root, "tools.git_executable", "/usr/bin/git", faulty), Apply_Outcome.Out_Of_Memory)
		testing.expectf(t, fault.hits == 1, "%v: fault did not fire", c)
		fault.armed = false
		v, found := table_get(root, "tools")
		testing.expectf(t, found == c.parent, "%v: parent %v", c, found)
		if found {
			child, is_table := v.(^Table)
			if !testing.expect(t, is_table) {return}
			_, stored := table_get(child, "git_executable")
			testing.expectf(t, !stored && table_count(child) == 0, "%v: half stored", c)
		}
		testing.expect_value(t, apply_dotted_key(root, "tools.git_executable", "/usr/bin/git", faulty), Apply_Outcome.Applied)
		text, rendered := render_toml(root, fault.backing)
		testing.expect(t, rendered)
		testing.expect_value(t, text, "[tools]\ngit_executable = \"/usr/bin/git\"\n")
	}
}

// Every component, list item and table of a document is kept, or the parse fails.
@(private = "file")
refused_growth_fails_the_parse :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	Case :: struct {
		document, procedure: string,
		kind:                Site_Kind,
		skip:                int,
	}
	for c in ([]Case{
		{"a = 1", "read_key", .Any, 0},
		{"[a]\nb = 1", "read_key", .Any, 0},
		{"media.keep = 'v'", "read_key", .Any, 0},
		{"x = [1, 2]", "array_new", .Any, 0},
		{"x = [1, 2]", "read_value", .Any, 0},
		{"[[list]]\nn = 1\n[list.child]\nk = 'v'", "read_header", .Any, 0},
		{"[[list]]\nn = 1", "array_new", .Any, 0},
	}) {
		fault := Site_Fault{backing = a, procedure = c.procedure, kind = c.kind, skip = c.skip, armed = true}
		_, ok := parse_toml(c.document, {site_fault_proc, &fault})
		testing.expectf(t, fault.hits == 1 && !ok, "%q %s: hits %d accepted %v", c.document, c.procedure, fault.hits, ok)
		_, clean := parse_toml(c.document, a)
		testing.expectf(t, clean, "%q was not accepted without the fault", c.document)
	}
	root, ok := parse_toml("media.keep = 'v'", a)
	if !testing.expect(t, ok) {return}
	media, found := table_get(root, "media")
	if !testing.expect(t, found) {return}
	child, is_table := media.(^Table)
	if !testing.expect(t, is_table) {return}
	keep, kept := table_get(child, "keep")
	testing.expect(t, kept && keep.(string) == "v")
	_, at_root := table_get(root, "keep")
	testing.expect(t, !at_root)

	decoded, decoded_ok := parse_toml("l = 'abcdefghijklmnopqrstuvwxyz'\ne = \"\\u65E5\\u65E5\"\n\"a quoted key\" = 2\n", a)
	if !testing.expect(t, decoded_ok) {return}
	literal, _ := table_get(decoded, "l")
	escaped, _ := table_get(decoded, "e")
	_, quoted_key := table_get(decoded, "a quoted key")
	testing.expect(t, literal.(string) == "abcdefghijklmnopqrstuvwxyz")
	testing.expect(t, escaped.(string) == "日日")
	testing.expect(t, quoted_key)
}

// The key list is exact or there is no configuration at all.
@(private = "file")
refused_key_storage_gives_no_partial_config :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	root, ok := parse_toml("[plugin.catalog]\nkeys = ['k1', 'k2', 'k3']\n", a)
	if !testing.expect(t, ok) {return}

	fault := Site_Fault{backing = a, procedure = "validate_document", armed = true}
	config, error := validate_document(root, "/Users/alice", {site_fault_proc, &fault})
	testing.expect_value(t, fault.hits, 1)
	testing.expect(t, error.kind != .None)
	testing.expect_value(t, len(config.plugin_catalog.keys), 0)
	testing.expect_value(t, config.paths.database, "")

	config, error = validate_document(root, "/Users/alice", a)
	testing.expect_value(t, error.kind, Admission_Kind.None)
	if !testing.expect_value(t, len(config.plugin_catalog.keys), 3) {return}
	for want, i in ([]string{"k1", "k2", "k3"}) {testing.expect_value(t, config.plugin_catalog.keys[i], want)}
	mixed, mixed_ok := parse_toml("[plugin.catalog]\nkeys = ['k1', 2]\n", a)
	if !testing.expect(t, mixed_ok) {return}
	_, refused := validate_document(mixed, "/Users/alice", a)
	testing.expect_value(t, refused.kind, Admission_Kind.Toml_Syntax)
}

// Scripted reads and writes: `storm` interrupts seventeen calls in a row, else
// sixteen, three bytes and sixteen more. Later calls are healthy, so a loop
// without a bound ends and succeeds.
@(private = "file")
Transfers :: struct {
	storm:         bool,
	reads, writes: int,
}

@(private = "file")
planned_transfer :: proc(storm: bool, calls, n: int) -> (take: int, err: i32) {
	if storm {
		if calls <= 17 {return -1, EINTR_ERRNO}
		return n, 0
	}
	if calls <= 16 || (calls >= 18 && calls <= 33) {return -1, EINTR_ERRNO}
	if calls == 17 {return min(n, 3), 0}
	return n, 0
}

@(private = "file")
transfer_read :: proc(data: rawptr, fd: i32, bytes: []u8) -> (int, i32) {
	s := cast(^Transfers)data
	s.reads += 1
	n, err := planned_transfer(s.storm, s.reads, len(bytes))
	if n < 0 {return n, err}
	return int(posix.read(posix.FD(fd), raw_data(bytes), uint(n))), 0
}

@(private = "file")
transfer_write :: proc(data: rawptr, fd: i32, bytes: []u8) -> (int, i32) {
	s := cast(^Transfers)data
	s.writes += 1
	n, err := planned_transfer(s.storm, s.writes, len(bytes))
	if n < 0 {return n, err}
	return int(posix.write(posix.FD(fd), raw_data(bytes), uint(n))), 0
}

// The file holds `want`, with no stage beside it and a free guard.
@(private = "file")
expect_published :: proc(t: ^testing.T, f: ^Fixture, want: string) {
	got := admit_config(f.location, f.home, f.allocator)
	testing.expect_value(t, got.state, Admission_State.Valid)
	testing.expect_value(t, got.text, want)
	testing.expect(t, !exists(stage_path(f, 0), f.allocator), "a stage was left")
	testing.expect(t, !guard_taken(f), "the guard is still held")
}

// Seventeen interruptions in a row refuse admission, a guarded set and a forced
// init, leaving the bytes.
@(private = "file")
interrupted_transfers_are_bounded :: proc(t: ^testing.T) {
	ORIGINAL :: "[media.tools]\nkeep = 'yes'\n"
	REPLACEMENT :: "[tools]\ngit_executable = '/usr/bin/true'\n"
	f: Fixture
	if !fixture_open(t, &f) {return}
	defer fixture_close(&f)
	a := f.allocator
	testing.expect_value(t, write_config_atomic(f.location, ORIGINAL, false, a), Write_Error.None)

	s := Transfers{storm = true}
	// lifetime: the hooks borrow `s` for the calls below.
	reading := Write_Hook{data = &s, read = transfer_read}
	writing := Write_Hook{data = &s, write = transfer_write}
	refused := admit_config_hooked(f.location, f.home, reading, a)
	testing.expect_value(t, refused.error.kind, Admission_Kind.Unreadable)
	testing.expect_value(t, refused.text, "")
	testing.expect_value(t, s.reads, 17)

	// The preflight reads for real; the read under the guard is refused.
	s = {storm = true}
	set := set_config_key_hooked(f.location, f.home, "tools.git_executable", "/usr/bin/git", reading, a)
	testing.expect_value(t, set.status, Set_Status.Corrupt_Existing)
	testing.expect_value(t, s.reads, 17)
	expect_published(t, &f, ORIGINAL)

	s = {storm = true}
	set = set_config_key_hooked(f.location, f.home, "tools.git_executable", "/usr/bin/git", writing, a)
	testing.expect_value(t, set.status, Set_Status.Write_Failed)
	testing.expect_value(t, s.writes, 17)
	expect_published(t, &f, ORIGINAL)

	s = {storm = true}
	testing.expect_value(t, write_config_atomic_hooked(f.location, REPLACEMENT, true, writing, a), Write_Error.Io)
	testing.expect_value(t, s.writes, 17)
	expect_published(t, &f, ORIGINAL)

	s = {}
	survived := admit_config_hooked(f.location, f.home, reading, a)
	testing.expect_value(t, survived.state, Admission_State.Valid)
	testing.expect_value(t, survived.text, ORIGINAL)
	// Sixteen interruptions, three bytes, sixteen more, then the rest.
	s = {}
	testing.expect_value(t, write_config_atomic_hooked(f.location, REPLACEMENT, true, writing, a), Write_Error.None)
	testing.expect_value(t, s.writes, 34)
	expect_published(t, &f, REPLACEMENT)
}
