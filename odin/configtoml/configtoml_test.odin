#+test
#+build darwin
package configtoml

import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"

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

	replaced_reads_are_complete_or_contended(t)
}

// A change made right after a reader opened the file, before it inspects it.
@(private = "file")
Swap :: enum u8 {
	Once, // one atomic replacement
	Always, // a replacement on every attempt
	Hard_Link, // a second name for the open file
	Symlink, // the name becomes a symbolic link
	Unsafe, // a replacement another user could read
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
		got := admit_config_hooked(f.location, f.home, {&s, swap_hook}, a)
		switch swap {
		case .Once:
			testing.expect_value(t, s.hits, 2)
			testing.expect_value(t, got.state, Admission_State.Valid)
			testing.expect_value(t, got.text, NEW_DOCUMENT)
		case .Always:
			testing.expect_value(t, s.hits, ADMIT_ATTEMPTS)
			testing.expect_value(t, got.error.kind, Admission_Kind.Unreadable)
			testing.expect(t, strings.contains(got.error.message, "replaced by another writer"))
		case .Hard_Link, .Symlink:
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
	r := set_config_key_hooked(f.location, f.home, "tools.voice_helper_path", "/usr/bin/say", {&fault, arm_growth_fault}, faulty)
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
	r := set_config_key_hooked(f.location, f.home, "tools.git_executable", "/usr/bin/git", {&rival, rival_publishes}, a)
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
	hook := Write_Hook{c, contender_hook}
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
	hook := Write_Hook{&c, holder_hook}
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
		testing.expect(t, !path_exists(parent, a))
	}
}
