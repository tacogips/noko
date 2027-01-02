#+test
#+build darwin
package localconfig

import libc "core:c"
import "core:sys/posix"
import "core:testing"

// Tests run in a fixture working directory that contains .raven; every
// scratch directory is a private mkdtemp child of it (mode 0700).

fixture :: proc(t: ^testing.T, buf: ^[posix.PATH_MAX + 1]u8, suffix: string) -> string {
	parent := posix.realpath(".raven", raw_data(buf[:]))
	if parent == nil {testing.fail_now(t, "cannot resolve .raven")}
	n := len(string(parent))
	copy(buf[n:], suffix)
	buf[n + len(suffix)] = 0
	if posix.mkdtemp(raw_data(buf[:])) == nil {testing.fail_now(t, "cannot create fixture")}
	return string(buf[:n + len(suffix)])
}

path_in :: proc(buf: ^[posix.PATH_MAX + 1]u8, root, rest: string) -> cstring {
	n := copy(buf[:], root)
	n += copy(buf[n:], rest)
	buf[n] = 0
	return cstring(&buf[0])
}

write_raw :: proc(path: cstring, data: string, mode: u16) -> bool {
	fd := posix.open(path, {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)mode)
	if fd < 0 {return false}
	defer posix.close(fd)
	_ = posix.fchmod(fd, transmute(posix.mode_t)mode)
	return int(posix.write(fd, raw_data(data), libc.size_t(len(data)))) == len(data)
}

must_loc :: proc(t: ^testing.T, root, name: string) -> Locator {
	loc, r := resolve(root, name)
	testing.expect_value(t, r, Reason.None)
	return loc
}

@(test)
revision_syntax :: proc(t: ^testing.T) {
	for good in ([]string{"1", "9", "10", "18446744073709551615"}) {
		_, ok := parse_revision(good)
		testing.expectf(t, ok, "%s", good)
	}
	for bad in ([]string{"", "0", "01", "+1", "-1", "1 ", " 1", "1.0", "18446744073709551616", "99999999999999999999", "٣"}) {
		_, ok := parse_revision(bad)
		testing.expectf(t, !ok, "%s", bad)
	}
}

@(test)
locator_admission :: proc(t: ^testing.T) {
	for good in ([]string{"/a", "/a b/c", "/a/b-c_d"}) {
		testing.expectf(t, valid_root(good), "%s", good)
	}
	for bad in ([]string{"", "/", "a", "//a", "/a/", "/a//b", "/a/./b", "/a/../b", "/a\nb", "/a\x7fb", "/\xff"}) {
		testing.expectf(t, !valid_root(bad), "%q", bad)
	}
	for good in ([]string{"a", "work-1", "x_y"}) {testing.expect(t, valid_name(good))}
	for bad in ([]string{"", "A", "1a", "a b", "a.b", "-a", "abcdefghijklmnopqrstuvwxyz0123456789"}) {
		testing.expectf(t, !valid_name(bad), "%s", bad)
	}
	_, r := resolve("relative", "p")
	testing.expect_value(t, r, Reason.Bad_Locator)
	_, r = resolve("/ok", "BAD")
	testing.expect_value(t, r, Reason.Bad_Profile)
	long: [1000]u8
	for i in 0 ..< len(long) {long[i] = 'a'}
	long[0] = '/'
	for i in 1 ..< len(long) {
		if i % 100 == 0 {long[i] = '/'}
	}
	_, r = resolve(string(long[:]), "p")
	testing.expect_value(t, r, Reason.Bad_Locator)
}

@(test)
settings_admission :: proc(t: ^testing.T) {
	s, r := parse_settings(transmute([]u8)string("format=1\nrevision=7\nrun_store=my runs\n"))
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, s.revision, u64(7))
	v, src := effective(&s, .Run_Store)
	testing.expect_value(t, v, "my runs")
	testing.expect_value(t, src, Source.Settings)
	a, asrc := effective(&s, .Artifact_Root)
	testing.expect_value(t, a, DEFAULT_ARTIFACT_ROOT)
	testing.expect_value(t, asrc, Source.Default)
	for bad in ([]string{
			"", "format=1\n", "revision=1\n", "format=1\nrevision=1", "format=2\nrevision=1\n",
			"format=1\nrevision=0\n", "format=1\nrevision=1\nrevision=2\n", "format=1\nrevision=1\nfoo=bar\n",
			"format=1\nrevision=1\nrun_store=\n", "format=1\nrevision=1\n\n", "format=1\nrevision=1\nrun_store=Runs\n",
			"format=1\nrevision=1\nrun_store=settings\n", "format=1\nrevision=1\nrun_store=a\nartifact_root=a\n",
			"format=1\nrevision=1\nrun_store=a\nrun_store=b\n", "format=1\r\nrevision=1\n", " format=1\nrevision=1\n",
			"format=1\nrevision=1\nrun_store=../x\n", "format=1\nrevision=1\nartifact_root=runs\n",
			"format=1\nrevision=1\nrun_store=a \n", "format = 1\nrevision=1\n", "format=1\nrevision=1\nrun_store=\xff\n",
		}) {
		_, rr := parse_settings(transmute([]u8)bad)
		testing.expectf(t, rr == .Invalid, "%q", bad)
	}
	big: [MAX_SETTINGS_BYTES + 1]u8
	for i in 0 ..< len(big) {big[i] = 'x'}
	_, r = parse_settings(big[:])
	testing.expect_value(t, r, Reason.Invalid)
	_, r = parse_settings(transmute([]u8)string("format=1\nrevision=1\n"))
	testing.expect_value(t, r, Reason.None)
}

@(test)
revision_decisions :: proc(t: ^testing.T) {
	cur := Settings{revision = 5}
	next, r := decide_set(cur, 5, .Run_Store, "alpha")
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, next.revision, u64(6))
	_, r = decide_set(cur, 4, .Run_Store, "alpha")
	testing.expect_value(t, r, Reason.Stale)
	_, r = decide_set(cur, 6, .Run_Store, "alpha")
	testing.expect_value(t, r, Reason.Stale)
	_, r = decide_set(cur, 0, .Run_Store, "alpha")
	testing.expect_value(t, r, Reason.Bad_Revision)
	_, r = decide_set(cur, 5, .None, "alpha")
	testing.expect_value(t, r, Reason.Bad_Key)
	_, r = decide_set(cur, 5, .Run_Store, "../x")
	testing.expect_value(t, r, Reason.Bad_Value)
	_, r = decide_set(cur, 5, .Run_Store, DEFAULT_ARTIFACT_ROOT)
	testing.expect_value(t, r, Reason.Bad_Value)
	top := Settings{revision = max(u64)}
	_, r = decide_set(top, max(u64), .Run_Store, "alpha")
	testing.expect_value(t, r, Reason.Exhausted)
	_, r = decide_set(top, 1, .Run_Store, "alpha")
	testing.expect_value(t, r, Reason.Stale)
	// Reload: older and changed-equal are rejected; same and newer pass.
	testing.expect_value(t, decide_reload(false, {}, cur), Reason.None)
	testing.expect_value(t, decide_reload(true, cur, cur), Reason.None)
	testing.expect_value(t, decide_reload(true, cur, Settings{revision = 6}), Reason.None)
	testing.expect_value(t, decide_reload(true, cur, Settings{revision = 4}), Reason.Rollback)
	changed := cur
	_ = set_leaf(&changed.run_store, "other")
	testing.expect_value(t, decide_reload(true, cur, changed), Reason.Rollback)
}

@(test)
init_set_inspect_round_trip :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture(t, &tmpl, "/lc space-XXXXXX")
	loc := must_loc(t, root, "dev")
	// Missing: read-only operations never create.
	_, r := inspect(&loc)
	testing.expect_value(t, r, Reason.Missing)
	d := diagnose(&loc)
	testing.expect_value(t, d.status[.Profile], Check_Status.Missing)
	testing.expect_value(t, d.status[.Settings], Check_Status.Unchecked)
	testing.expect(t, !d.ready)
	pbuf: [posix.PATH_MAX + 1]u8
	st: posix.stat_t
	testing.expect(t, posix.stat(path_in(&pbuf, root, "/dev"), &st) != .OK)
	_, r = set(&loc, .Run_Store, "alpha", 1)
	testing.expect_value(t, r, Reason.Missing)
	testing.expect(t, posix.stat(path_in(&pbuf, root, "/dev"), &st) != .OK)

	s, ir := init(&loc)
	testing.expect_value(t, ir, Reason.None)
	testing.expect_value(t, s.revision, u64(1))
	_, ir = init(&loc)
	testing.expect_value(t, ir, Reason.Exists)
	got, gr := inspect(&loc)
	testing.expect_value(t, gr, Reason.None)
	testing.expect_value(t, got, s)
	d = diagnose(&loc)
	testing.expect_value(t, d.status[.Settings], Check_Status.Ready)
	testing.expect_value(t, d.status[.Run_Store], Check_Status.Missing)
	testing.expect(t, !d.ready)

	next, sr := set(&loc, .Run_Store, "alpha", 1)
	testing.expect_value(t, sr, Reason.None)
	testing.expect_value(t, next.revision, u64(2))
	_, sr = set(&loc, .Artifact_Root, "beta", 1)
	testing.expect_value(t, sr, Reason.Stale)
	both, br := set(&loc, .Artifact_Root, "beta", 2)
	testing.expect_value(t, br, Reason.None)
	rs, _ := effective(&both, .Run_Store)
	testing.expect_value(t, rs, "alpha")
	// Reopen sees the whole winner.
	again, ar := inspect(&loc)
	testing.expect_value(t, ar, Reason.None)
	testing.expect_value(t, again, both)
	// Ready once both data directories are private.
	_ = posix.mkdir(path_in(&pbuf, root, "/dev/alpha"), transmute(posix.mode_t)u16(0o700))
	_ = posix.mkdir(path_in(&pbuf, root, "/dev/beta"), transmute(posix.mode_t)u16(0o700))
	d = diagnose(&loc)
	testing.expect_value(t, d.status[.Run_Store], Check_Status.Ready)
	testing.expect_value(t, d.status[.Artifact_Root], Check_Status.Ready)
	testing.expect(t, d.ready)
	_ = posix.chmod(path_in(&pbuf, root, "/dev/alpha"), transmute(posix.mode_t)u16(0o755))
	d = diagnose(&loc)
	testing.expect_value(t, d.status[.Run_Store], Check_Status.Unsafe)
	testing.expect(t, !d.ready)
}

@(test)
unsafe_and_invalid_settings :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture(t, &tmpl, "/lc-bad-XXXXXX")
	pbuf: [posix.PATH_MAX + 1]u8
	loc := must_loc(t, root, "p")
	testing.expect(t, posix.mkdir(path_in(&pbuf, root, "/p"), transmute(posix.mode_t)u16(0o700)) == .OK)
	good := "format=1\nrevision=1\n"
	// Wrong mode.
	testing.expect(t, write_raw(path_in(&pbuf, root, "/p/settings"), good, 0o644))
	_, r := inspect(&loc)
	testing.expect_value(t, r, Reason.Unsafe)
	d := diagnose(&loc)
	testing.expect_value(t, d.status[.Settings], Check_Status.Unsafe)
	testing.expect_value(t, d.status[.Run_Store], Check_Status.Unchecked)
	_ = posix.unlink(path_in(&pbuf, root, "/p/settings"))
	// Malformed content.
	testing.expect(t, write_raw(path_in(&pbuf, root, "/p/settings"), "format=1\nrevision=1\nfoo=1\n", 0o600))
	_, r = inspect(&loc)
	testing.expect_value(t, r, Reason.Invalid)
	_ = posix.unlink(path_in(&pbuf, root, "/p/settings"))
	// Hard link.
	testing.expect(t, write_raw(path_in(&pbuf, root, "/p/settings"), good, 0o600))
	other: [posix.PATH_MAX + 1]u8
	testing.expect(t, posix.link(path_in(&pbuf, root, "/p/settings"), path_in(&other, root, "/p/alias")) == .OK)
	_, r = inspect(&loc)
	testing.expect_value(t, r, Reason.Unsafe)
	_ = posix.unlink(path_in(&other, root, "/p/alias"))
	_, r = inspect(&loc)
	testing.expect_value(t, r, Reason.None)
	_ = posix.unlink(path_in(&pbuf, root, "/p/settings"))
	// Symlink settings.
	testing.expect(t, write_raw(path_in(&pbuf, root, "/p/real"), good, 0o600))
	testing.expect(t, posix.symlink("real", path_in(&other, root, "/p/settings")) == .OK)
	_, r = inspect(&loc)
	testing.expect_value(t, r, Reason.Unsafe)
	// Init refuses to replace any existing settings entry.
	_, r = init(&loc)
	testing.expect_value(t, r, Reason.Exists)
	// Symlinked profile directory.
	testing.expect(t, posix.symlink("p", path_in(&other, root, "/link")) == .OK)
	link := must_loc(t, root, "link")
	_, r = inspect(&link)
	testing.expect_value(t, r, Reason.Unsafe)
	// Open profile directory permissions.
	_ = posix.chmod(path_in(&pbuf, root, "/p"), transmute(posix.mode_t)u16(0o755))
	_, r = inspect(&loc)
	testing.expect_value(t, r, Reason.Unsafe)
	// Non-existent root.
	ghost := must_loc(t, "/definitely/not/here/0", "p")
	_, r = inspect(&ghost)
	testing.expect_value(t, r, Reason.Missing)
}

@(test)
oversized_settings_rejected :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture(t, &tmpl, "/lc-big-XXXXXX")
	pbuf: [posix.PATH_MAX + 1]u8
	loc := must_loc(t, root, "p")
	testing.expect(t, posix.mkdir(path_in(&pbuf, root, "/p"), transmute(posix.mode_t)u16(0o700)) == .OK)
	big: [MAX_SETTINGS_BYTES + 1]u8
	for i in 0 ..< len(big) {big[i] = 'x'}
	testing.expect(t, write_raw(path_in(&pbuf, root, "/p/settings"), string(big[:]), 0o600))
	_, r := inspect(&loc)
	testing.expect_value(t, r, Reason.Invalid)
}

@(test)
reload_keeps_last_good_snapshot :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture(t, &tmpl, "/lc-reload-XXXXXX")
	pbuf: [posix.PATH_MAX + 1]u8
	loc := must_loc(t, root, "p")
	st := open_state(loc)
	_, has := current(&st)
	testing.expect(t, !has)
	testing.expect_value(t, reload(&st), Reason.Missing)
	_, has = current(&st)
	testing.expect(t, !has)
	_, r := init(&loc)
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, reload(&st), Reason.None)
	snap, ok := current(&st)
	testing.expect(t, ok && snap.settings.revision == 1)
	_, r = set(&loc, .Run_Store, "alpha", 1)
	testing.expect_value(t, r, Reason.None)
	// Corrupt the file in place; reload fails and the old snapshot stays.
	testing.expect(t, posix.unlink(path_in(&pbuf, root, "/p/settings")) == .OK)
	testing.expect(t, write_raw(path_in(&pbuf, root, "/p/settings"), "garbage\n", 0o600))
	testing.expect_value(t, reload(&st), Reason.Invalid)
	snap, ok = current(&st)
	testing.expect(t, ok && snap.settings.revision == 1)
	// Rollback to an older revision is refused too.
	testing.expect(t, posix.unlink(path_in(&pbuf, root, "/p/settings")) == .OK)
	testing.expect(t, write_raw(path_in(&pbuf, root, "/p/settings"), "format=1\nrevision=1\nrun_store=zed\n", 0o600))
	testing.expect_value(t, reload(&st), Reason.Rollback)
	// Recovery in the same process with a newer valid revision.
	testing.expect(t, posix.unlink(path_in(&pbuf, root, "/p/settings")) == .OK)
	testing.expect(t, write_raw(path_in(&pbuf, root, "/p/settings"), "format=1\nrevision=9\nrun_store=zed\n", 0o600))
	testing.expect_value(t, reload(&st), Reason.None)
	snap, ok = current(&st)
	rs, _ := effective(&snap.settings, .Run_Store)
	testing.expect(t, ok && snap.settings.revision == 9 && rs == "zed")
	// Reopen starts empty.
	again := open_state(loc)
	_, has = current(&again)
	testing.expect(t, !has)
}

// Exact bytes of one settings file.
settings_text :: proc(path: cstring, buf: ^[MAX_SETTINGS_BYTES]u8) -> string {
	fd := posix.open(path, {})
	if fd < 0 {return ""}
	defer posix.close(fd)
	n := posix.read(fd, raw_data(buf[:]), uint(len(buf)))
	if n < 0 {return ""}
	return string(buf[:n])
}

LEGACY_IMAGE :: "artifact_root=beta\nrevision=1\nrun_store=alpha\nformat=1\n"

@(test)
color_line_is_optional_canonical_and_single :: proc(t: ^testing.T) {
	old, r := parse_settings(transmute([]u8)string(LEGACY_IMAGE))
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, old.color, Color.Unset)
	testing.expect_value(t, color_text(old.color), "system")
	image: [MAX_SETTINGS_BYTES]u8
	first := initial_settings()
	n := render_settings(&first, &image)
	testing.expect_value(t, string(image[:n]), "format=1\nrevision=1\n")

	Case :: struct {text: string, color: Color}
	for c in ([]Case{
		{"format=1\nrevision=2\ncolor_scheme=light\n", .Light},
		{"color_scheme=dark\nformat=1\nrevision=2\nrun_store=a\n", .Dark},
		{"format=1\ncolor_scheme=system\nrevision=2\n", .System},
	}) {
		s, pr := parse_settings(transmute([]u8)c.text)
		testing.expectf(t, pr == .None && s.color == c.color, "%q", c.text)
		m := render_settings(&s, &image)
		again, ar := parse_settings(image[:m])
		testing.expect_value(t, ar, Reason.None)
		testing.expect_value(t, again, s)
	}
	s, _ := parse_settings(transmute([]u8)string("format=1\nrevision=3\ncolor_scheme=system\nartifact_root=b\n"))
	m := render_settings(&s, &image)
	testing.expect_value(t, string(image[:m]), "format=1\nrevision=3\nartifact_root=b\ncolor_scheme=system\n")

	for bad in ([]string{"DARK", "Dark", " dark", "dark ", "blue", "", "d\u00e1rk"}) {
		text := [128]u8{}
		k := copy(text[:], "format=1\nrevision=1\ncolor_scheme=")
		k += copy(text[k:], bad)
		text[k] = '\n'
		_, pr := parse_settings(text[:k + 1])
		testing.expectf(t, pr == .Invalid, "%q", bad)
	}
	_, r = parse_settings(transmute([]u8)string("format=1\nrevision=1\ncolor_scheme=dark\ncolor_scheme=dark\n"))
	testing.expect_value(t, r, Reason.Invalid)
}

@(test)
appearance_admission_and_decision :: proc(t: ^testing.T) {
	change, r := admit_appearance("dev", "dev", "5", "DaRk")
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, change, Appearance_Change{color = .Dark, expected = 5})
	_, r = admit_appearance("dev", "Dev", "5", "dark")
	testing.expect_value(t, r, Reason.Bad_Profile)
	for bad in ([]string{"", "0", "05", "18446744073709551616"}) {
		_, r = admit_appearance("dev", "dev", bad, "dark")
		testing.expectf(t, r == .Bad_Revision, "%q", bad)
	}
	for bad in ([]string{"", "blue", " dark", "dark ", "d\u00e1rk", "systemsystem"}) {
		_, r = admit_appearance("dev", "dev", "5", bad)
		testing.expectf(t, r == .Bad_Value, "%q", bad)
	}
	_, r = admit_appearance("dev", "dev", "18446744073709551615", "dark")
	testing.expect_value(t, r, Reason.Exhausted)

	cur := Settings{revision = 5}
	_ = set_leaf(&cur.run_store, "alpha")
	_ = set_leaf(&cur.artifact_root, "beta")
	next, dr := decide_appearance(cur, "dev", "dev", change)
	testing.expect_value(t, dr, Reason.None)
	want := cur
	want.revision, want.color = 6, .Dark
	testing.expect_value(t, next, want)
	// The same color still advances once.
	same, sr := decide_appearance(next, "dev", "dev", {color = .Dark, expected = 6})
	testing.expect_value(t, sr, Reason.None)
	testing.expect_value(t, same.revision, u64(7))
	_, dr = decide_appearance(next, "dev", "dev", change)
	testing.expect_value(t, dr, Reason.Stale)
	_, dr = decide_appearance(cur, "dev", "other", change)
	testing.expect_value(t, dr, Reason.Bad_Profile)
	top := Settings{revision = max(u64)}
	_, dr = decide_appearance(top, "dev", "dev", {color = .Dark, expected = max(u64)})
	testing.expect_value(t, dr, Reason.Exhausted)
	_, dr = decide_appearance(top, "dev", "dev", change)
	testing.expect_value(t, dr, Reason.Stale)
	// A changed color under the same revision is a rollback for reload.
	changed := cur
	changed.color = .Light
	testing.expect_value(t, decide_reload(true, cur, changed), Reason.Rollback)
}

@(test)
appearance_publishes_once_and_preserves_leaves :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture(t, &tmpl, "/lc-color-XXXXXX")
	pbuf: [posix.PATH_MAX + 1]u8
	ibuf: [MAX_SETTINGS_BYTES]u8
	loc := must_loc(t, root, "dev")
	testing.expect(t, posix.mkdir(path_in(&pbuf, root, "/dev"), transmute(posix.mode_t)u16(0o700)) == .OK)
	testing.expect(t, write_raw(path_in(&pbuf, root, "/dev/settings"), LEGACY_IMAGE, 0o600))
	st := open_state(loc)
	testing.expect_value(t, reload(&st), Reason.None)
	_, r := inspect(&loc)
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, settings_text(path_in(&pbuf, root, "/dev/settings"), &ibuf), LEGACY_IMAGE)

	s, wr := set_appearance(&loc, "dev", {color = .Dark, expected = 1})
	testing.expect_value(t, wr, Reason.None)
	testing.expect_value(t, s.revision, u64(2))
	testing.expect_value(t, settings_text(path_in(&pbuf, root, "/dev/settings"), &ibuf), "format=1\nrevision=2\nrun_store=alpha\nartifact_root=beta\ncolor_scheme=dark\n")
	testing.expect_value(t, reload(&st), Reason.None)
	s, wr = set_appearance(&loc, "dev", {color = .Dark, expected = 2})
	testing.expect_value(t, wr, Reason.None)
	testing.expect_value(t, s.revision, u64(3))
	// Set keeps the color and its presence.
	s, wr = set(&loc, .Run_Store, "gamma", 3)
	testing.expect_value(t, wr, Reason.None)
	testing.expect_value(t, s.color, Color.Dark)
	testing.expect_value(t, reload(&st), Reason.None)
	// An older image with another color is refused and the snapshot stays.
	testing.expect(t, posix.unlink(path_in(&pbuf, root, "/dev/settings")) == .OK)
	testing.expect(t, write_raw(path_in(&pbuf, root, "/dev/settings"), "format=1\nrevision=4\ncolor_scheme=light\n", 0o600))
	testing.expect_value(t, reload(&st), Reason.Rollback)
	snap, ok := current(&st)
	testing.expect(t, ok && snap.settings.color == .Dark && snap.settings.revision == 4)
}

@(test)
appearance_refusals_preserve_bytes :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture(t, &tmpl, "/lc-color-no-XXXXXX")
	pbuf: [posix.PATH_MAX + 1]u8
	ibuf: [MAX_SETTINGS_BYTES]u8
	loc := must_loc(t, root, "dev")
	change := Appearance_Change{color = .Dark, expected = 1}
	_, r := set_appearance(&loc, "dev", change)
	testing.expect_value(t, r, Reason.Missing)
	stat: posix.stat_t
	testing.expect(t, posix.stat(path_in(&pbuf, root, "/dev"), &stat) != .OK, "a refusal creates nothing")
	_, ir := init(&loc)
	testing.expect_value(t, ir, Reason.None)
	before := "format=1\nrevision=1\n"
	_, r = set_appearance(&loc, "sibling", change)
	testing.expect_value(t, r, Reason.Bad_Profile)
	_, r = set_appearance(&loc, "dev", {color = .Dark, expected = 2})
	testing.expect_value(t, r, Reason.Stale)
	_, r = set_appearance(&loc, "dev", {color = .Unset, expected = 1})
	testing.expect_value(t, r, Reason.Bad_Value)
	_, r = set_appearance(&loc, "dev", {color = .Dark, expected = 0})
	testing.expect_value(t, r, Reason.Bad_Revision)

	held := posix.open(path_in(&pbuf, root, "/dev"), {})
	testing.expect(t, held >= 0 && lc_flock(i32(held), 2 | 4) == 0)
	_, r = set_appearance(&loc, "dev", change)
	testing.expect_value(t, r, Reason.Busy)
	posix.close(held)
	testing.expect_value(t, settings_text(path_in(&pbuf, root, "/dev/settings"), &ibuf), before)

	testing.expect(t, posix.unlink(path_in(&pbuf, root, "/dev/settings")) == .OK)
	testing.expect(t, write_raw(path_in(&pbuf, root, "/dev/settings"), "garbage\n", 0o600))
	_, r = set_appearance(&loc, "dev", change)
	testing.expect_value(t, r, Reason.Invalid)
	testing.expect_value(t, settings_text(path_in(&pbuf, root, "/dev/settings"), &ibuf), "garbage\n")

	testing.expect(t, posix.unlink(path_in(&pbuf, root, "/dev/settings")) == .OK)
	testing.expect(t, write_raw(path_in(&pbuf, root, "/dev/settings"), "format=1\nrevision=18446744073709551615\n", 0o600))
	_, r = set_appearance(&loc, "dev", {color = .Dark, expected = max(u64)})
	testing.expect_value(t, r, Reason.Exhausted)
}

when FAULTS {
	@(test)
	appearance_faults_keep_or_publish_whole_images :: proc(t: ^testing.T) {
		tmpl: [posix.PATH_MAX + 1]u8
		root := fixture(t, &tmpl, "/lc-color-fault-XXXXXX")
		pbuf: [posix.PATH_MAX + 1]u8
		ibuf: [MAX_SETTINGS_BYTES]u8
		loc := must_loc(t, root, "dev")
		_, r := init(&loc)
		testing.expect_value(t, r, Reason.None)
		change := Appearance_Change{color = .Dark, expected = 1}
		for f in ([]Fault{.Create, .Write, .File_Sync, .Rename}) {
			inject_fault(f)
			_, wr := set_appearance(&loc, "dev", change)
			testing.expectf(t, wr == .IO, "%v -> %v", f, wr)
			testing.expect_value(t, settings_text(path_in(&pbuf, root, "/dev/settings"), &ibuf), "format=1\nrevision=1\n")
		}
		inject_fault(.Dir_Sync)
		_, r = set_appearance(&loc, "dev", change)
		testing.expect_value(t, r, Reason.Uncertain)
		testing.expect_value(t, settings_text(path_in(&pbuf, root, "/dev/settings"), &ibuf), "format=1\nrevision=2\ncolor_scheme=dark\n")
		// No staging debris is left after the failures.
		dir := posix.opendir(path_in(&pbuf, root, "/dev"))
		if dir == nil {testing.fail_now(t, "cannot list the profile")}
		names := 0
		for posix.readdir(dir) != nil {names += 1}
		posix.closedir(dir)
		testing.expect_value(t, names, 3) // ".", ".." and settings
	}

	@(test)
	faults_leave_target_unchanged :: proc(t: ^testing.T) {
		tmpl: [posix.PATH_MAX + 1]u8
		root := fixture(t, &tmpl, "/lc-fault-XXXXXX")
		loc := must_loc(t, root, "p")
		for f in ([]Fault{.Create, .Write, .File_Sync, .Rename}) {
			inject_fault(f)
			_, r := init(&loc)
			testing.expectf(t, r == .IO, "%v -> %v", f, r)
			_, ir := inspect(&loc)
			testing.expectf(t, ir == .Missing, "%v left a target", f)
		}
		inject_fault(.Dir_Sync)
		s, r := init(&loc)
		testing.expect_value(t, r, Reason.Uncertain)
		testing.expect_value(t, s.revision, u64(1))
		// The rename happened: reopen shows the winner, no blind retry.
		got, gr := inspect(&loc)
		testing.expect_value(t, gr, Reason.None)
		testing.expect_value(t, got.revision, u64(1))
		for f in ([]Fault{.Create, .Write, .File_Sync, .Rename}) {
			inject_fault(f)
			_, sr := set(&loc, .Run_Store, "alpha", 1)
			testing.expectf(t, sr == .IO, "%v -> %v", f, sr)
			after, ar := inspect(&loc)
			testing.expect_value(t, ar, Reason.None)
			testing.expect_value(t, after, got)
		}
		inject_fault(.Dir_Sync)
		_, sr := set(&loc, .Run_Store, "alpha", 1)
		testing.expect_value(t, sr, Reason.Uncertain)
		after, ar := inspect(&loc)
		testing.expect_value(t, ar, Reason.None)
		testing.expect_value(t, after.revision, u64(2))
		// No staging debris is left after pre-rename failures.
		pbuf: [posix.PATH_MAX + 1]u8
		dir := posix.opendir(path_in(&pbuf, root, "/p"))
		testing.expect(t, dir != nil)
		names := 0
		for {
			ent := posix.readdir(dir)
			if ent == nil {break}
			names += 1
		}
		posix.closedir(dir)
		testing.expect_value(t, names, 3) // ".", ".." and settings
	}
}
